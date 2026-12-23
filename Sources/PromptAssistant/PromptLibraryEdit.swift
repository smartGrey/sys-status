import SwiftUI

// One session per open level. Undo records only this level's text, never a
// snapshot of the library. Child commits are independent transactions.
@MainActor
final class PromptLibraryEdit: ObservableObject {
    struct State {
        var blocks: [PromptBlock]
        var selection = NSRange()
    }

    let original: PromptEntry
    let baseline: PromptEntry?
    let ancestors: Set<UUID>
    var id: UUID { original.id }
    @Published var title: String
    @Published var folderID: UUID?
    @Published var tags: Set<UUID>
    @Published var newTags: [PromptTag] = []
    @Published var groups: [PromptGroup] = []
    @Published var allowsAIReference: Bool
    @Published private(set) var state: State {
        didSet {
            if state.blocks != oldValue.blocks { layout = PromptComposition(state.blocks, library: graph) }
        }
    }
    private(set) var graph: PromptLibrary
    private(set) var pictures: [String: String] = [:]
    private var back: [State] = []
    private var forward: [State] = []
    private var last = Date.distantPast
    var scroll: NSPoint?
    weak var view: PromptTextView?

    init(entry: PromptEntry, library: PromptLibrary, ancestors: Set<UUID> = []) {
        original = entry
        baseline = library.entries[entry.id]
        graph = library
        self.ancestors = ancestors
        title = entry.title
        folderID = entry.folderID
        tags = entry.tags
        allowsAIReference = entry.allowsAIReference
        state = State(blocks: entry.blocks)
        layout = PromptComposition(entry.blocks, library: library)
    }

    private(set) var layout: PromptComposition
    var selection: NSRange { state.selection }
    var dirty: Bool { contentChanged || folderID != original.folderID }
    var contentChanged: Bool {
        title != original.title || tags != original.tags || allowsAIReference != original.allowsAIReference ||
            state.blocks != original.blocks || !newTags.isEmpty || !groups.isEmpty
    }
    var excluded: Set<UUID> {
        ancestors.union([id]).reduce(into: Set<UUID>()) { $0.formUnion(graph.circularChoices(for: $1)) }
    }

    func refresh(_ library: PromptLibrary) {
        func updated(_ old: State) -> State {
            let before = PromptComposition(old.blocks, library: graph)
            let after = PromptComposition(old.blocks, library: library)
            return State(blocks: old.blocks, selection: before.remap(old.selection, to: after))
        }
        back = back.map(updated)
        forward = forward.map(updated)
        state = updated(state)
        graph = library
        layout = PromptComposition(state.blocks, library: library)
        last = .distantPast
    }

    func select(_ range: NSRange) {
        let next = layout.normalized(range)
        if state.selection != next {
            state.selection = next
            last = .distantPast
        }
    }

    func replace(_ range: NSRange, with text: String, typing: Bool = false, images: [String: String] = [:]) {
        pictures.merge(images) { _, path in path }
        apply(range, parts: [.init(text: text)], typing: typing)
    }

    func insert(_ source: UUID, replacing query: NSRange? = nil) {
        guard !excluded.contains(source), graph.bodies[source]?.promptTrimmed.isEmpty == false else { return }
        apply(query ?? selection, parts: [.init(source: source)], typing: false)
    }

    private func apply(_ range: NSRange, parts: [PromptBlock], typing: Bool) {
        let current = layout
        let r = current.normalized(range)
        let blocks = current.splice(r, with: parts)
        if !typing || Date().timeIntervalSince(last) > 0.8 {
            back.append(state)
            if back.count > 100 { back.removeFirst() }
        }
        forward.removeAll()
        last = typing ? Date() : .distantPast
        let end = r.location + PromptComposition(parts, library: graph).length
        state = State(blocks: blocks, selection: NSRange(location: end, length: 0))
    }

    func undo(redo: Bool = false) {
        guard let step = redo ? forward.popLast() : back.popLast() else { return }
        if redo { back.append(state) } else { forward.append(state) }
        state = step
        last = .distantPast
        view?.sync()
    }

    func merging(into live: PromptDocument) throws -> PromptDocument {
        guard baseline == live.entries.first(where: { $0.id == id }) else { throw PromptFailure.stale }
        guard !title.promptTrimmed.isEmpty, !layout.raw.promptTrimmed.isEmpty else { throw PromptFailure.invalidReply }
        var doc = live
        doc.groups += groups
        doc.tags += newTags
        var item = original
        item.title = title
        item.folderID = folderID
        item.tags = tags.intersection(doc.tags.map(\.id))
        item.allowsAIReference = allowsAIReference
        item.blocks = state.blocks
        for token in PromptComposition.images(in: layout.raw) {
            guard let path = pictures[token] else { continue }
            if doc.pictures == nil { doc.pictures = [:] }
            doc.pictures?[token] = path
        }
        doc.save(item)
        try doc.validate()
        return doc
    }
}
