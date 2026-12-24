import SwiftUI

struct PromptPreviewBody: Sendable {
    let layout: PromptComposition
    let syntax: PromptMarkdown
    let truncated: Bool

    static func load(_ item: PromptEntry, library: PromptLibrary) async -> PromptPreviewBody {
        let worker = Task.detached(priority: .userInitiated) { PromptPreviewBody(item, library: library) }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    init(_ item: PromptEntry, library: PromptLibrary) {
        let raw = library.bodies[item.id] ?? ""
        let limit = 4096
        truncated = raw.utf16.count > limit
        let stop = truncated ? (raw as NSString).rangeOfComposedCharacterSequence(at: limit).location : nil
        layout = PromptComposition(item.blocks, library: library, previewLimit: stop)
        syntax = PromptMarkdown.parse(layout.raw, protected: layout.atoms.map(\.raw).filter { $0.length > 0 })
    }
}

// A new hosting view is installed for each preview. There is no editable view,
// focus registration, selection or undo state on this surface.
struct PromptReadOnlyBody: NSViewRepresentable {
    let content: PromptPreviewBody
    let pictures: [String: String]?
    let width: CGFloat
    let height: CGFloat

    func makeNSView(context: Context) -> PromptPreviewView {
        PromptPreviewView(content: content, pictures: pictures, width: width, height: height)
    }

    func updateNSView(_ view: PromptPreviewView, context: Context) {}
}

final class PromptPreviewView: NSView {
    let manager = PromptLayoutManager()
    let storage = NSTextStorage()
    private let renderer = PromptBodyRenderer()
    private let content: PromptPreviewBody
    private let pictures: [String: String]?
    private let width: CGFloat
    private let limit: CGFloat
    private(set) var visibleGlyphs = NSRange()
    private(set) var clipped = false
    private var bodyHeight: CGFloat = 0
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: width, height: ceil(bodyHeight) + (clipped ? 18 : 0))
    }

    init(content: PromptPreviewBody, pictures: [String: String]?, width: CGFloat, height: CGFloat) {
        self.content = content
        self.pictures = pictures
        self.width = width
        limit = height
        super.init(frame: .zero)
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.delegate = manager
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(content.layout.raw)
        render()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if !manager.textContainers.isEmpty { render() }
    }

    private func render() {
        storage.setAttributedString(renderer.render(content.layout, syntax: content.syntax, pictures: pictures,
                                                     appearance: effectiveAppearance))
        manager.configure(PromptDisplay(content.layout, show: false))
        let all = NSRange(location: 0, length: manager.numberOfGlyphs)
        var lines = [(end: Int, bottom: CGFloat)]()
        manager.enumerateLineFragments(forGlyphRange: all) { line, _, _, glyphs, stop in
            if lines.count == 18 || line.maxY > self.limit { stop.pointee = true; return }
            lines.append((NSMaxRange(glyphs), line.maxY))
        }
        clipped = content.truncated || (lines.last?.end ?? 0) < all.length
        if clipped {
            while let tail = lines.last, tail.bottom + 18 > limit { lines.removeLast() }
        }
        visibleGlyphs = NSRange(location: 0, length: lines.last?.end ?? 0)
        bodyHeight = lines.last?.bottom ?? 0
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: 0, y: 0, width: width, height: bodyHeight).clip()
        manager.drawBackground(forGlyphRange: visibleGlyphs, at: .zero)
        manager.drawGlyphs(forGlyphRange: visibleGlyphs, at: .zero)
        NSGraphicsContext.restoreGraphicsState()
        if clipped {
            ("…" as NSString).draw(at: NSPoint(x: 0, y: bodyHeight), withAttributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.secondaryLabelColor
            ])
        }
    }
}
