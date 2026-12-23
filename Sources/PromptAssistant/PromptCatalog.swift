import Foundation

/// One representation of library material for both model input and the context preview.
struct PromptCatalog: Sendable {
    enum Format { case expanded, compact }
    static let omission = "〔此处已省略引用〕"

    let ordered: [PromptEntry]
    let graph: PromptLibrary
    private var labels: [UUID: String] = [:]
    private var numbers: [UUID: String] = [:]

    init(graph library: PromptLibrary, tags: [PromptTag], groups: [PromptGroup]) throws {
        guard !library.invalid else { throw PromptFailure.missingAsset }
        graph = try Self.visibleLibrary(library)
        guard !graph.invalid else { throw PromptFailure.tooLarge }
        ordered = graph.entries.values.sorted { $0.id.uuidString < $1.id.uuidString }
        let groups = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })
        let tags = Dictionary(uniqueKeysWithValues: tags.map { tag in
            (tag.id, [groups[tag.group], tag.name].compactMap { $0 }.joined(separator: "/"))
        })
        for (i, item) in ordered.enumerated() {
            try Task.checkCancellation()
            let names = item.tags.compactMap { tags[$0] }.sorted()
            labels[item.id] = names.isEmpty ? "" : " · " + names.joined(separator: "、")
            numbers[item.id] = "P\(i + 1)"
        }
    }

    // Cut links before resolving bodies. Both catalog formats, ranking and paged
    // reads must see the same text, including when a reference is several levels deep.
    private static func visibleLibrary(_ library: PromptLibrary) throws -> PromptLibrary {
        guard library.entries.values.contains(where: { !$0.allowsAIReference }) else { return library }
        var visible: [PromptEntry] = []
        for var entry in library.entries.values where entry.allowsAIReference {
            try Task.checkCancellation()
            for i in entry.blocks.indices {
                guard let source = entry.blocks[i].source, library.entries[source]?.allowsAIReference == false else { continue }
                entry.blocks[i].source = nil
                entry.blocks[i].text = library.bodies[source]?.isEmpty == false ? omission : ""
            }
            visible.append(entry)
        }
        return PromptLibrary(visible)
    }

    func searchHeader(_ item: PromptEntry) -> String {
        item.id.uuidString + " " + item.title + (labels[item.id] ?? "")
    }

    // Stop at the request budget before concatenating the entire library.
    private func write(_ format: Format, noteMarker: (String) -> Void, append: (String) throws -> Void) throws {
        func marker(_ value: String) throws {
            try append(value)
            noteMarker(value)
        }

        func number(_ id: UUID) throws -> String {
            guard let number = numbers[id] else { throw PromptFailure.missingAsset }
            return number
        }

        func body(_ item: PromptEntry) throws {
            try Task.checkCancellation()
            if format == .expanded {
                try append(graph.bodies[item.id] ?? "")
                return
            }
            var first = true
            for block in item.blocks where block.enabled {
                let source = block.source.flatMap { graph.entries[$0] }
                let text = block.source.flatMap { graph.bodies[$0] } ?? block.text
                guard !text.isEmpty else { continue }
                if !first && block.inline != true { try append("\n") }
                first = false
                guard let source else {
                    try append(text)
                    continue
                }
                try marker("〔引用 \(number(source.id))「\(source.title)」〕")
            }
        }

        guard !ordered.isEmpty else { return }
        try append("可参考的提示词库")
        for item in ordered {
            let prefix = format == .compact ? try number(item.id) + " " : ""
            try append("\n\n【\(prefix)\(item.title)\(labels[item.id] ?? "")】\n")
            try body(item)
        }
    }

    func render(_ format: Format, maxBytes: Int) throws -> (text: String, markers: Set<String>)? {
        var result = ""
        var markers = Set<String>()
        do {
            try write(format, noteMarker: { markers.insert($0) }) { piece in
                guard piece.utf8.count <= maxBytes - result.utf8.count else { throw PromptFailure.tooLarge }
                result += piece
            }
        } catch PromptFailure.tooLarge {
            return nil
        }
        return (result, markers)
    }
}

// This display estimate is independent of the conservative request size checks.
// Keep fractional counts across fragments and round only the final total.
struct PromptTokenEstimate {
    // Thirtieths of a token represent 0.3, 0.6 and 1/3 exactly.
    private var units = 0
    var tokens: Int { (units + 29) / 30 }

    static func count(_ text: String) -> Int {
        var estimate = Self()
        estimate.add(text)
        return estimate.tokens
    }

    mutating func add(_ text: String) {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0...127: units += 9
            case 0x3000...0x303F, 0xFF01...0xFF60: units += 18
            default:
                units += scalar.properties.isIdeographic ? 18 : scalar.utf8.count * 10
            }
        }
    }
}
