import Foundation

extension String {
    var promptTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct PromptBlock: Codable, Identifiable, Equatable {
    var id = UUID()
    var source: UUID?
    var text = ""
    var enabled = true
    // Missing values are the legacy paragraph separator and unmarked text.
    var inline: Bool?
    var marks: [PromptMark]?
}

struct PromptEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    var title = ""
    var blocks = [PromptBlock()]
    var tags = Set<UUID>()
    var folderID: UUID?
    var created = Date()
    var updated = Date()
    var allowsAIReference = true
    var sources: [UUID] { blocks.compactMap(\.source) }
}

extension PromptEntry {
    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        id = try data.decode(UUID.self, forKey: .id)
        title = try data.decode(String.self, forKey: .title)
        blocks = try data.decode([PromptBlock].self, forKey: .blocks)
        tags = try data.decode(Set<UUID>.self, forKey: .tags)
        folderID = try data.decodeIfPresent(UUID.self, forKey: .folderID)
        created = try data.decode(Date.self, forKey: .created)
        updated = try data.decode(Date.self, forKey: .updated)
        allowsAIReference = try data.decodeIfPresent(Bool.self, forKey: .allowsAIReference) ?? true
    }
}

struct PromptGroup: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
}

enum PromptTagColor: String, Codable, CaseIterable {
    case teal, orange, purple, blue, pink, green, yellow
}

struct PromptTag: Codable, Identifiable, Equatable {
    var id = UUID()
    var group: UUID
    var name: String
    var color: PromptTagColor?
    var order: Int?
}

enum PromptSort: String, CaseIterable, Codable {
    case updated = "最近更新", created = "创建时间", title = "名称", manual = "手动排序"
}

// Resolve the graph once per library revision. Newlines belong to the insertion
// site, while a disabled parent disables its entire subtree.
struct PromptLibrary: Sendable {
    private(set) var entries: [UUID: PromptEntry] = [:]
    private(set) var dates: [UUID: Date] = [:]
    private(set) var bodies: [UUID: String] = [:]
    // Entries whose full, flattened text contains at least one manual-only passage.
    private(set) var containsManualText = Set<UUID>()
    private(set) var invalid = false

    init(_ items: [PromptEntry]) {
        for item in items {
            if entries.updateValue(item, forKey: item.id) != nil { invalid = true; return }
        }
        var path = Set<UUID>()
        var total = 0
        for item in items {
            resolve(item.id, path: &path, total: &total)
            if invalid { return }
        }
    }

    private mutating func resolve(_ id: UUID, path: inout Set<UUID>, total: inout Int) {
        if bodies[id] != nil { return }
        guard let entry = entries[id], path.count < 256, path.insert(id).inserted else { invalid = true; return }
        defer { path.remove(id) }
        var date = entry.updated
        var raw = ""
        for block in entry.blocks {
            var text = block.text
            if let source = block.source {
                resolve(source, path: &path, total: &total)
                guard !invalid, let resolved = bodies[source], let updated = dates[source] else { invalid = true; return }
                text = resolved
                date = max(date, updated)
            }
            guard block.enabled, !text.isEmpty else { continue }
            if !entry.allowsAIReference || block.source.map(containsManualText.contains) == true {
                containsManualText.insert(id)
            }
            // Bound pathological expansions before allocating the concatenation.
            total += text.utf8.count
            guard total <= 64_000_000 else { invalid = true; return }
            if !raw.isEmpty && block.inline != true { raw += "\n" }
            raw += text
        }
        bodies[id] = raw
        dates[id] = date
    }

    func exposesTextOnRemoval(of id: UUID, in parent: PromptEntry) -> Bool {
        parent.allowsAIReference && containsManualText.contains(id) &&
            parent.blocks.contains { $0.enabled && $0.source == id }
    }

    func circularChoices(for id: UUID) -> Set<UUID> {
        var result: Set<UUID> = [id]
        var parents: [UUID: [UUID]] = [:]
        for item in entries.values {
            for child in item.sources { parents[child, default: []].append(item.id) }
        }
        var pending = [id]
        while let child = pending.popLast() {
            for parent in parents[child] ?? [] where result.insert(parent).inserted { pending.append(parent) }
        }
        return result
    }
}

