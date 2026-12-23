import SwiftUI

// Search the live text, but paint in TextKit coordinates. A deletion splits a
// painted range without breaking the word.
struct PromptFindText {
    private struct Run {
        let range: NSRange
        let display: Int
    }

    struct Matches {
        struct Piece {
            let index: Int
            let range: NSRange
        }
        var ranges: [NSRange] = []
        var pieces: [Piece] = []

        func visible(in range: NSRange) -> ArraySlice<Piece> {
            var low = 0, high = pieces.count
            while low < high {
                let mid = (low + high) / 2
                if NSMaxRange(pieces[mid].range) <= range.location { low = mid + 1 }
                else { high = mid }
            }
            return pieces[low...].prefix { $0.range.location < NSMaxRange(range) }
        }
    }

    private var text = ""
    private var runs: [Run] = []

    init(_ doc: PromptDocument, showMarks: Bool) {
        let layout = doc.composition
        let raw = layout.raw as NSString
        let deletions = PromptDisplay(layout, show: showMarks).removals
        var cursor = 0, visible = 0, deletion = 0

        func skipDeletions() {
            while deletion < deletions.count, deletions[deletion].range.location == visible {
                visible += deletions[deletion].range.length
                deletion += 1
            }
        }
        func appendPlain(to end: Int) {
            while cursor < end {
                skipDeletions()
                var count = end - cursor
                if deletion < deletions.count { count = min(count, deletions[deletion].range.location - visible) }
                runs.append(.init(range: .init(location: text.utf16.count, length: count), display: visible))
                text += raw.substring(with: .init(location: cursor, length: count))
                cursor += count
                visible += count
            }
        }
        for atom in layout.atoms {
            appendPlain(to: atom.raw.location)
            skipDeletions()
            switch atom.kind {
            case .picture: text += "\u{FFFC}"
            case .reference: break
            }
            visible += 1
            cursor = NSMaxRange(atom.raw)
        }
        appendPlain(to: raw.length)
    }

    func matches(_ query: String) -> Matches {
        var result = Matches()
        guard !query.isEmpty, !query.contains("\u{FFFC}"),
              let pattern = try? NSRegularExpression(pattern: query, options: [.ignoreMetacharacters, .caseInsensitive])
        else { return result }
        var run = 0
        pattern.enumerateMatches(in: text, range: NSRange(location: 0, length: text.utf16.count)) { match, _, _ in
            guard let range = match?.range, range.length > 0 else { return }
            while run < runs.count, NSMaxRange(runs[run].range) <= range.location { run += 1 }
            var i = run
            let index = result.ranges.count
            while i < runs.count, runs[i].range.location < NSMaxRange(range) {
                let part = runs[i]
                let overlap = NSIntersectionRange(part.range, range)
                let piece = overlap.shifted(part.display - part.range.location)
                if result.pieces.last?.range != piece {
                    if result.ranges.count == index { result.ranges.append(piece) }
                    else { result.ranges[index] = NSUnionRange(result.ranges[index], piece) }
                    result.pieces.append(.init(index: index, range: piece))
                }
                i += 1
            }
        }
        return result
    }
}

struct PromptFindBar: View {
    let owner: PromptController
    private var find: PromptFind { owner.find }

    var body: some View {
        HStack(spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                PromptFindField(owner: owner).frame(maxWidth: .infinity)
                if !find.query.isEmpty {
                    Text(find.counter).font(.system(size: 12)).monospacedDigit().fixedSize()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("当前第 \(find.count == 0 ? 0 : find.current + 1) 处，共 \(find.count) 处")
                }
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            button("chevron.up", "上一处", "⇧↩", disabled: find.count < 2) { find.move(-1, in: owner) }
            button("chevron.down", "下一处", "↩", disabled: find.count < 2) { find.move(1, in: owner) }
            Divider().frame(height: 15).padding(.horizontal, 3)
            button("xmark", "关闭查找", "Esc") { find.close(owner) }
        }
        .font(.system(size: 12))
    }

    private func button(_ symbol: String, _ title: String, _ shortcut: String,
                        disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).fontWeight(.medium).frame(width: 24, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).disabled(disabled)
        .help("\(title)（\(shortcut)）").accessibilityLabel(title)
    }
}

// Track this field's current editor so ⌘F and Return follow the first responder.
private struct PromptFindField: NSViewRepresentable {
    let owner: PromptController

    final class Field: NSTextField, NSTextFieldDelegate {
        weak var owner: PromptController?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let find = owner?.find, find.isOpen, find.field === self, window != nil else { return }
                selectText(nil)
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let owner, let editor = currentEditor() as? NSTextView, !editor.hasMarkedText() else { return }
            owner.find.search(editor.string, in: owner)
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.owner = owner
        field.delegate = field
        field.placeholderString = "查找草稿"
        field.setAccessibilityLabel("查找草稿")
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.stringValue = owner.find.query
        owner.find.field = field
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        if field.currentEditor() == nil, field.stringValue != owner.find.query {
            field.stringValue = owner.find.query
        }
    }
}

@MainActor @Observable
final class PromptFind {
    private(set) var isOpen = false
    private(set) var query = ""
    private(set) var matches = PromptFindText.Matches()
    private(set) var current = 0
    @ObservationIgnored private var source: PromptFindText?
    @ObservationIgnored weak var field: NSTextField?

    var count: Int { matches.ranges.count }
    var counter: String { "\(count == 0 ? 0 : current + 1)/\(count)" }
    var focused: Bool { field?.currentEditor() != nil }

    func open(_ owner: PromptController) {
        owner.browser.dismiss()
        if isOpen {
            field?.selectText(nil)
            return
        }
        let layout = owner.composition
        let selection = owner.selection.clipped(to: layout.length)
        if selection.length > 0, !layout.atoms.contains(where: { NSIntersectionRange($0.raw, selection).length > 0 }) {
            let selected = (layout.raw as NSString).substring(with: selection)
            if !selected.contains(where: \.isNewline) { query = selected }
        }
        isOpen = true
        refresh(owner)
        reveal(owner)
    }

    func refresh(_ owner: PromptController) {
        guard isOpen else { return }
        source = PromptFindText(owner.document, showMarks: owner.showMarks)
        matches = source?.matches(query) ?? .init()
        current = min(current, max(0, count - 1))
        owner.textView?.needsDisplay = true
    }

    func search(_ text: String, in owner: PromptController) {
        guard isOpen, text != query else { return }
        query = text
        matches = source?.matches(query) ?? .init()
        current = 0
        reveal(owner)
    }

    func move(_ delta: Int, in owner: PromptController) {
        guard count > 1 else { return }
        current = (current + delta + count) % count
        reveal(owner)
    }

    private func reveal(_ owner: PromptController) {
        guard let view = owner.textView else { return }
        view.needsDisplay = true
        guard count > 0, !view.hasMarkedText() else { return }
        view.sync()
        view.scrollRangeToVisible(matches.ranges[current])
    }

    func close(_ owner: PromptController, reset: Bool = false) {
        if reset { query = "" }
        guard isOpen else { return }
        isOpen = false
        source = nil
        matches = .init()
        current = 0
        guard let view = owner.textView else { return }
        view.needsDisplay = true
        view.window?.makeFirstResponder(view)
    }
}
