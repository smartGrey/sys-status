import Foundation
import NaturalLanguage

// Build once per library revision. Scores are stable for ties, so a user's
// chosen sort order still determines the order of equivalent hits.
struct PromptIndex: Sendable {
    struct Row: Sendable {
        let id: UUID
        let fields: [String]
        var counts: [String: Int]
        var length: Int
    }
    private var rows: [Row] = []
    private var documentFrequency: [String: Int] = [:]
    private var meanLength = 1.0

    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: .current)
    }

    static func terms(_ s: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.simplifiedChinese)
        tokenizer.string = s
        var tokens = tokenizer.tokens(for: s.startIndex..<s.endIndex).map { String(s[$0]) }
        var previous: Character?
        for c in s {
            if c.unicodeScalars.first?.properties.isIdeographic == true {
                if let previous { tokens.append(String(previous) + String(c)) }
                previous = c
            } else { previous = nil }
        }
        return tokens
    }

    init(document: PromptDocument, entries: [PromptEntry], library: PromptLibrary? = nil, includeFolders: Bool = true) {
        let tags = Dictionary(uniqueKeysWithValues: document.tags.map { tag in
            (tag.id, [tag.name, document.groups.first { $0.id == tag.group }?.name ?? ""].joined(separator: " "))
        })
        let graph = library ?? PromptLibrary(document.entries)
        let folders = Dictionary(uniqueKeysWithValues: (document.folders ?? []).map { ($0.id, $0.name) })
        for entry in entries {
            var labels = entry.tags.compactMap { tags[$0] }.sorted()
            if includeFolders, let name = entry.folderID.flatMap({ folders[$0] }) { labels.append(name) }
            let fields = [entry.title, labels.joined(separator: " "),
                          graph.bodies[entry.id] ?? ""].map(Self.normalize)
            var counts: [String: Int] = [:]
            var length = 0
            for (field, weight) in zip(fields, [6, 3, 1]) {
                let terms = Self.terms(field)
                length += terms.count
                for token in terms { counts[token, default: 0] += weight }
            }
            for term in counts.keys { documentFrequency[term, default: 0] += 1 }
            rows.append(Row(id: entry.id, fields: fields, counts: counts, length: length))
        }
        meanLength = max(1, Double(rows.reduce(0) { $0 + $1.length }) / Double(max(1, rows.count)))
    }

    func rank(_ text: String, semantic: Bool = false, frequency: [UUID: Double] = [:]) -> [UUID] {
        let query = Self.normalize(text.promptTrimmed)
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let terms = Set(Self.terms(query)).sorted()
        var scored: [(Int, Int, Double)] = []
        for (i, row) in rows.enumerated() {
            let f = row.fields
            let tier: Int
            if f[0] == query { tier = 5 }
            else if f[1].split(whereSeparator: \.isWhitespace).contains(Substring(query)) { tier = 4 }
            else if f[0].contains(query) { tier = 3 }
            else if words.allSatisfy({ term in f.contains { $0.contains(term) } }) { tier = 2 }
            else { tier = 1 }
            // Spaces in a manual query are an explicit intersection.
            if !semantic && words.count > 1 && tier == 1 { continue }
            var score = 0.0
            for term in terms {
                guard let tf = row.counts[term], let df = documentFrequency[term] else { continue }
                if tier == 1 && term.count == 1 && query.count > 1 { continue }
                let idf = log(1 + (Double(rows.count - df) + 0.5) / (Double(df) + 0.5))
                score += idf * Double(tf) * 2.2 / (Double(tf) + 1.2 * (0.25 + 0.75 * Double(row.length) / meanLength))
            }
            if tier > 1 || score > 0 { scored.append((i, tier, score)) }
        }
        scored.sort {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            if $0.2 != $1.2 { return $0.2 > $1.2 }
            let a = frequency[rows[$0.0].id, default: 0], b = frequency[rows[$1.0].id, default: 0]
            if a != b { return a > b }
            return $0.0 < $1.0
        }
        let ids = scored.map { rows[$0.0].id }
        guard semantic, !query.isEmpty, let embedding = NLEmbedding.sentenceEmbedding(for: .simplifiedChinese),
              let vector = embedding.vector(for: String(query.prefix(150))) else { return ids }
        // Never use a semantic neighbour as an automatic selection.
        var candidates: [(UUID, Double)] = []
        let exact = Set(ids.prefix(8))
        for row in rows where !exact.contains(row.id) {
            if Task.isCancelled { break }
            guard let v = embedding.vector(for: String(row.fields.joined(separator: " ").prefix(150))) else { continue }
            var dot = 0.0, norm = 0.0
            for (x, y) in zip(vector, v) { dot += x * y; norm += y * y }
            if norm > 0 { candidates.append((row.id, dot / sqrt(norm))) }
        }
        return Array(ids.prefix(8)) + candidates.sorted { $0.1 > $1.1 }.prefix(4).map(\.0)
    }
}