struct PromptDocument: Codable, Sendable {
    var version = 2
    var enabled = false
    var size = CGSize(width: 1080, height: 700)
    var pictures: [String: String]?
    var sort = PromptSort.updated
    var entries: [PromptEntry] = []
    var folders: [PromptFolder]?
    var manualOrder: [UUID]?
    var foldedFolders: Set<UUID>?
    var groups: [PromptGroup] = []
    var tags: [PromptTag] = []
    var draft: [PromptBlock] = []
    var recovered: [PromptBlock] = []
    var connections: [PromptConnection] = []
    var selectedConnection: UUID?
    var instructions = PromptInstructions()
    var quickShortcut: ShortcutBinding?
    var memory: [PromptTurn] = [] {
        didSet { validateDigest() }
    }
    var draftID = UUID() {
        didSet { if draftID != oldValue { digest = nil } }
    }
    var digest: PromptDigest?

    mutating func validateDigest() {
        if let digest, !digest.matches(effectiveMemory) { self.digest = nil }
    }

    var canCompact: Bool {
        effectiveMemory.count > (digest?.count ?? 0) + PromptDigest.recent
    }

    var effectiveMemory: [PromptTurn] { memory.filter(\.isEffective) }

    mutating func setTurnStatus(_ status: PromptTurn.Status, for id: UUID) {
        // Removing a turn is permanent, even if its edit is later redone.
        guard let index = memory.lastIndex(where: { $0.id == id }) else { return }
        if status == .cancelled, let q = memory[index].work?.question {
            let content = ([q.displayText] + q.options).joined(separator: "\n")
            memory[index].feedback = .init(text: content, replyOnly: false)
        }
        memory[index].status = status
        if status != .running { memory[index].work = nil }
    }

    var connection: PromptConnection? {
        connections.first { $0.id == selectedConnection && $0.model != nil }
    }

    var contextCapacity: Int? {
        guard let capacity = connection?.model?.capabilities.context, capacity > 0 else { return nil }
        return capacity
    }

    func impact(of id: UUID, in graph: PromptLibrary, additional: [PromptEntry] = []) -> String {
        let impact = PromptImpact(id, document: self, graph: graph)
        var lines = [String]()
        if !impact.direct.isEmpty { lines.append("直接引用　" + impact.direct.map(\.title).joined(separator: "、")) }
        if !impact.indirect.isEmpty { lines.append("间接引用　" + impact.indirect.map(\.title).joined(separator: "、")) }
        let affected = Set([id] + (impact.direct + impact.indirect).map(\.id))
        let unsaved = additional.filter { !affected.contains($0.id) }
        if !unsaved.isEmpty { lines.append("编辑中　" + unsaved.map(\.title).joined(separator: "、")) }
        if impact.draft || !impact.via.isEmpty { lines.append("当前草稿") }
        return lines.joined(separator: "\n")
    }

    func references(_ id: UUID) -> [PromptEntry] {
        entries.filter { $0.sources.contains(id) }
    }

    func effectiveUpdate(_ entry: PromptEntry) -> Date {
        PromptLibrary(entries).dates[entry.id] ?? entry.updated
    }

