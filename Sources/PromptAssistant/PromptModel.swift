import Foundation

struct PromptField: Identifiable, Hashable {
    var name: String
    var fallback: String
    var options: [String]
    var id: String { name }

    // Only names inside double braces are substitutions. Values are never parsed again.
    static let expression = try! NSRegularExpression(pattern: #"\{\{([^{}\r\n]+)\}\}"#)
    static func matches(_ text: String) -> [(NSRange, PromptField)] {
        let source = text as NSString
        return expression.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            let pieces = source.substring(with: match.range(at: 1)).components(separatedBy: "|")
            let head = pieces[0].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = head.first?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
            let options = pieces.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return (match.range, Self(name: name, fallback: head.count == 2 ? String(head[1]) : "", options: options))
        }
    }

    static func unique(in blocks: [PromptBlock]) -> [Self] {
        var names = Set<String>()
        return blocks.filter(\.enabled).flatMap { matches($0.text).map(\.1) }.filter { names.insert($0.name).inserted }
    }

    static func render(_ blocks: [PromptBlock], values: [String: String]) -> String {
        var resolved = values
        for field in unique(in: blocks) where resolved[field.name] == nil {
            resolved[field.name] = field.fallback
        }
        var result = ""
        for block in blocks where block.enabled {
            let text = NSMutableString(string: block.text)
            for (range, field) in matches(block.text).reversed() {
                text.replaceCharacters(in: range, with: resolved[field.name] ?? "")
            }
            if text.length == 0 { continue }
            if !result.isEmpty && block.inline != true { result += "\n" }
            result += text as String
        }
        return result
    }
}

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
    var created = Date()
    var updated = Date()
    var sources: [UUID] { blocks.compactMap(\.source) }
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
    case updated = "最近更新", created = "创建时间", title = "名称"
}

// Resolve the graph once per library revision. Newlines belong to the insertion
// site, while a disabled parent disables its entire subtree.
struct PromptLibrary: Sendable {
    private(set) var entries: [UUID: PromptEntry] = [:]
    private(set) var dates: [UUID: Date] = [:]
    private(set) var bodies: [UUID: String] = [:]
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
            // Bound pathological expansions before allocating the concatenation.
            total += text.utf8.count
            guard total <= 64_000_000 else { invalid = true; return }
            if !raw.isEmpty && block.inline != true { raw += "\n" }
            raw += text
        }
        bodies[id] = raw
        dates[id] = date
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
    var groups: [PromptGroup] = []
    var tags: [PromptTag] = []
    var draft: [PromptBlock] = []
    var values: [String: String] = [:]
    var recovered: [PromptBlock] = []
    var connections: [PromptConnection] = []
    var selectedConnection: UUID?
    var instructions = PromptInstructions()
    var memory: [PromptTurn] = []
    var draftID = UUID()

    var connection: PromptConnection? {
        connections.first { $0.id == selectedConnection && $0.model != nil }
    }

    func references(_ id: UUID) -> [PromptEntry] {
        entries.filter { $0.sources.contains(id) }
    }

    func resolved(_ item: PromptEntry) -> [PromptBlock] {
        let library = PromptLibrary(entries)
        return item.blocks.map { part in
            PromptBlock(text: part.source.flatMap { library.bodies[$0] } ?? part.text,
                        enabled: part.enabled, inline: part.inline)
        }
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
            guard original != copy else { return }
            entries[index] = copy
        } else {
            copy.created = now
            entries.append(copy)
        }
    }

    mutating func remove(_ entry: PromptEntry) {
        guard let text = PromptLibrary(entries).bodies[entry.id] else { return }
        for i in entries.indices {
            for j in entries[i].blocks.indices where entries[i].blocks[j].source == entry.id {
                entries[i].blocks[j].source = nil
                entries[i].blocks[j].text = text
                entries[i].updated = Date()
            }
        }
        entries.removeAll { $0.id == entry.id }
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
        let dates = results.map { item -> (PromptEntry, Date) in
            switch sort {
            case .updated: (item, graph.dates[item.id] ?? item.updated)
            case .created: (item, item.created)
            case .title: (item, .distantPast)
            }
        }
        let sorted = dates.sorted { a, b in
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
        guard version == 2, size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              unique(entries), unique(draft), unique(tags), unique(groups), unique(memory), unique(connections),
              connections.allSatisfy({ unique($0.models) && $0.model != nil && $0.baseURL != nil }),
              selectedConnection == nil || connection != nil,
              draft.allSatisfy({ $0.source == nil && $0.enabled }),
              entries.allSatisfy({ !$0.blocks.isEmpty && unique($0.blocks) }),
              tags.allSatisfy({ tag in groups.contains { $0.id == tag.group } }),
              !PromptLibrary(entries).invalid else { throw CocoaError(.fileReadCorruptFile) }
    }
}
