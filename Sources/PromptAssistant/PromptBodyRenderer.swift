import AppKit
import ImageIO

// Body text is always composed in source coordinates first. The editor can add
// its own annotations before the same attachments are installed in both views.
@MainActor
final class PromptBodyRenderer {
    static let size: CGFloat = 16
    static var normal: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.labelColor]
    }

    private let thumbs = NSCache<NSString, NSImage>()
    init() { thumbs.countLimit = 32 }
    func resetPictures() { thumbs.removeAllObjects() }

    func render(_ layout: PromptComposition, syntax: PromptMarkdown, pictures: [String: String]?,
                appearance: NSAppearance, decorate: (NSMutableAttributedString) -> Void = { _ in }) -> NSMutableAttributedString {
        let result = NSMutableAttributedString(string: layout.raw, attributes: Self.normal)
        PromptHighlight.paint(syntax, on: result, size: Self.size)
        decorate(result)
        let raw = layout.raw as NSString
        for ref in layout.references {
            result.addAttribute(.toolTip, value: ref.path.joined(separator: " › "), range: ref.range)
            // An explicit link already communicates its source. A match which
            // crosses its boundary stays underlined on the plain text only.
            if ref.depth == 0 {
                result.removeAttribute(.underlineStyle, range: ref.range)
                result.removeAttribute(.underlineColor, range: ref.range)
            }
            let end = NSMaxRange(ref.range) - 1
            if UnicodeScalar(raw.character(at: end)).map(CharacterSet.newlines.contains) != true {
                result.addAttribute(.kern, value: 5, range: raw.rangeOfComposedCharacterSequence(at: end))
            }
        }
        for atom in layout.atoms.reversed() {
            let attachment = NSTextAttachment()
            switch atom.kind {
            case .picture(let token):
                if let path = pictures?[token], let thumbnail = image(path, pixels: 112) {
                    attachment.image = thumbnail
                    attachment.bounds = CGRect(x: 0, y: -5, width: max(16, min(54, 24 * thumbnail.size.width / max(1, thumbnail.size.height))), height: 24)
                } else {
                    appearance.performAsCurrentDrawingAppearance { Self.pill("图片已失效", .systemRed, attachment) }
                }
            case .reference(let ref):
                appearance.performAsCurrentDrawingAppearance { Self.label(ref, attachment) }
            }
            let display = NSMutableAttributedString(attachment: attachment)
            let attrs: [NSAttributedString.Key: Any]
            switch atom.kind {
            case .reference(let ref):
                attrs = [.toolTip: ref.path.joined(separator: " › "), .font: NSFont.systemFont(ofSize: 16)]
            case .picture:
                attrs = result.attributes(at: atom.raw.location, effectiveRange: nil)
            }
            display.addAttributes(attrs, range: .init(location: 0, length: 1))
            result.replaceCharacters(in: atom.raw, with: display)
        }
        return result
    }

    private static func label(_ ref: PromptOccurrence, _ attachment: NSTextAttachment) {
        let name = (ref.path.last ?? "").replacingOccurrences(of: "\n", with: " ")
        let short = String(name.prefix(12)) + (name.count > 12 ? "…" : "")
        let text = ((ref.depth == 0 ? "@ " : "↳ ") + short) as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: ref.depth == 0 ? PromptInk.source : PromptInk.nestedSource
        ]
        let measure = text.size(withAttributes: attrs)
        let inset: CGFloat = 4
        let size = NSSize(width: ceil(measure.width) + 12 + 2 * inset, height: 25)
        let image = NSImage(size: size)
        image.lockFocus()
        PromptInk.badge.setFill()
        let radius = PromptReferenceShape.radius - inset
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size).insetBy(dx: inset, dy: 3),
                     xRadius: radius, yRadius: radius).fill()
        text.draw(at: NSPoint(x: inset + 6, y: (size.height - measure.height) / 2), withAttributes: attrs)
        image.unlockFocus()
        image.accessibilityDescription = ref.path.joined(separator: " › ")
        attachment.image = image
        attachment.bounds = NSRect(origin: NSPoint(x: 0, y: -7), size: size)
    }

    func image(_ path: String, pixels: Int) -> NSImage? {
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { return nil }
        let key = "\(pixels):\(path)" as NSString
        if let cached = thumbs.object(forKey: key) { return cached }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels
              ] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: cg, size: .init(width: cg.width, height: cg.height))
        thumbs.setObject(image, forKey: key)
        return image
    }

    static func pill(_ title: String, _ color: NSColor, _ attachment: NSTextAttachment, manual: Bool = false) {
        let sample = title.replacingOccurrences(of: "\n", with: " ")
        let text = (String(sample.prefix(12)) + (sample.count > 12 ? "…" : "")) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                          .foregroundColor: color.blended(withFraction: 0.3, of: .labelColor) ?? color]
        let size = NSSize(width: ceil(text.size(withAttributes: attributes).width) + (manual ? 35 : 18), height: 23)
        let image = NSImage(size: size)
        image.lockFocus()
        color.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 0), xRadius: 5, yRadius: 5).fill()
        text.draw(at: NSPoint(x: 9, y: 3), withAttributes: attributes)
        if manual {
            let badge = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: "仅手动使用")
            badge?.draw(in: NSRect(x: size.width - 23, y: 5, width: 14, height: 13),
                        from: .zero, operation: .sourceOver, fraction: 0.65)
        }
        image.unlockFocus()
        attachment.image = image
        attachment.bounds = NSRect(origin: NSPoint(x: 0, y: -5), size: size)
    }
}
