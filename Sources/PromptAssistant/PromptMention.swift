import SwiftUI

// Only a newly typed @ starts a session. Existing text, undo, paste, and a
// cancelled query never get reinterpreted when the selection moves over them.
struct PromptMention {
    let start: Int
    let sigil: String

    static func allowed(in text: String, at index: Int) -> Bool {
        guard index >= 0, index <= text.utf16.count else { return false }
        let raw = text as NSString
        let line = raw.lineRange(for: .init(location: index, length: 0))
        let prefix = raw.substring(with: .init(location: line.location, length: index - line.location))
        if let last = prefix.last, last.isASCII && (last.isLetter || last.isNumber || "_@./+\\-".contains(last)) { return false }
        if prefix.hasSuffix("＠") || prefix.hasPrefix("    ") || prefix.hasPrefix("\t") { return false }
        if let destination = prefix.range(of: "](", options: .backwards),
           !prefix[destination.upperBound...].contains(")") { return false }
        let word = prefix.split(whereSeparator: \.isWhitespace).last ?? ""
        if word.contains("://") || word.hasPrefix("www.") || word.hasPrefix("mailto:") { return false }
        // Also suppress incomplete code spans, before the closing delimiter exists.
        var fence: (Character, Int)?
        text.prefix(upTo: String.Index(utf16Offset: line.location, in: text)).enumerateLines { value, _ in
            let s = value.drop(while: { " \t>".contains($0) })
            guard let c = s.first, c == "`" || c == "~" else { return }
            let count = s.prefix { $0 == c }.count
            if let active = fence {
                if c == active.0 && count >= active.1 && s.dropFirst(count).allSatisfy(\.isWhitespace) { fence = nil }
            } else if count >= 3 { fence = (c, count) }
        }
        guard fence == nil else { return false }
        var delimiter = 0
        var chars = prefix[...]
        while let c = chars.first {
            if c == "\\" && delimiter == 0 { chars = chars.dropFirst(2) }
            else if c == "`" {
                let count = chars.prefix { $0 == "`" }.count
                if delimiter == 0 { delimiter = count } else if count == delimiter { delimiter = 0 }
                chars = chars.dropFirst(count)
            } else { chars = chars.dropFirst() }
        }
        return delimiter == 0
    }

    func query(in text: String, caret: NSRange) -> String? {
        guard caret.length == 0, caret.location > start, caret.location <= text.utf16.count else { return nil }
        let raw = (text as NSString).substring(with: .init(location: start, length: caret.location - start))
        guard raw.hasPrefix(sigil) else { return nil }
        let value = raw.dropFirst()
        guard value.count <= 100, !value.contains(where: { $0.isNewline || "@＠".contains($0) }) else { return nil }
        return String(value)
    }
}

private final class PromptCandidatePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

class PromptSourceView: NSTextView {
    private(set) var composing = false
    func commitInput() {}
    func copyFromKeyboard(to board: NSPasteboard, toast: OperationFeedback) { copy(nil) }
    func travel(redo: Bool) {
        if redo { undoManager?.redo() } else { undoManager?.undo() }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composing = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        composing = false
    }

    override func unmarkText() {
        super.unmarkText()
        commitInput()
    }

    override func didChangeText() {
        super.didChangeText()
        commitInput()
    }

