import SwiftUI

// Paths identify occurrences, not just sources. The same block can appear
// several times in the visible document through different parent references.
struct PromptOccurrence: Equatable {
    let path: [UUID]
    let source: UUID
    let range: NSRange
}

struct PromptLibraryLayout {
    let composition: PromptComposition
    let references: [PromptOccurrence]

    init(root: UUID, graph: PromptLibrary) {
        let body = graph.bodies[root] ?? ""
        composition = PromptComposition([PromptBlock(text: body)])
        var refs: [PromptOccurrence] = []
        func visit(_ id: UUID, _ path: [UUID], _ start: Int) {
            guard let item = graph.entries[id] else { return }
            var at = start
            for part in item.blocks where part.enabled {
                let text = part.source.flatMap { graph.bodies[$0] } ?? part.text
                guard !text.isEmpty else { continue }
                if at != start && part.inline != true { at += 1 }
                if let source = part.source {
                    let occurrence = PromptOccurrence(path: path + [part.id], source: source,
                                                      range: NSRange(location: at, length: text.utf16.count))
                    refs.append(occurrence)
                    visit(source, occurrence.path, at)
                }
                at += text.utf16.count
            }
        }
        visit(root, [], 0)
        references = refs
    }

    func enclosing(_ range: NSRange, armed: [UUID]? = nil) -> PromptOccurrence? {
        references.last { ref in
            let r = ref.range
            if range.length == 0 && ref.path != armed {
                return r.location < range.location && range.location < NSMaxRange(r)
            }
            return r.location <= range.location && NSMaxRange(range) <= NSMaxRange(r)
        }
    }

    func crossings(_ range: NSRange) -> [PromptOccurrence] {
        guard range.length > 0 else { return [] }
        return references.filter {
            let hit = NSIntersectionRange($0.range, range).length
            return hit > 0 && hit < range.length
        }
    }
}

// A transaction owns just the library changes. It never snapshots the live
// draft, provider configuration, usage or other unrelated parts of the app.
@MainActor
final class PromptLibraryEdit: ObservableObject {
    struct State {
        var edits: [UUID: PromptEntry] = [:]
        var selection = NSRange()
        var armed: [UUID]?
    }

    struct Change {
        let range: NSRange
        let parts: [PromptBlock]
        var extraction: PromptEntry?
    }

    struct Pending {
        let reference: PromptOccurrence
        let change: Change

        func preview(in text: String) -> String {
            let before = (text as NSString).substring(with: reference.range) as NSString
            let range = change.range.shifted(-reference.range.location)
            let replacement = change.parts.map(\.text).joined()
            let value = before.replacingCharacters(in: range, with: replacement)
            let point = String.Index(utf16Offset: range.location + replacement.utf16.count, in: value)
            return String(value[..<point].suffix(60)) + String(value[point...].prefix(55))
        }
    }

    let original: PromptEntry
    private let baseline: [UUID: PromptEntry]
    private(set) var graph: PromptLibrary
    private(set) var layout: PromptLibraryLayout
    @Published private(set) var state = State()
    @Published private(set) var pending: Pending?
    @Published var message: String?
    private(set) var revision = 0
    private var back: [State] = [], forward: [State] = []
    private var lastTyping = Date.distantPast
    weak var view: PromptLibraryTextView?

    init(entry: PromptEntry, library: PromptLibrary) {
        original = entry
        baseline = library.entries
        var entries = baseline
        entries[entry.id] = entry
        graph = PromptLibrary(Array(entries.values))
        layout = PromptLibraryLayout(root: entry.id, graph: graph)
    }

    var canUndo: Bool { !back.isEmpty }
    var canRedo: Bool { !forward.isEmpty }
    var selection: NSRange { state.selection }
    var selectedText: String { (layout.composition.raw as NSString).substring(with: selection) }
    var crosses: Bool { !layout.crossings(selection).isEmpty && !layout.references.contains { $0.range == selection } }
    var current: PromptOccurrence? {
        if crosses { return nil }
        return layout.enclosing(selection, armed: state.armed)
    }

