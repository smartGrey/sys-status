import SwiftUI
import ImageIO
import UniformTypeIdentifiers

struct PromptCanvas: NSViewRepresentable {
    @ObservedObject var owner: PromptController
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = PromptTextView(frame: CGRect(origin: .zero, size: scroll.contentSize))
        view.configure(owner)
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? PromptTextView)?.sync()
    }
}

enum PromptInk {
    static func color(_ index: Int) -> NSColor {
        let colors: [NSColor] = [.systemBlue, .systemTeal, .systemPurple, .systemOrange, .systemIndigo, .systemBrown]
        return colors[index % colors.count]
    }

    static let rail = adaptive(light: 0x54B983, dark: 0x64BD94)
    static let addition = adaptive(light: 0x126643, dark: 0xB2EACA)
    static let tint = adaptive(light: 0x148B53, dark: 0x46CA85, lightAlpha: 0.07, darkAlpha: 0.15)
    static let removal = adaptive(light: 0x747477, dark: 0xB2ACAE)
    static let strike = adaptive(light: 0xC45C56, dark: 0xEC8D87)

    private static func adaptive(light: Int, dark: Int, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }
}

// TextKit lays out the empty caret line separately, without calling the
// line-fragment delegate. Give it the same vertical padding as a text line.
private final class PromptLayoutManager: NSLayoutManager {
    static let spacing: CGFloat = 7

    override func setExtraLineFragmentRect(_ fragmentRect: NSRect, usedRect: NSRect, textContainer: NSTextContainer) {
        var line = fragmentRect, used = usedRect
        line.size.height += Self.spacing
        used.size.height += Self.spacing
        super.setExtraLineFragmentRect(line, usedRect: used, textContainer: textContainer)
    }
}

