import SwiftUI

struct PromptSnapshot: Equatable {
    var draft: [PromptBlock]
    var values: [String: String]
    var pictures: [String: String]?
    init(_ document: PromptDocument) {
        draft = document.draft
        values = document.values
        pictures = document.pictures
    }

    func restore(into doc: inout PromptDocument) {
        doc.draft = draft
        doc.values = values
        // A picture can also be in a saved prompt. Undoing a draft must
        // never make that prompt lose access to its file.
        var map = pictures ?? [:]
        for item in doc.entries {
            for part in item.blocks {
                for token in PromptComposition.images(in: part.text) { map[token] = doc.pictures?[token] }
            }
        }
        doc.pictures = map.isEmpty ? nil : map
    }
}

struct PromptHistory {
    enum Action: Equatable { case edit, typing, field(String), ai }
    struct Step {
        let snapshot: PromptSnapshot
        let selection: NSRange
        let action: Action
    }
    var back: [Step] = []
    var forward: [Step] = []
    private var last = Date.distantPast
    var canUndoAI: Bool { back.last?.action == .ai }

    mutating func record(_ before: PromptSnapshot, selection: NSRange, action: Action) {
        forward.removeAll()
        let merge = action == .typing || { if case .field = action { return true }; return false }()
        if !merge || action != back.last?.action || Date().timeIntervalSince(last) > 0.8 {
            back.append(Step(snapshot: before, selection: selection, action: action))
            if back.count > 100 { back.removeFirst() }
        }
        last = Date()
    }
    mutating func breakGroup() { last = .distantPast }
}

@MainActor
extension PromptController {
    func change(_ kind: PromptHistory.Action = .edit, _ body: (inout PromptDocument) -> Void) {
        var next = document
        body(&next)
        action = kind
        document = next
        action = .edit
    }

    func undoDraft() { navigate(backwards: true) }
    func redoDraft() { navigate(backwards: false) }
    private func navigate(backwards: Bool) {
        guard let step = backwards ? history.back.popLast() : history.forward.popLast() else { return }
        let current = PromptHistory.Step(snapshot: .init(document), selection: selection, action: step.action)
        if backwards { history.forward.append(current) } else { history.back.append(current) }
        history.breakGroup()
        restoring = true
        change { step.snapshot.restore(into: &$0) }
        restoring = false
        missing = nil
        select(step.selection)
    }

    func select(_ r: NSRange, revealChange: Bool = false) {
        self.revealChange = revealChange
        selection = r.clipped(to: document.composition.length)
        jump &+= 1
    }

    func type(_ text: String, range: NSRange, typing: Bool = false) {
        let r = range.clipped(to: document.composition.length)
        change(typing ? .typing : .edit) { $0.type(text, in: r) }
        selection = NSRange(location: r.location + text.utf16.count, length: 0)
    }

    func insert(_ entry: PromptEntry) {
        let text = self.text(of: entry)
        guard !text.isEmpty else { issue = "没有启用的内容"; return }
        let original = document.composition.raw
        let at = selection.clipped(to: original.utf16.count).location
        let prefix = at == original.utf16.count && !original.isEmpty && !original.hasSuffix("\n") && original != "/goal "
        type((prefix ? "\n" : "") + text, range: .init(location: at, length: 0))
        select(selection)
    }

    func text(of entry: PromptEntry) -> String { library.bodies[entry.id] ?? "" }

    func resetDraft() {
        agent.cancel()
        agent.instruction = ""
        restoring = true
        var next = document
        next.draft = []
        next.memory = []
        next.draftID = UUID()
        next.values = [:]
        next.pictures = next.pictures?.filter { key, _ in
            next.entries.contains { $0.blocks.contains { $0.text.contains(key) } } || next.recovered.contains { $0.text.contains(key) }
        }
        document = next
        history = PromptHistory()
        restoring = false
        missing = nil
        issue = nil
        showMarks = true
        select(.init())
        flush()
    }

    var goal: Bool { document.composition.raw.hasPrefix("/goal ") }
    func toggleGoal() {
        let old = selection
        let layout = document.composition
        let remove = goal
        change {
            if remove { $0.type("", in: .init(location: 0, length: 6)) }
            else { $0.draft = layout.splice(.init(location: 0, length: 0), with: [.init(text: "/goal ")]) }
        }
        let start = max(0, old.location + (remove ? -6 : 6))
        select(.init(location: start, length: max(0, NSMaxRange(old) + (remove ? -6 : 6) - start)))
    }

    @discardableResult
    func copyDraft(to board: NSPasteboard = .general) -> Bool {
        let layout = document.composition
        let range = selection.length > 0 ? selection.clipped(to: layout.length) : layout.full
        var values = document.values
        for f in PromptField.unique(in: document.draft) where values[f.name] == nil { values[f.name] = f.fallback }
        let text = (layout.raw as NSString).substring(with: range)
        let output = NSMutableString(string: text)
        for atom in layout.atoms.reversed() where NSIntersectionRange(atom.raw, range).length > 0 {
            let local = atom.raw.shifted(-range.location)
            guard local.location >= 0, NSMaxRange(local) <= output.length else { return false }
            switch atom.kind {
            case .field(let f):
                guard let value = values[f.name], !value.promptTrimmed.isEmpty else {
                    missing = f.name
                    issue = "请先填写「\(f.name)」"
                    return false
                }
                output.replaceCharacters(in: local, with: value)
            case .picture(let key):
                guard let path = document.pictures?[key], FileManager.default.fileExists(atPath: path) else {
                    issue = "图片已失效，请重新插入"
                    return false
                }
                output.replaceCharacters(in: local, with: path)
            }
        }
        guard output.length > 0 else { issue = "没有可复制的内容"; return false }
        let changeCount = board.changeCount
        write(output as String, id: document.draftID, to: board)
        return board.changeCount != changeCount && board.string(forType: .string) == output as String
    }
}
