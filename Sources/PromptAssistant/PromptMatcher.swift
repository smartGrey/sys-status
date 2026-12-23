import Foundation

struct PromptMatch: Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    var ranges: [NSRange]
    var partial: Bool
}

// Matching is advisory. It never creates links or edits a draft.
struct PromptMatcher: Sendable {
    private struct Sample: Sendable {
        private static let paths = try! NSRegularExpression(pattern: #"(?:https?://|/Users/|/var/|/tmp/)[^\s，。；]+"#)
        var chars: [Character] = []
        var positions: [NSRange] = []
        init(_ text: String) {
            let source = text as NSString
            var skips = PromptComposition.picturePattern.matches(in: text, range: .init(location: 0, length: source.length)).map(\.range)
            skips += Self.paths.matches(in: text, range: .init(location: 0, length: source.length)).map(\.range)
            let excluded = skips.sorted { $0.location < $1.location }
            var cursor = 0, skip = 0
            for c in text {
                if cursor % 512 == 0 && Task.isCancelled { return }
                let count = c.utf16.count
                defer { cursor += count }
                while skip < excluded.count && NSMaxRange(excluded[skip]) <= cursor { skip += 1 }
                if skip < excluded.count && excluded[skip].location <= cursor { continue }
                if c.isLetter || c.isNumber {
                    chars.append(String(c).lowercased().first ?? c)
                    positions.append(.init(location: cursor, length: count))
                }
            }
        }
    }
    private struct Row: Sendable {
        let id: UUID
        let name: String
        let text: [Character]
        let combined: Bool
    }
    private let rows: [Row]
    init(_ graph: PromptLibrary) {
        rows = graph.entries.values.compactMap { item in
            guard !Task.isCancelled, let body = graph.bodies[item.id] else { return nil }
            let text = Sample(body).chars
            guard text.count >= 6, !["帮我分析一下", "你帮我看一下", "我们再来讨论一下"].contains(String(text)) else { return nil }
            return Row(id: item.id, name: item.title, text: text, combined: !item.sources.isEmpty)
        }.sorted {
            if $0.text.count != $1.text.count { return $0.text.count > $1.text.count }
            if $0.combined != $1.combined { return $0.combined }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    // Split before ranking hits so a longer library entry spanning a link
    // cannot hide a shorter valid match in the surrounding ordinary text.
    func matches(_ raw: String, excluding links: [NSRange]) -> [PromptMatch] {
        guard !links.isEmpty else { return matches(raw) }
        let text = raw as NSString
        var start = 0, items = [PromptMatch](), positions = [UUID: Int]()
        for gap in links + [NSRange(location: text.length, length: 0)] {
            if Task.isCancelled { return [] }
            if gap.location - start >= 6 {
                let part = text.substring(with: NSRange(location: start, length: gap.location - start))
                for var hit in matches(part) {
                    hit.ranges = hit.ranges.map { $0.shifted(start) }
                    if let i = positions[hit.id] {
                        items[i].ranges += hit.ranges
                        items[i].partial = items[i].partial || hit.partial
                    } else {
                        positions[hit.id] = items.count
                        items.append(hit)
                    }
                }
            }
            start = NSMaxRange(gap)
        }
        return items
    }

    func matches(_ raw: String) -> [PromptMatch] {
        let sample = Sample(raw)
        let chars = sample.chars
        guard chars.count >= 6 else { return [] }
        var seeds: [String: [Int]] = [:]
        for p in 0...(chars.count-4) {
            let key = String(chars[p..<(p+4)])
            if seeds[key, default: []].count < 256 { seeds[key, default: []].append(p) }
        }
        struct Hit {
            let row: Row
            let start: Int
            let length: Int
            let exact: Bool
        }
        var candidates: [Hit] = []
        for row in rows {
            if Task.isCancelled { return [] }
            let text = row.text
            // Repetitive text can contain quadratically many overlapping runs.
            // Limit extension work per entry without limiting the draft length.
            var remaining = max(65_536, 12 * (chars.count + text.count))
            var approximate = Set<Int>()
            scan: for j in 0...(text.count-4) {
                if j % 256 == 0 && Task.isCancelled { return [] }
                guard let list = seeds[String(text[j..<(j+4)])] else { continue }
                for p in list {
                    let offset = p - j
                    if p > 0 && j > 0 && chars[p-1] == text[j-1] { continue }
                    var length = 4
                    while j+length < text.count && p+length < chars.count && text[j+length] == chars[p+length] {
                        if length % 1024 == 0 && Task.isCancelled { return [] }
                        length += 1
                    }
                    remaining -= length
                    if remaining < 0 { break scan }
                    if length == text.count || length >= 20 {
                        candidates.append(.init(row: row, start: p, length: length, exact: length == text.count))
                    }
                    if length >= 8 && length < text.count && text.count <= 1024 && approximate.count < 64 {
                        approximate.insert(offset)
                    }
                }
            }
            for offset in approximate {
                let lower = max(0, offset)
                let upper = min(chars.count, offset+text.count)
                guard upper-lower >= 12 else { continue }
                let equal = (lower..<upper).filter { chars[$0] == text[$0-offset] }
                if equal.count*100 >= 78*text.count, let a = equal.first, let b = equal.last {
                    candidates.append(.init(row: row, start: a, length: b-a+1, exact: false))
                }
            }
        }
        candidates.sort {
            if $0.exact != $1.exact { return $0.exact }
            if $0.length != $1.length { return $0.length > $1.length }
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.row.combined != $1.row.combined { return $0.row.combined }
            return $0.row.id.uuidString < $1.row.id.uuidString
        }
        var taken = IndexSet()
        var groups: [UUID: PromptMatch] = [:]
        for candidate in candidates {
            let end = candidate.start + candidate.length
            let span = candidate.start..<end
            guard !taken.intersects(integersIn: span) else { continue }
            taken.insert(integersIn: span)
            let range = NSUnionRange(sample.positions[candidate.start], sample.positions[end-1])
            let id = candidate.row.id
            var match = groups[id] ?? PromptMatch(id: id, name: candidate.row.name, ranges: [], partial: false)
            match.ranges.append(range)
            match.partial = match.partial || !candidate.exact
            groups[id] = match
        }
        return groups.values.map { group in
            var copy = group
            copy.ranges.sort { $0.location < $1.location }
            return copy
        }.sorted { $0.ranges[0].location < $1.ranges[0].location }
    }
}
