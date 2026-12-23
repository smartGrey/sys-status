import SwiftUI

// Only the unsent input needs to know about chips. Downstream consumers
// (provider, history, retry and token estimate) all get the same plain text.
struct PromptMessageInput: Equatable {
    struct Reference: Hashable {
        let title: String
        let body: String
        let manual: Bool

        init?(_ id: UUID, library: PromptLibrary) {
            guard let entry = library.entries[id], let text = library.bodies[id],
                  !text.promptTrimmed.isEmpty else { return nil }
            title = entry.title
            body = text
            manual = library.containsManualText.contains(id)
        }
    }

    var display = ""
    var references: [Int: Reference] = [:]

    var expanded: String { text(in: NSRange(location: 0, length: display.utf16.count)) }

    func text(in range: NSRange) -> String {
        let r = range.clipped(to: display.utf16.count)
        if references.isEmpty, r.location == 0, r.length == display.utf16.count { return display }
        let result = NSMutableString(string: (display as NSString).substring(with: r))
        for index in references.keys.sorted(by: >) where NSLocationInRange(index, r) {
            guard let reference = references[index] else { continue }
            result.replaceCharacters(in: NSRange(location: index - r.location, length: 1), with: reference.body)
        }
        return result as String
    }
}

struct PromptInputCanvas: NSViewRepresentable {
    @Binding var value: PromptMessageInput
    let label: String
    var owner: PromptController?
    var lines: Int?
    var autoFocus = false
    var submit: (() -> Void)?

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = PromptInputView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        view.configure(self)
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? PromptInputView)?.sync(self)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let lines, let width = proposal.width, width.isFinite, width > 1,
              let view = nsView.documentView as? PromptInputView,
              let manager = view.layoutManager, let container = view.textContainer else { return nil }
        if abs(container.containerSize.width - width) > 0.5 {
            container.containerSize.width = width
        }
        manager.ensureLayout(for: container)
        let height = max(manager.usedRect(for: container).height, manager.extraLineFragmentRect.maxY)
        return CGSize(width: width, height: min(max(22, ceil(height)), CGFloat(lines) * 23))
    }
}

struct PromptInputPreview: View {
    let title: String
    let text: String
    var manual = false
    var action: ((Bool) -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: title).font(.headline).lineLimit(2)
                if manual { PromptManualBadge(label: "含仅手动使用的内容，随本次指令发送") }
            }
            ScrollView {
                Text(verbatim: text).lineSpacing(4).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }.frame(maxHeight: 230).fixedSize(horizontal: false, vertical: true)
            if let action {
                Divider()
                HStack {
                    Button("移除") { action(false) }
                    Spacer()
                    Button("展开为文字") { action(true) }
                    Button("完成") { dismiss() }
                }.controlSize(.small)
            }
        }.padding(15).frame(width: 354)
    }
}

final class PromptInputView: PromptSourceView, NSTextViewDelegate {
    private var canvas: PromptInputCanvas?
    private var current = PromptMessageInput()
    private var applying = false
    private let highlight = PromptHighlight()
    private let history = UndoManager()
    private var preview: NSPopover?
    private static let referenceKey = NSAttributedString.Key("PromptInlineSource")
    override var undoManager: UndoManager? { history }
    private var compact: Bool { canvas?.lines != nil }
    private var base: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = compact ? 2 : 3
        return [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    }