final class PromptTextView: NSTextView, NSTextViewDelegate, NSLayoutManagerDelegate {
    private enum Change: Int { case addition, removal }
    private static let change = NSAttributedString.Key("PromptChange")
    private static let rail = NSAttributedString.Key("PromptRail")
    private static let inlineAddition = NSAttributedString.Key("PromptInlineAddition")
    private nonisolated static let spacing = PromptLayoutManager.spacing
    weak var owner: PromptController?
    private var snapshot: PromptSnapshot?
    private var layout = PromptComposition([])
    private var rendered = ""
    private var syncInProgress = false
    private var applyingIME = false
    private var originalRange: NSRange?
    private var selectionAnchor: Int?
    private var lastJump = 0
    private var projection = PromptDisplay(PromptComposition([]), show: false)
    private var highlights: [PromptMatch] = []
    private var emphasized: UUID?
    private var marks = true
    private var hasChanges = false
    private var tracking: NSTrackingArea?
    private var hover: NSPopover?
    private var hoverIndex: Int?
    private let thumbs = NSCache<NSString, NSImage>()
    private var normal: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.labelColor]
    }

    override convenience init(frame: NSRect) {
        // Use one layout manager for editing, attachment hit testing and change markers.
        self.init(usingTextLayoutManager: false)
        let manager = PromptLayoutManager()
        manager.delegate = self
        textContainer?.replaceLayoutManager(manager)
        isVerticallyResizable = false
        self.frame = frame
    }

    // Split the leading around the baseline instead of appending it below
    // the glyphs. The system caret, selection and rails all use this same box.
    nonisolated func layoutManager(_ manager: NSLayoutManager, shouldSetLineFragmentRect line: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>, baselineOffset baseline: UnsafeMutablePointer<CGFloat>,
                       in container: NSTextContainer, forGlyphRange glyphs: NSRange) -> Bool {
        line.pointee.size.height += Self.spacing
        used.pointee.size.height += Self.spacing
        baseline.pointee += Self.spacing / 2
        return true
    }

    override var textContainerOrigin: NSPoint {
        // AppKit normally rounds the fractional inset down to a whole point.
        NSPoint(x: super.textContainerOrigin.x, y: textContainerInset.height)
    }

    func configure(_ owner: PromptController) {
        self.owner = owner
        owner.textView = self
        configurePromptText(inset: .init(width: 17, height: 13 - Self.spacing / 2))
        registerForDraggedTypes([.fileURL, .png, .tiff, .string])
        thumbs.countLimit = 32
        delegate = self
        setAccessibilityLabel("提示词正文")
        sync()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        snapshot = nil
        sync()
    }

    func sync() {
        guard let owner, !syncInProgress, !applyingIME, !hasMarkedText() else { return }
        syncInProgress = true
        defer { syncInProgress = false }
        let doc = owner.document
        let next = PromptSnapshot(doc)
        if snapshot != next || marks != owner.showMarks || rendered != string ||
            highlights != owner.matchesInDraft || emphasized != owner.hoveredMatch {
            snapshot = next
            highlights = owner.matchesInDraft
            emphasized = owner.hoveredMatch
            marks = owner.showMarks
            layout = doc.composition
            projection = PromptDisplay(layout, show: marks)
            let result = NSMutableAttributedString(string: layout.raw, attributes: normal)
            for (index, hit) in highlights.enumerated() {
                let active = emphasized == hit.id
                let color = PromptInk.color(index)
                for range in hit.ranges {
                    let r = range.clipped(to: layout.length)
                    guard r.length > 0, Range(r, in: layout.raw) != nil else { continue }
                    result.addAttributes([.underlineStyle: active ? NSUnderlineStyle.thick.rawValue : NSUnderlineStyle.single.rawValue,
                                          .underlineColor: color.withAlphaComponent(active ? 0.94 : 0.62)], range: r)
                }
            }
            hasChanges = !projection.removals.isEmpty
            if marks {
                for span in layout.spans {
                    for edit in layout.blocks[span.index].marks ?? [] where edit.removed == nil {
                        let r = edit.range.clipped(to: span.range.length).shifted(span.range.location)
                        guard r.length > 0 else { continue }
                        result.addAttribute(Self.change, value: Change.addition.rawValue, range: r)
                        hasChanges = true
                    }
                }
            }
            let fields = Dictionary(uniqueKeysWithValues: PromptField.unique(in: doc.draft).map { ($0.name, $0) })
            for atom in layout.atoms.reversed() {
                let attachment = NSTextAttachment()
                switch atom.kind {
                case .picture(let token):
                    if let path = doc.pictures?[token], let thumbnail = image(path, pixels: 112) {
                        attachment.image = thumbnail
                        attachment.bounds = CGRect(x: 0, y: -5, width: max(16, min(54, 24 * thumbnail.size.width / max(1, thumbnail.size.height))), height: 24)
                    } else { pill("图片已失效", .systemRed, attachment) }
                case .field(let field):
                    let value = doc.values[field.name] ?? fields[field.name]?.fallback ?? ""
                    let blank = value.promptTrimmed.isEmpty
                    pill(blank ? field.name : value, blank ? .systemOrange : .systemBlue, attachment)
                }
                let display = NSMutableAttributedString(attachment: attachment)
                let attrs = result.attributes(at: atom.raw.location, effectiveRange: nil)
                display.addAttributes(attrs, range: .init(location: 0, length: 1))
                result.replaceCharacters(in: atom.raw, with: display)
            }
            for removed in projection.removals {
                var attrs = normal
                attrs[Self.change] = Change.removal.rawValue
                attrs[.foregroundColor] = PromptInk.removal
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attrs[.strikethroughColor] = PromptInk.strike
                let deletion = NSMutableAttributedString(string: removed.text, attributes: attrs)
                let at = removed.range.location
                // Separate the old and new list numbers without adding a copyable space.
                if at < result.length, removed.text.utf8.allSatisfy({ (48...57).contains($0) }),
                   (48...57).contains((result.string as NSString).character(at: at)),
                   result.attribute(Self.change, at: at, effectiveRange: nil) as? Int == Change.addition.rawValue {
                    deletion.addAttribute(.kern, value: 2, range: .init(location: deletion.length - 1, length: 1))
                }
                result.insert(deletion, at: at)
            }
            if hasChanges { styleChanges(in: result) }
            textStorage?.setAttributedString(result)
            typingAttributes = normal
            rendered = result.string
            needsDisplay = true
        }
        let r = projection.displayRange(owner.selection.clipped(to: layout.length))
        if selectedRange() != r {
            selectionAnchor = nil
            setSelectedRange(r)
        }
        if lastJump != owner.jump {
            lastJump = owner.jump
            if owner.revealChange, let first = projection.removals.first, first.range.location < r.location {
                // Keep the caret on live text but reveal the beginning of a long deletion.
                scrollRangeToVisible(.init(location: first.range.location, length: 1))
            } else { scrollRangeToVisible(r) }
        }
    }

    // Classify logical lines after collapsing attachments and inserting display-only deletions.
    // Soft wrapping must never change an inline edit into a paragraph marker.
    private func styleChanges(in result: NSMutableAttributedString) {
        let text = result.string as NSString
        let all = NSRange(location: 0, length: text.length)
        let nonSpace = CharacterSet.whitespacesAndNewlines.inverted
        func uniformChange(_ range: NSRange) -> Int? {
            guard range.length > 0 else { return nil }
            var run = NSRange()
            let kind = result.attribute(Self.change, at: range.location, longestEffectiveRange: &run, in: range) as? Int
            return run == range ? kind : nil
        }
        text.enumerateSubstrings(in: all, options: [.byLines, .substringNotRequired]) { _, line, enclosing, _ in
            let first = text.rangeOfCharacter(from: nonSpace, range: line)
            if first.location == NSNotFound {
                // Only a real edited line (including its terminator) owns a rail.
                // An unchanged blank line separates runs. TextKit's extra caret line has no characters.
                guard let kind = uniformChange(enclosing) else { return }
                result.addAttribute(Self.rail, value: kind, range: enclosing)
                result.removeAttribute(.strikethroughStyle, range: enclosing)
                return
            }
            let last = text.rangeOfCharacter(from: nonSpace, options: .backwards, range: line)
            let content = NSUnionRange(first, last)
            if uniformChange(content) == Change.addition.rawValue {
                result.addAttribute(Self.rail, value: Change.addition.rawValue, range: line)
                return
            }
            result.enumerateAttribute(Self.change, in: content) { kind, run, _ in
                guard kind as? Int == Change.addition.rawValue,
                      text.rangeOfCharacter(from: nonSpace, range: run).location != NSNotFound else { return }
                result.addAttributes([.foregroundColor: PromptInk.addition, Self.inlineAddition: true], range: run)
            }
        }
        result.removeAttribute(Self.change, range: all)
    }

    override func draw(_ dirtyRect: NSRect) {
        // NSTextView clips to the text container, excluding the gutter. Draw beneath its selection and marked text.
        if hasChanges {
            let rects = changeRects()
            NSGraphicsContext.saveGraphicsState()
            for (rails, color) in [(rects.added, PromptInk.rail), (rects.removed, PromptInk.strike.withAlphaComponent(0.82))] {
                color.setFill()
                for rect in rails {
                    NSBezierPath(roundedRect: rect, xRadius: 1.25, yRadius: 1.25).fill()
                }
            }
            PromptInk.tint.setFill()
            for rect in rects.inline {
                NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        super.draw(dirtyRect)
    }

    func changeRects() -> (added: [NSRect], removed: [NSRect], inline: [NSRect]) {
        guard hasChanges, let storage = textStorage, storage.length > 0,
              let manager = layoutManager, let container = textContainer else { return ([], [], []) }
        let origin = textContainerOrigin
        let visible = visibleRect.insetBy(dx: 0, dy: -Self.spacing).offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = manager.glyphRange(forBoundingRect: visible, in: container)
        var added = [NSRect](), removed = [NSRect](), inline = [NSRect]()
        var rail: (kind: Int, rect: NSRect)?
        func finishRail() {
            guard let current = rail else { return }
            if current.kind == Change.addition.rawValue { added.append(current.rect) }
            else { removed.append(current.rect) }
            rail = nil
        }
        manager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, line, _ in
            let range = manager.characterRange(forGlyphRange: line, actualGlyphRange: nil)
            guard range.length > 0 else { return }
            let y = origin.y + used.minY
            let kind = storage.attribute(Self.rail, at: range.location, effectiveRange: nil) as? Int
            if kind != rail?.kind { finishRail() }
            if let kind {
                let rect = NSRect(x: origin.x - 7, y: y, width: 2.5, height: used.height)
                rail = (kind, rail?.rect.union(rect) ?? rect)
                return
            }
            storage.enumerateAttribute(Self.inlineAddition, in: range) { added, run, _ in
                guard added != nil else { return }
                let glyphs = manager.glyphRange(forCharacterRange: run, actualCharacterRange: nil)
                manager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: .init(location: NSNotFound, length: 0),
                                                in: container) { rect, _ in
                    inline.append(NSRect(x: origin.x + rect.minX, y: y + Self.spacing / 2,
                                         width: rect.width, height: used.height - Self.spacing))
                }
            }
        }
        finishRail()
        return (added, removed, inline)
    }

    private func image(_ path: String, pixels: Int) -> NSImage? {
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

    func refreshPictures() {
        guard !layout.atoms.isEmpty else { return }
        thumbs.removeAllObjects()
        snapshot = nil
        sync()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let owner, !syncInProgress, !hasMarkedText(), !applyingIME, rendered == string else { return }
        selectionAnchor = nil
        let r = projection.rawRange(selectedRange())
        if selectedRange().length > 0 && r.length == 0 {
            // A selection made entirely of deleted text has no editable range.
            setSelectedRange(projection.displayRange(r))
            return
        }
        if selectedRange().length == 0, let removal = projection.removals.first(where: {
            NSLocationInRange(selectedRange().location, $0.range)
        }) {
            let towardLeft = selectedRange().location < projection.displayRange(owner.selection).location
            let adjusted = towardLeft && r.location > 0
                ? (layout.raw as NSString).rangeOfComposedCharacterSequence(at: r.location - 1).location : r.location
            let target = projection.displayRange(.init(location: adjusted, length: 0)).location
            if target != selectedRange().location {
                setSelectedRange(.init(location: towardLeft ? target : NSMaxRange(removal.range), length: 0))
                return
            }
        }
        if owner.selection != r {
            owner.history.breakGroup()
            owner.selection = r
        }
    }

    // AppKit can otherwise extend into a display-only deletion and repeatedly
    // collapse back to the same raw selection. Move one editable unit at a time.
    private func extendSelection(backwards: Bool) -> Bool {
        guard !projection.removals.isEmpty, !hasMarkedText(), !applyingIME, string == rendered else { return false }
        let current = projection.rawRange(selectedRange())
        let anchor = selectionAnchor ?? (backwards ? NSMaxRange(current) : current.location)
        let edge = anchor == current.location ? NSMaxRange(current) : current.location
        let index = backwards ? edge - 1 : edge
        guard index >= 0, index < layout.length else { return true }
        let unit = layout.atoms.first { NSLocationInRange(index, $0.raw) }?.raw
            ?? (layout.raw as NSString).rangeOfComposedCharacterSequence(at: index)
        let next = backwards ? unit.location : NSMaxRange(unit)
        let range = NSRange(location: min(anchor, next), length: abs(next - anchor))
        setSelectedRange(projection.displayRange(range))
        selectionAnchor = range.length > 0 ? anchor : nil
        scrollRangeToVisible(projection.displayRange(.init(location: next, length: 0)))
        return true
    }

    override func moveLeftAndModifySelection(_ sender: Any?) {
        if !extendSelection(backwards: true) { super.moveLeftAndModifySelection(sender) }
    }

    override func moveRightAndModifySelection(_ sender: Any?) {
        if !extendSelection(backwards: false) { super.moveRightAndModifySelection(sender) }
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange,
                  replacementString: String?) -> Bool {
        if !syncInProgress && originalRange == nil { originalRange = affectedCharRange }
        return true
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if originalRange == nil {
            originalRange = replacementRange.location == NSNotFound ? self.selectedRange() : replacementRange
        }
        applyingIME = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        applyingIME = false
    }

    override func unmarkText() {
        super.unmarkText()
        commitText()
    }

    override func didChangeText() {
        super.didChangeText()
        commitText()
    }

    private func commitText() {
        guard !syncInProgress, !applyingIME, !hasMarkedText(), let owner else { return }
        let original = originalRange
        originalRange = nil
        guard rendered != string || (original?.length ?? 0) > 0 else { return }
        let old = rendered as NSString, new = string as NSString
        let (changed, replacement) = promptChange(from: old, to: new, replacing: original)
        let range = projection.rawRange(changed)
        if range.length == 0 && replacement.isEmpty && old.length > new.length {
            // Backspace at the right of a deleted run acts on the previous live character.
            if range.location > 0 {
                let r = projection.composition.displayRange(range)
                let before = layout.rawRange(.init(location: max(0, r.location - 1), length: 1))
                let previous = (layout.raw as NSString).rangeOfComposedCharacterSequences(for: before)
                owner.type("", range: previous, typing: true)
            }
        } else {
            owner.type(replacement, range: range, typing: true)
        }
        sync()
        scrollRangeToVisible(selectedRange())
    }

    override func copy(_ sender: Any?) {
        guard let owner, owner.selection.length > 0 else { return }
        owner.copyDraft()
    }
    override func cut(_ sender: Any?) {
        guard let owner, owner.selection.length > 0, owner.copyDraft() else { return }
        owner.type("", range: owner.selection)
        sync()
    }
    override func paste(_ sender: Any?) { receive(.general, at: nil) }
    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        return receive(sender.draggingPasteboard, at: characterIndexForInsertion(at: point))
    }

    @discardableResult
    func receive(_ board: NSPasteboard, at index: Int?) -> Bool {
        guard let owner else { return false }
        let range = index.map { projection.rawRange(.init(location: $0, length: 0)) } ?? owner.selection
        var paths = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter { image($0.path, pixels: 112) != nil }.map(\.path)
        if paths.isEmpty, let data = board.data(forType: .png) ?? board.data(forType: .tiff),
           let bitmap = NSBitmapImageRep(data: data), let png = bitmap.representation(using: .png, properties: [:]) {
            let folder = owner.store.url.deletingLastPathComponent().appendingPathComponent("PromptImages")
            let file = folder.appendingPathComponent(UUID().uuidString + ".png")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try png.write(to: file, options: .atomic)
                paths = [file.path]
            } catch { owner.issue = "无法保存粘贴的图片"; return false }
        }
        if !paths.isEmpty {
            var tokens = ""
            owner.change { doc in
                if doc.pictures == nil { doc.pictures = [:] }
                for path in paths {
                    let token = "⟦图:\(UUID().uuidString)⟧"
                    doc.pictures?[token] = path
                    tokens += token
                }
                doc.type(tokens, in: range)
            }
            owner.select(.init(location: range.location + tokens.utf16.count, length: 0))
        } else if let plain = board.string(forType: .string) {
            owner.type(plain, range: range)
        } else { return false }
        sync()
        return true
    }

    private func rect(at i: Int) -> NSRect {
        guard let lm = layoutManager, let tc = textContainer else { return .zero }
        let offset = textContainerOrigin
        if i >= string.utf16.count {
            if lm.extraLineFragmentTextContainer != nil {
                return lm.extraLineFragmentRect.offsetBy(dx: offset.x, dy: offset.y)
            }
            guard i > 0 else { return .zero }
            let last = rect(at: i-1)
            return NSRect(x: last.maxX, y: last.minY, width: 1, height: last.height)
        }
        let r = lm.glyphRange(forCharacterRange: .init(location: i, length: 1), actualCharacterRange: nil)
        return lm.boundingRect(forGlyphRange: r, in: tc).offsetBy(dx: offset.x, dy: offset.y)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let atom = projection.atoms.first(where: { rect(at: $0.display).contains(p) }),
           case .field(let field) = atom.kind {
            owner?.missing = field.name
            return
        }
        super.mouseDown(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func show(_ view: NSView, at rect: NSRect) {
        hover?.close()
        let vc = NSViewController()
        vc.view = view
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        pop.show(relativeTo: rect, of: self, preferredEdge: .maxY)
        hover = pop
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let p = convert(event.locationInWindow, from: nil)
        let offset = characterIndexForInsertion(at: p)
        let source = projection.rawRange(.init(location: offset, length: 0)).location
        let hit = highlights.first { match in match.ranges.contains { NSLocationInRange(source, $0) } }
        if owner?.hoveredMatch != hit?.id { owner?.hoveredMatch = hit?.id }
        let atom = projection.atoms.first { rect(at: $0.display).contains(p) }
        guard hoverIndex != atom?.display else { return }
        hover?.close()
        hoverIndex = atom?.display
        guard let atom, case .picture(let key) = atom.kind, let path = owner?.document.pictures?[key],
              let image = image(path, pixels: 960) else { return }
        let ratio = min(440/image.size.width, 300/image.size.height, 1)
        let preview = NSImageView(image: image)
        preview.frame.size = NSSize(width: image.size.width*ratio, height: image.size.height*ratio)
        show(preview, at: rect(at: atom.display))
    }
    override func mouseExited(with event: NSEvent) {
        owner?.hoveredMatch = nil
        hoverIndex = nil
        hover?.close()
        super.mouseExited(with: event)
    }
}

extension NSTextView {
    func configurePromptText(inset: NSSize) {
        drawsBackground = false
        isRichText = true
        allowsUndo = false
        importsGraphics = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        maxSize = .init(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = inset
        textContainer?.containerSize = NSSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude)
        textContainer?.widthTracksTextView = true
    }

    func promptChange(from old: NSString, to new: NSString, replacing original: NSRange? = nil) -> (NSRange, String) {
        // Preserve the actual input span even when the inserted text happens
        // to match a struck-through prefix or a read-only reference.
        if let r = original, r == r.clipped(to: old.length), new.length >= old.length - r.length {
            let count = new.length - old.length + r.length
            if old.substring(to: r.location) == new.substring(to: r.location),
               old.substring(from: NSMaxRange(r)) == new.substring(from: r.location + count) {
                return (r, new.substring(with: NSRange(location: r.location, length: count)))
            }
        }
        let selected = selectedRange()
        var start = 0, tail = 0
        // Anchor the diff at the actual insertion point, including repeated text.
        while start < min(old.length, new.length, selected.location), old.character(at: start) == new.character(at: start) { start += 1 }
        if start < old.length { start = old.rangeOfComposedCharacterSequence(at: start).location }
        while tail < min(old.length, new.length) - start,
              old.character(at: old.length - 1 - tail) == new.character(at: new.length - 1 - tail) { tail += 1 }
        while tail > 0 && (old.rangeOfComposedCharacterSequence(at: old.length-tail).location != old.length-tail ||
                            new.rangeOfComposedCharacterSequence(at: new.length-tail).location != new.length-tail) { tail -= 1 }
        return (NSRange(location: start, length: old.length - start - tail),
                new.substring(with: NSRange(location: start, length: new.length - start - tail)))
    }

    func pill(_ title: String, _ color: NSColor, _ attachment: NSTextAttachment) {
        let sample = title.replacingOccurrences(of: "\n", with: " ")
        let text = (String(sample.prefix(12)) + (sample.count > 12 ? "…" : "")) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium),
                                                          .foregroundColor: color.blended(withFraction: 0.3, of: .labelColor) ?? color]
        let size = NSSize(width: ceil(text.size(withAttributes: attributes).width) + 18, height: 23)
        let image = NSImage(size: size)
        image.lockFocus()
        color.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 0), xRadius: 5, yRadius: 5).fill()
        text.draw(at: NSPoint(x: 9, y: 3), withAttributes: attributes)
        image.unlockFocus()
        attachment.image = image
        attachment.bounds = NSRect(origin: NSPoint(x: 0, y: -5), size: size)
    }
}