    private var panel: PromptCandidatePanel?
    private var mention: PromptMention?
    private var savedQuery = ""
    private(set) var suggestions: PromptReferenceSearch?
    private var monitor: Any?
    private var editingQuery = false
    var mentionTitle: String { "引用提示词" }
    func mentionSearch() -> PromptReferenceSearch? { nil }
    func acceptMention(_ id: UUID, range: NSRange) {}

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let typed = (string as? NSAttributedString)?.string ?? (string as? String)
        let trigger = typed == "@" || typed == "＠"
        editingQuery = true
        super.insertText(string, replacementRange: replacementRange)
        editingQuery = false
        guard !hasMarkedText() else { return }
        if trigger, let typed { startMention(typed) }
        else { updateMention() }
    }

    func startMention(_ sigil: String, explicit: Bool = false) {
        endMention()
        let caret = selectedRange(), at = caret.location - 1
        guard caret.length == 0, at >= 0,
              explicit || PromptMention.allowed(in: string, at: at),
              let search = mentionSearch() else { return }
        let token = PromptMention(start: at, sigil: sigil)
        guard token.query(in: string, caret: caret) == "" else { return }
        mention = token
        suggestions = search
        savedQuery = ""
        guard let window else { return }
        let content = VStack(alignment: .leading, spacing: 4) {
            Text(mentionTitle).font(.caption).foregroundStyle(.secondary).padding(.leading, 9)
            PromptReferenceRows(search: search) { [weak self] id in self?.chooseMention(id) }
        }.padding(7).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(.separator.opacity(0.5)))
        let candidate = PromptCandidatePanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                                             backing: .buffered, defer: false)
        candidate.backgroundColor = .clear
        candidate.isOpaque = false
        candidate.hasShadow = true
        candidate.isReleasedWhenClosed = false
        candidate.contentView = NSHostingView(rootView: content)
        panel = candidate
        positionMenu()
        guard panel != nil else { return }
        window.addChildWindow(candidate, ordered: .above)
        candidate.orderFront(nil)
        let nc = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            nc.addObserver(self, selector: #selector(endMention), name: name, object: window)
        }
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            nc.addObserver(self, selector: #selector(positionMenu), name: NSView.boundsDidChangeNotification, object: clip)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, self.panel != nil else { return event }
            if event.type != .keyDown {
                if event.window !== self.panel { self.endMention() }
            } else if event.window === self.window && self.window?.firstResponder === self && self.mentionKey(event) {
                return nil
            }
            return event
        }
    }

    @objc private func positionMenu() {
        guard let panel, let search = suggestions, let screen = window?.screen, !hasMarkedText() else { return }
        let caret = firstRect(forCharacterRange: selectedRange(), actualRange: nil)
        guard caret.height > 0, let window else { return }
        let visible = window.convertToScreen(convert(visibleRect, to: nil))
        guard visible.insetBy(dx: -2, dy: -2).intersects(caret.insetBy(dx: -1, dy: 0)) else {
            endMention()
            return
        }
        let area = screen.visibleFrame.insetBy(dx: 9, dy: 9)
        let below = caret.minY - area.minY - 5, above = area.maxY - caret.maxY - 5
        let width = min(area.width, 350)
        let rows = min(search.visibleRowCount, max(1, search.rows.count))
        let height = min(CGFloat(rows) * 48 + 35, max(below, above))
        let x = max(area.minX, min(area.maxX - width, caret.minX - 10))
        let y = below >= height ? caret.minY - 5 - height : caret.maxY + 5
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    func updateMention() {
        guard let mention, !editingQuery, !hasMarkedText() else { return }
        guard let query = mention.query(in: string, caret: selectedRange()) else { endMention(); return }
        if query != savedQuery {
            savedQuery = query
            suggestions?.search(query)
        }
        positionMenu()
    }

    func validateMention() {
        guard mention != nil, !editingQuery, !hasMarkedText() else { return }
        if mention?.query(in: string, caret: selectedRange()) != savedQuery { endMention() }
    }

    func chooseMention(_ id: UUID) {
        guard let mention, !hasMarkedText(), suggestions?.rows.contains(where: { $0.id == id }) == true,
              mention.query(in: string, caret: selectedRange()) == savedQuery else { endMention(); return }
        let range = NSRange(location: mention.start, length: selectedRange().location - mention.start)
        endMention()
        acceptMention(id, range: range)
    }

    func mentionKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !hasMarkedText(), let suggestions,
              event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty else { return false }
        switch event.keyCode {
        case 125, 126: suggestions.move(event.keyCode == 125 ? 1 : -1)
        case 53: endMention()
        case 36, 76, 48:
            if let id = suggestions.current { chooseMention(id) } else { endMention() }
        case 123, 124: endMention(); return false
        default: return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if !mentionKey(event) { super.keyDown(with: event) }
    }

    @objc func endMention() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        guard mention != nil else { return }
        let nc = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            nc.removeObserver(self, name: name, object: window)
        }
        if let clip = enclosingScrollView?.contentView {
            nc.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
        }
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        panel = nil
        suggestions = nil
        mention = nil
    }

    override func resignFirstResponder() -> Bool {
        let done = super.resignFirstResponder()
        if done { endMention() }
        return done
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        endMention()
        super.viewWillMove(toWindow: newWindow)
    }
}