    func configure(_ input: PromptInputCanvas) {
        configurePromptText(inset: input.lines == nil ? NSSize(width: 5, height: 3) : .zero)
        textContainer?.lineFragmentPadding = 0
        allowsUndo = true
        delegate = self
        sync(input, initial: true)
        if input.autoFocus {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, self.canvas?.owner?.browser.showsRelations != true else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    func sync(_ input: PromptInputCanvas, initial: Bool = false) {
        canvas = input
        input.owner?.agent.inputView = self
        setAccessibilityLabel(input.label)
        guard !applying, !composing, !hasMarkedText(), initial || current != input.value else { return }
        endMention()
        preview?.close()
        applying = true
        defer { applying = false }
        current = input.value
        history.removeAllActions()
        let selection = selectedRange()
        textStorage?.setAttributedString(NSAttributedString(string: current.display, attributes: base))
        style()
        setSelectedRange(selection.clipped(to: current.display.utf16.count))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if canvas != nil { style() }
    }

    // Only touch attributes, never replace the user's text while styling.
    private func style() {
        guard let storage = textStorage, !composing, !hasMarkedText(), storage.string == current.display else { return }
        let atoms = current.references.keys.sorted().map { NSRange(location: $0, length: 1) }
        highlight.update(current.display, protected: atoms) { [weak self] in self?.style() }
        let attributes = base
        storage.beginEditing()
        storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
        highlight.paint(storage, size: 13, compact: compact)
        for (index, ref) in current.references where index < storage.length {
            let attachment = NSTextAttachment()
            effectiveAppearance.performAsCurrentDrawingAppearance {
                PromptBodyRenderer.pill("@" + ref.title, .systemBlue, attachment, manual: ref.manual)
            }
            let hint = "@" + ref.title + (ref.manual ? " · 含仅手动使用的内容，随本次指令发送" : "")
            var attrs = attributes
            attrs[.attachment] = attachment
            attrs[Self.referenceKey] = ref
            attrs[.cursor] = NSCursor.pointingHand
            attrs[.toolTip] = hint
            storage.setAttributes(attrs, range: NSRange(location: index, length: 1))
        }
        storage.endEditing()
        typingAttributes = attributes
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if compact, string.isEmpty, let canvas {
            (canvas.label as NSString).draw(at: NSPoint(x: 0, y: 1), withAttributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.placeholderTextColor
            ])
        }
    }

    override func commitInput() {
        guard !applying, !hasMarkedText(), !composing, let storage = textStorage else { return }
        var value = PromptMessageInput(display: storage.string)
        storage.enumerateAttribute(Self.referenceKey, in: NSRange(location: 0, length: storage.length)) { attr, range, _ in
            guard let ref = attr as? PromptMessageInput.Reference else { return }
            for i in range.location..<NSMaxRange(range) where (storage.string as NSString).character(at: i) == 0xfffc {
                value.references[i] = ref
            }
        }
        guard current != value else { return }
        current = value
        style()
        canvas?.value = value
        scrollRangeToVisible(selectedRange())
        updateMention()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        if !applying && !composing && current.display == string {
            validateMention()
            if !hasMarkedText() { typingAttributes = base }
        }
    }

    override func mentionSearch() -> PromptReferenceSearch? {
        guard let owner = canvas?.owner else { return nil }
        return PromptReferenceSearch(owner: owner)
    }

    func openPicker() {
        guard let window, !hasMarkedText() else { return }
        window.makeFirstResponder(self)
        if suggestions != nil { return }
        let at = NSMaxRange(selectedRange())
        insertText("@", replacementRange: NSRange(location: at, length: 0))
        if suggestions == nil { startMention("@", explicit: true) }
    }

    override func acceptMention(_ id: UUID, range: NSRange) {
        guard let owner = canvas?.owner, let ref = PromptMessageInput.Reference(id, library: owner.library) else { return }
        let chip = NSMutableAttributedString(attachment: NSTextAttachment())
        chip.addAttribute(Self.referenceKey, value: ref, range: NSRange(location: 0, length: 1))
        if replace(range, with: chip) { owner.frequency.record(id) }
    }

    @discardableResult private func replace(_ range: NSRange, with text: NSAttributedString) -> Bool {
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: text.string) else { return false }
        textStorage?.replaceCharacters(in: range, with: text)
        setSelectedRange(NSRange(location: range.location + text.length, length: 0))
        didChangeText()
        breakUndoCoalescing()
        return true
    }

    func resolveReference(at index: Int, expand: Bool) {
        guard let ref = current.references[index] else { return }
        preview?.close()
        window?.makeFirstResponder(self)
        replace(NSRange(location: index, length: 1),
                with: NSAttributedString(string: expand ? ref.body : "", attributes: base))
    }

    override func mouseDown(with event: NSEvent) {
        guard !current.references.isEmpty, !hasMarkedText(), event.clickCount == 1,
              event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
              let manager = layoutManager, let container = textContainer else {
            super.mouseDown(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let origin = textContainerOrigin
        let glyph = manager.glyphIndex(for: NSPoint(x: point.x-origin.x, y: point.y-origin.y), in: container)
        super.mouseDown(with: event)
        guard let end = NSApp.currentEvent, end.type == .leftMouseUp, end.window === window,
              abs(end.locationInWindow.x - event.locationInWindow.x) < 4,
              abs(end.locationInWindow.y - event.locationInWindow.y) < 4, glyph < manager.numberOfGlyphs else { return }
        let index = manager.characterIndexForGlyph(at: glyph)
        let box = manager.boundingRect(forGlyphRange: .init(location: glyph, length: 1), in: container)
            .offsetBy(dx: origin.x, dy: origin.y)
        guard let ref = current.references[index], box.contains(point) else { return }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = NSHostingController(rootView: PromptInputPreview(
            title: "@" + ref.title, text: ref.body, manual: ref.manual
        ) { [weak self] expand in
            guard let self, current.references[index] == ref else { return }
            resolveReference(at: index, expand: expand)
        })
        preview = pop
        pop.show(relativeTo: box, of: self, preferredEdge: .maxY)
    }

    override func keyDown(with event: NSEvent) {
        if compact, !hasMarkedText(), event.keyCode == 36 || event.keyCode == 76,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if !mentionKey(event) { canvas?.submit?() }
            return
        }
        super.keyDown(with: event)
    }

    override func copyFromKeyboard(to board: NSPasteboard, toast: OperationFeedback) {
        _ = copySelection(to: board, toast: toast)
    }

    private func copySelection(to board: NSPasteboard, toast: OperationFeedback? = nil) -> Bool {
        guard selectedRange().length > 0 else { toast?.show("请先选择文字"); return false }
        let text = current.text(in: selectedRange())
        guard !text.isEmpty else { toast?.show("没有可复制的内容"); return false }
        board.clearContents()
        let ok = board.setString(text, forType: .string) && board.string(forType: .string) == text
        toast?.show(ok ? "已复制" : "复制失败，请重试")
        return ok
    }

    override func copy(_ sender: Any?) { _ = copySelection(to: .general) }

    override func cut(_ sender: Any?) {
        guard copySelection(to: .general) else { return }
        replace(selectedRange(), with: NSAttributedString(string: ""))
    }

    override func paste(_ sender: Any?) { pasteAsPlainText(sender) }
    override func pasteAsPlainText(_ sender: Any?) {
        guard let value = NSPasteboard.general.string(forType: .string) else { return }
        endMention()
        replace(selectedRange(), with: NSAttributedString(string: value, attributes: base))
    }
}
