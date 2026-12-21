import SwiftUI

struct PromptLibraryCanvas: NSViewRepresentable {
    @ObservedObject var edit: PromptLibraryEdit
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let text = PromptLibraryTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.configure(edit)
        scroll.documentView = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? PromptLibraryTextView)?.sync()
    }
}

final class PromptLibraryTextView: NSTextView, NSTextViewDelegate {
    private weak var edit: PromptLibraryEdit?
    private var rendered = ""
    private var revision = -1
    private var armed: [UUID]?
    private var rendering = false
    private var composing = false
    private var originalRange: NSRange?
    private var style: [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 6
        return [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor, .paragraphStyle: p]
    }

    func configure(_ edit: PromptLibraryEdit) {
        self.edit = edit
        edit.view = self
        configurePromptText(inset: NSSize(width: 21, height: 13))
        delegate = self
        setAccessibilityLabel("提示词内容")
        sync()
    }

    func focus() {
        window?.makeFirstResponder(self)
        sync()
        scrollRangeToVisible(selectedRange())
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        revision = -1
        sync()
    }

    func sync() {
        guard let edit, !rendering, !composing, !hasMarkedText() else { return }
        rendering = true
        defer { rendering = false }
        let layout = edit.layout
        let body = layout.composition
        if revision != edit.revision || armed != edit.state.armed || rendered != string {
            let result = NSMutableAttributedString(string: body.raw, attributes: style)
            for link in layout.references {
                let tint = link.path == edit.state.armed ? NSColor.systemTeal.withAlphaComponent(0.19)
                    : NSColor.secondaryLabelColor.withAlphaComponent(link.path.count == 1 ? 0.10 : 0.16)
                result.addAttribute(.backgroundColor, value: tint, range: link.range)
            }
            for atom in body.atoms.reversed() {
                let attachment = NSTextAttachment()
                switch atom.kind {
                case .field(let field): pill(field.name, .systemOrange, attachment)
                case .picture: pill("图片", .systemBlue, attachment)
                }
                let label = NSMutableAttributedString(attachment: attachment)
                label.addAttributes(result.attributes(at: atom.raw.location, effectiveRange: nil),
                                    range: NSRange(location: 0, length: 1))
                result.replaceCharacters(in: atom.raw, with: label)
            }
            textStorage?.setAttributedString(result)
            rendered = result.string
            revision = edit.revision
            armed = edit.state.armed
            needsDisplay = true
            needsLayout = true
        }
        let target = body.displayRange(edit.selection)
        if selectedRange() != target { setSelectedRange(target) }
        typingAttributes = style
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let edit, !rendering, !composing, !hasMarkedText(), rendered == string else { return }
        edit.select(edit.layout.composition.rawRange(selectedRange()))
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange,
                  replacementString: String?) -> Bool {
        guard edit?.pending == nil else { return false }
        if !rendering && originalRange == nil { originalRange = affectedCharRange }
        return true
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composing = true
        if originalRange == nil {
            originalRange = replacementRange.location == NSNotFound ? self.selectedRange() : replacementRange
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        composing = false
    }

    override func unmarkText() {
        super.unmarkText()
        commit()
    }

    override func didChangeText() {
        super.didChangeText()
        commit()
    }

    private func commit() {
        guard let edit, !rendering, !composing, !hasMarkedText() else { return }
        defer { originalRange = nil }
        guard rendered != string else { return }
        let old = rendered as NSString, new = string as NSString
        let (range, replacement) = promptChange(from: old, to: new, replacing: originalRange)
        edit.replace(edit.layout.composition.rawRange(range), with: replacement, typing: true)
        sync()
        scrollRangeToVisible(selectedRange())
    }

    override func copy(_ sender: Any?) {
        guard let edit, edit.selection.length > 0 else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(edit.selectedText, forType: .string)
    }

    override func cut(_ sender: Any?) {
        guard let edit, edit.selection.length > 0 else { return }
        if !edit.crosses { copy(sender) }
        edit.replace(edit.selection, with: "")
        sync()
    }

    override func paste(_ sender: Any?) { pasteAsPlainText(sender) }
    override func pasteAsPlainText(_ sender: Any?) {
        guard let edit, let text = NSPasteboard.general.string(forType: .string) else { return }
        edit.replace(edit.selection, with: text)
        focus()
    }

    override func deleteBackward(_ sender: Any?) {
        if !hasMarkedText(), edit?.removeAdjacent(backwards: true) == true { sync(); return }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        if !hasMarkedText(), edit?.removeAdjacent(backwards: false) == true { sync(); return }
        super.deleteForward(sender)
    }

    func travel(redo: Bool) { edit?.undo(redo: redo) }

    private func locks() -> [(NSRect, PromptOccurrence)] {
        guard let edit, !hasMarkedText(), string == rendered, revision == edit.revision,
              let manager = layoutManager, let container = textContainer else { return [] }
        var result: [(NSRect, PromptOccurrence)] = []
        let visible = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        let glyphs = manager.glyphRange(forBoundingRect: visible, in: container)
        let range = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        for ref in edit.layout.references where ref.path.count == 1 {
            let i = edit.layout.composition.displayRange(ref.range).location
            guard NSLocationInRange(i, range), i < string.utf16.count else { continue }
            let line = manager.lineFragmentUsedRect(forGlyphAt: manager.glyphIndexForCharacter(at: i), effectiveRange: nil)
            let y = (line.midY + textContainerOrigin.y - 9).rounded()
            if result.last?.0.minY == y { continue }
            result.append((NSRect(x: 5, y: y, width: 18, height: 18), ref))
        }
        return result
    }

    private var markers: [[UUID]: NSButton] = [:]
    private weak var clip: NSClipView?
    private var layingOutMarkers = false

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let clip {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
        }
        clip = superview as? NSClipView
        if let clip {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(refreshLocks),
                                                   name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    override func layout() {
        super.layout()
        refreshLocks()
    }

    // Keep gutter controls separate from the character stream. NSTextView
    // can redraw its text container without redrawing its insets.
    @objc private func refreshLocks() {
        guard !layingOutMarkers, !composing, !hasMarkedText(), let edit else { return }
        layingOutMarkers = true
        defer { layingOutMarkers = false }
        var old = markers
        markers = [:]
        for (rect, ref) in locks() {
            let button: NSButton
            if let previous = old.removeValue(forKey: ref.path) { button = previous }
            else {
                button = NSButton(title: "", target: self, action: #selector(selectLink(_:)))
                button.isBordered = false
                button.imagePosition = .imageOnly
                button.setButtonType(.momentaryChange)
                button.controlSize = .small
                button.refusesFirstResponder = true
                addSubview(button)
            }
            let name = armed == ref.path ? "link" : "lock.fill"
            if button.identifier?.rawValue != name {
                button.identifier = NSUserInterfaceItemIdentifier(name)
                button.image = NSImage(systemSymbolName: name, accessibilityDescription: "选中引用")?
                    .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
                button.contentTintColor = armed == ref.path ? .systemTeal : .secondaryLabelColor
            }
            button.toolTip = "选中引用「" + (edit.graph.entries[ref.source]?.title ?? "") + "」"
            if button.frame != rect { button.frame = rect }
            markers[ref.path] = button
        }
        for button in old.values { button.removeFromSuperview() }
    }

    @objc private func selectLink(_ sender: NSButton) {
        guard let edit, let path = markers.first(where: { $0.value === sender })?.key,
              let ref = edit.layout.references.first(where: { $0.path == path }) else { return }
        edit.select(ref.range)
        focus()
    }

    override func mouseDown(with event: NSEvent) {
        if edit?.pending != nil { return }
        let p = convert(event.locationInWindow, from: nil)
        if p.x < 25, let hit = locks().first(where: { $0.0.contains(p) }) {
            edit?.select(hit.1.range)
            focus()
            return
        }
        super.mouseDown(with: event)
    }
}
