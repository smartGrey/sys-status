import SwiftUI

struct PromptSnapshot: Equatable {
    var draft: [PromptBlock]
    var pictures: [String: String]?
    init(_ document: PromptDocument) {
        draft = document.draft
        pictures = document.pictures
    }

    func restore(into doc: inout PromptDocument) {
        doc.draft = draft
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
    enum Action: Equatable { case edit, typing, ai(UUID) }
    struct Step {
        var snapshot: PromptSnapshot
        var selection: NSRange
        let action: Action
    }
    var back: [Step] = []
    var forward: [Step] = []
    private var last = Date.distantPast
    var canUndoAI: Bool {
        if case .ai = back.last?.action { return true }
        return false
    }

    mutating func record(_ before: PromptSnapshot, selection: NSRange, action: Action) {
        forward.removeAll()
        let merge = action == .typing
        if !merge || action != back.last?.action || Date().timeIntervalSince(last) > 0.8 {
            back.append(Step(snapshot: before, selection: selection, action: action))
            if back.count > 100 { back.removeFirst() }
        }
        last = Date()
    }
    mutating func refresh(from old: PromptLibrary, to graph: PromptLibrary) {
        func update(_ step: Step) -> Step {
            guard step.snapshot.draft.contains(where: { part in
                guard let id = part.source else { return false }
                return old.bodies[id] != graph.bodies[id]
            }) else { return step }
            var next = step
            let before = PromptComposition(step.snapshot.draft, library: old)
            for id in Set(step.snapshot.draft.compactMap(\.source)) where graph.entries[id] == nil {
                if let text = old.bodies[id] { next.snapshot.draft.materialize(id, text: text) }
            }
            next.selection = before.remap(step.selection, to: PromptComposition(next.snapshot.draft, library: graph))
            return next
        }
        back = back.map(update)
        forward = forward.map(update)
        breakGroup()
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
        change {
            step.snapshot.restore(into: &$0)
            if case .ai(let id) = step.action {
                $0.setTurnStatus(backwards ? .undone : .completed, for: id)
            }
        }
        restoring = false
        select(step.selection)
    }

    func select(_ r: NSRange, revealChange: Bool = false) {
        self.revealChange = revealChange
        selection = composition.normalized(r)
        jump &+= 1
    }

    func type(_ text: String, range: NSRange, typing: Bool = false) {
        let r = composition.normalized(range)
        change(typing ? .typing : .edit) { $0.draft = composition.splice(r, with: [.init(text: text)]) }
        selection = NSRange(location: r.location + text.utf16.count, length: 0)
    }

    func insert(_ entry: PromptEntry) {
        let text = self.text(of: entry)
        guard !text.isEmpty else { issue = "没有启用的内容"; return }
        let original = composition.raw
        let at = selection.clipped(to: original.utf16.count).location
        let prefix = at == original.utf16.count && !original.isEmpty && !original.hasSuffix("\n") && original != "/goal "
        insertReference(entry.id, range: .init(location: at, length: 0), prefix: prefix)
    }

    func insertReference(_ id: UUID, range: NSRange, prefix: Bool = false) {
        guard let text = library.bodies[id], !text.isEmpty else { return }
        let layout = composition
        let r = layout.normalized(range)
        var parts: [PromptBlock] = []
        if prefix { parts.append(.init(text: "\n")) }
        parts.append(.init(source: id, inline: true))
        change { $0.draft = layout.splice(r, with: parts) }
        frequency.record(id)
        select(.init(location: r.location + text.utf16.count + (prefix ? 1 : 0), length: 0))
    }

    func text(of entry: PromptEntry) -> String { library.bodies[entry.id] ?? "" }

    func resetDraft() {
        agent.cancel(self)
        agent.instruction = ""
        restoring = true
        var next = document
        next.draft = []
        next.memory = []
        next.draftID = UUID()
        next.pictures = next.pictures?.filter { key, _ in
            next.entries.contains { $0.blocks.contains { $0.text.contains(key) } } || next.recovered.contains { $0.text.contains(key) }
        }
        document = next
        history = PromptHistory()
        restoring = false
        issue = nil
        showMarks = true
        select(.init())
        flush()
    }

    var goal: Bool {
        let layout = composition
        return layout.raw.hasPrefix("/goal ") && (layout.links.first?.range.location ?? 6) >= 6
    }
    func toggleGoal() {
        let old = selection
        let layout = composition
        let remove = goal
        change {
            if remove { $0.type("", in: .init(location: 0, length: 6)) }
            else { $0.draft = layout.splice(.init(location: 0, length: 0), with: [.init(text: "/goal ")]) }
        }
        let start = max(0, old.location + (remove ? -6 : 6))
        select(.init(location: start, length: max(0, NSMaxRange(old) + (remove ? -6 : 6) - start)))
    }

    @discardableResult
    func copyDraft(to board: NSPasteboard = .general, toast: OperationFeedback? = nil) -> Bool {
        let layout = composition
        let range = selection.length > 0 ? layout.normalized(selection) : layout.full
        return copy((layout.raw as NSString).substring(with: range), id: document.draftID, to: board,
                    toast: toast, success: selection.length > 0 ? "已复制选区" : "已复制全文")
    }
}