    var shared: [PromptEntry] {
        state.edits.values.filter { $0.id != original.id && baseline[$0.id] != nil && baseline[$0.id] != $0 }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var affected: [PromptEntry] {
        var ids = Set<UUID>()
        for entry in shared { ids.formUnion(graph.circularChoices(for: entry.id)) }
        ids.remove(original.id)
        ids.subtract(shared.map(\.id))
        return ids.compactMap { graph.entries[$0] }.filter { baseline[$0.id] != nil }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func select(_ range: NSRange) {
        guard pending == nil else { return }
        let r = range.clipped(to: layout.composition.length)
        guard r != selection else { return }
        lastTyping = .distantPast
        message = nil
        var next = state
        next.selection = r
        if layout.enclosing(r, armed: next.armed)?.path != next.armed { next.armed = nil }
        state = next
    }

    func narrow(toReference: Bool) {
        let hits = layout.crossings(selection)
        var at = selection.location
        for hit in hits {
            if toReference { select(NSIntersectionRange(selection, hit.range)); return }
            if hit.range.location > at {
                select(NSRange(location: at, length: hit.range.location - at))
                return
            }
            at = max(at, NSMaxRange(hit.range))
        }
        if at < NSMaxRange(selection) { select(NSRange(location: at, length: NSMaxRange(selection) - at)) }
        else { message = "选区内没有独立正文" }
    }

    func arm(_ ref: PromptOccurrence?) {
        state.armed = ref?.path
        lastTyping = .distantPast
        view?.focus()
    }

    func request(_ change: Change, typing: Bool = false) {
        guard pending == nil else { return }
        let r = change.range
        let composition = layout.composition
        guard r.clipped(to: composition.length) == r, Range(r, in: composition.raw) != nil,
              composition.rawRange(composition.displayRange(r)) == r else { return }
        message = nil
        let empty = change.parts.isEmpty
        if empty, let whole = layout.references.first(where: { $0.range == r }) {
            // Removing a link never deletes its source.
            apply(change, local: whole)
            return
        }
        if !layout.crossings(r).isEmpty {
            select(r)
            message = "请分别修改正文和引用"
            return
        }
        if let ref = layout.enclosing(r, armed: state.armed) {
            if state.armed == ref.path { apply(change, shared: ref, typing: typing) }
            else { pending = Pending(reference: ref, change: change) }
        } else { apply(change, typing: typing) }
    }

    func replace(_ r: NSRange, with text: String, typing: Bool = false) {
        request(Change(range: r, parts: text.isEmpty ? [] : [.init(text: text, inline: true)]), typing: typing)
    }

    func resolve(shared: Bool?) {
        guard let request = pending else { return }
        pending = nil
        if let shared {
            if shared { apply(request.change, shared: request.reference) }
            else { apply(request.change, local: request.reference) }
        }
        view?.focus()
    }

    func detach(_ ref: PromptOccurrence) {
        let text = (layout.composition.raw as NSString).substring(with: ref.range)
        apply(Change(range: ref.range, parts: [.init(text: text, inline: true)]), local: ref, keepSelection: true)
        view?.focus()
    }

    func removeAdjacent(backwards: Bool) -> Bool {
        guard selection.length == 0, let hit = layout.references.first(where: {
            $0.path != state.armed && (backwards ? NSMaxRange($0.range) : $0.range.location) == selection.location
        }) else { return false }
        replace(hit.range, with: "")
        return true
    }

    func extract(_ title: String) {
        guard selection.length > 0 else { return }
        let item = PromptEntry(title: title, blocks: [.init(text: selectedText)])
        request(Change(range: selection, parts: [.init(source: item.id, inline: true)], extraction: item))
    }

    func insert(_ id: UUID) {
        request(Change(range: selection, parts: [.init(source: id, inline: true)]))
    }

    // Materialize paragraph separators only in the edited owner. For a local
    // change expand the path to this occurrence, keeping sibling links intact.
    private func segments(_ entry: PromptEntry, expanding path: ArraySlice<UUID>) -> [PromptBlock] {
        var output: [PromptBlock] = []
        var hasContent = false
        for var block in entry.blocks {
            let body = block.source.flatMap { graph.bodies[$0] } ?? block.text
            guard block.enabled, !body.isEmpty else { output.append(block); continue }
            if hasContent && block.inline != true { output.append(.init(text: "\n", inline: true)) }
            hasContent = true
            block.inline = true
            if block.id == path.first, let id = block.source, let source = graph.entries[id] {
                for var copy in segments(source, expanding: path.dropFirst()) where copy.enabled {
                    copy.id = UUID()
                    output.append(copy)
                }
            } else { output.append(block) }
        }
        return output
    }

    private func splice(_ parts: [PromptBlock], range: NSRange, replacement: [PromptBlock]) -> [PromptBlock] {
        var before: [PromptBlock] = [], after: [PromptBlock] = []
        var at = 0
        for block in parts {
            let t = (block.source.flatMap { graph.bodies[$0] } ?? block.text) as NSString
            let end = at + (block.enabled ? t.length : 0)
            if end <= range.location { before.append(block) }
            else if at >= NSMaxRange(range) || end == at { after.append(block) }
            else {
                if at < range.location { before.append(.init(text: t.substring(to: range.location-at), inline: true)) }
                if end > NSMaxRange(range) { after.append(.init(text: t.substring(from: NSMaxRange(range)-at), inline: true)) }
            }
            at = end
        }
        var result: [PromptBlock] = []
        for part in before + replacement + after {
            if part.enabled && part.source == nil {
                if part.text.isEmpty { continue }
                if let last = result.last, last.source == nil && last.enabled {
                    result[result.count-1].text += part.text
                    continue
                }
            }
            result.append(part)
        }
        return result.isEmpty ? [PromptBlock()] : result
    }

    private func apply(_ change: Change, shared ref: PromptOccurrence? = nil, local: PromptOccurrence? = nil,
                       typing: Bool = false, keepSelection: Bool = false) {
        var next = state
        let id = ref?.source ?? original.id
        guard var entry = graph.entries[id] else { return }
        let start = ref?.range.location ?? 0
        let r = change.range.shifted(-start)
        if let local, local.range == change.range, change.parts.isEmpty, local.path.count == 1 {
            // The implicit paragraph break belongs to the insertion site.
            entry.blocks.removeAll { $0.id == local.path.first }
            if entry.blocks.isEmpty { entry.blocks = [PromptBlock()] }
        } else {
            entry.blocks = splice(segments(entry, expanding: ArraySlice(local?.path ?? [])), range: r, replacement: change.parts)
        }
        next.edits[id] = entry
        if let new = change.extraction { next.edits[new.id] = new }
        let updated = makeGraph(next)
        guard !updated.invalid else { message = "无法保存循环引用或过大的内容"; return }
        let projection = PromptLibraryLayout(root: original.id, graph: updated)
        let offset = ref.flatMap { link in projection.references.first { $0.path == link.path }?.range.location } ?? 0
        let inserted = change.parts.reduce(0) { $0 + ($1.source.flatMap { updated.bodies[$0] } ?? $1.text).utf16.count }
        if !keepSelection {
            next.selection = NSRange(location: offset + r.location + inserted, length: 0).clipped(to: projection.composition.length)
        }
        next.armed = ref?.path
        let merge = typing && selection.length == 0 && state.armed == next.armed &&
            Date().timeIntervalSince(lastTyping) < 0.75
        if !merge {
            back.append(state)
            if back.count > 100 { back.removeFirst() }
        }
        lastTyping = typing ? Date() : .distantPast
        forward.removeAll()
        install(next, updated, projection)
    }

    private func makeGraph(_ value: State) -> PromptLibrary {
        var entries = baseline
        entries[original.id] = original
        for (id, item) in value.edits { entries[id] = item }
        return PromptLibrary(Array(entries.values))
    }

    private func install(_ next: State, _ library: PromptLibrary, _ projection: PromptLibraryLayout) {
        graph = library
        layout = projection
        revision &+= 1
        state = next
        message = nil
    }

    func undo(redo: Bool = false) {
        guard pending == nil, let next = redo ? forward.popLast() : back.popLast() else { return }
        if redo { back.append(state) } else { forward.append(state) }
        let library = makeGraph(next)
        lastTyping = .distantPast
        install(next, library, PromptLibraryLayout(root: original.id, graph: library))
        view?.focus()
    }

    func merging(into live: PromptDocument, title: String, tags: Set<UUID>,
                 newTags: [PromptTag], groups: [PromptGroup]) throws -> PromptDocument {
        var doc = live
        doc.groups += groups
        doc.tags += newTags
        var reachable = Set<UUID>()
        var queue = [original.id] + shared.map(\.id)
        while let id = queue.popLast() {
            guard reachable.insert(id).inserted else { continue }
            guard let entry = graph.entries[id] else { throw PromptFailure.invalidReply }
            queue += entry.sources.filter { !reachable.contains($0) }
        }
        for id in reachable where id == original.id || state.edits[id] != nil {
            guard var item = graph.entries[id], baseline[id] == live.entries.first(where: { $0.id == id })
            else { throw PromptFailure.stale }
            if id == original.id { item.title = title; item.tags = tags }
            guard !item.title.promptTrimmed.isEmpty, item.blocks.contains(where: { $0.source != nil || !$0.text.promptTrimmed.isEmpty })
            else { throw PromptFailure.invalidReply }
            item.tags.formIntersection(doc.tags.map(\.id))
            doc.save(item)
        }
        try doc.validate()
        return doc
    }
}