    mutating func save(_ entry: PromptEntry, now: Date = Date()) {
        var copy = entry
        copy.title = copy.title.promptTrimmed
        copy.updated = now
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            copy.created = entries[index].created
            var original = entries[index]
            original.updated = now
            original.folderID = copy.folderID
            if original == copy { copy.updated = entries[index].updated }
            if entries[index].folderID != copy.folderID { manualOrder?.removeAll { $0 == copy.id } }
            guard entries[index] != copy else { return }
            entries[index] = copy
        } else {
            copy.created = now
            entries.append(copy)
        }
    }

    mutating func remove(_ entry: PromptEntry) {
        guard let text = PromptLibrary(entries).bodies[entry.id] else { return }
        for i in entries.indices where entries[i].sources.contains(entry.id) {
            entries[i].blocks.materialize(entry.id, text: text)
            entries[i].updated = Date()
        }
        draft.materialize(entry.id, text: text)
        entries.removeAll { $0.id == entry.id }
        manualOrder?.removeAll { $0 == entry.id }
    }

    func matches(search: String, filter: Set<UUID>, requiringAll: Set<UUID> = [],
                 index: PromptIndex? = nil, library: PromptLibrary? = nil) -> [PromptEntry] {
        let facets = Dictionary(grouping: tags.filter { filter.contains($0.id) }, by: \.group)
        let results = entries.filter { item in
            facets.allSatisfy { key, group in
                requiringAll.contains(key) ? group.allSatisfy { item.tags.contains($0.id) }
                    : group.contains { item.tags.contains($0.id) }
            }
        }
        let graph = library ?? PromptLibrary(entries)
        let order = sort == .manual ? manualPositions : [:]
        let dates = results.map { item -> (PromptEntry, Date) in
            switch sort {
            case .updated: (item, graph.dates[item.id] ?? item.updated)
            case .created: (item, item.created)
            case .title, .manual: (item, .distantPast)
            }
        }
        let sorted = dates.sorted { a, b in
            if sort == .manual { return order[a.0.id, default: .max] < order[b.0.id, default: .max] }
            if a.1 != b.1 { return a.1 > b.1 }
            let comparison = a.0.title.localizedStandardCompare(b.0.title)
            return comparison == .orderedSame ? a.0.id.uuidString < b.0.id.uuidString : comparison == .orderedAscending
        }.map(\.0)
        guard !search.promptTrimmed.isEmpty else { return sorted }
        let byID = Dictionary(uniqueKeysWithValues: sorted.map { ($0.id, $0) })
        return (index ?? PromptIndex(document: self, entries: sorted, library: graph)).rank(search).compactMap { byID[$0] }
    }

    func orderedTags(_ group: UUID) -> [PromptTag] {
        let counts = entries.reduce(into: [UUID: Int]()) { counts, item in
            for id in item.tags { counts[id, default: 0] += 1 }
        }
        return tags.filter { $0.group == group }.sorted {
            if $0.order != $1.order { return ($0.order ?? .max) < ($1.order ?? .max) }
            let a = counts[$0.id, default: 0], b = counts[$1.id, default: 0]
            return a != b ? a > b : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    mutating func moveTag(_ tag: PromptTag, by delta: Int) {
        var ordered = orderedTags(tag.group)
        guard let i = ordered.firstIndex(where: { $0.id == tag.id }), ordered.indices.contains(i + delta) else { return }
        ordered.swapAt(i, i + delta)
        let ranks = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($1.id, $0) })
        for i in tags.indices where tags[i].group == tag.group { tags[i].order = ranks[tags[i].id] }
    }

    mutating func removeTag(_ id: UUID) {
        tags.removeAll { $0.id == id }
        for index in entries.indices { entries[index].tags.remove(id) }
    }

    func validate() throws {
        func unique<T: Identifiable>(_ array: [T]) -> Bool { Set(array.map(\.id)).count == array.count }
        let library = PromptLibrary(entries)
        guard version == 2, size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              unique(entries), validFolders, unique(draft), unique(tags), unique(groups), unique(memory), unique(connections),
              connections.allSatisfy({ unique($0.models) && $0.model != nil && $0.baseURL != nil }),
              selectedConnection == nil || connection != nil,
              draft.allSatisfy({ $0.enabled && ($0.source.map(library.bodies.keys.contains) ?? true) }),
              entries.allSatisfy({ !$0.blocks.isEmpty && unique($0.blocks) }),
              tags.allSatisfy({ tag in groups.contains { $0.id == tag.group } }),
              !library.invalid else { throw CocoaError(.fileReadCorruptFile) }
    }
}

struct PromptImpact: Equatable {
    let direct: [PromptEntry]
    let indirect: [PromptEntry]
    let draft: Bool
    let via: [PromptEntry]

    init(_ id: UUID, document: PromptDocument, graph: PromptLibrary) {
        let affected = graph.circularChoices(for: id)
        direct = document.references(id)
        indirect = document.entries.filter { $0.id != id && affected.contains($0.id) && !$0.sources.contains(id) }
        let sources = Set(document.draft.compactMap(\.source))
        draft = sources.contains(id)
        via = (direct + indirect).filter { sources.contains($0.id) }
    }
}
