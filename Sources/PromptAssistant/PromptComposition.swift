import Foundation

// Model offsets use UTF-16 in the expanded text. Labels only exist in the view.
struct PromptMark: Codable, Equatable {
    var range: NSRange
    var removed: String?
}

extension NSRange {
    func shifted(_ delta: Int) -> NSRange { NSRange(location: location + delta, length: length) }
    func clipped(to length: Int) -> NSRange {
        let start = min(max(0, location), length)
        return NSRange(location: start, length: min(self.length, length - start))
    }
}

extension PromptBlock {
    mutating func replace(_ range: NSRange, with string: String, ai: Bool) {
        let old = text as NSString
        if !ai, range.length == old.length {
            text = string
            marks = nil
            return
        }
        let removed = old.substring(with: range)
        guard !removed.utf8.elementsEqual(string.utf8) || (!ai && range.length > 0 && marks != nil) else { return }
        let count = string.utf16.count
        let delta = count - range.length
        var next: [PromptMark] = []
        let existing = marks ?? []
        for (index, mark) in existing.enumerated() {
            let r = mark.range
            if !ai, let deleted = mark.removed {
                // A deletion followed by an addition at the same anchor is one replacement.
                // Once the user edits that addition, don't keep its obsolete counterpart.
                if index + 1 < existing.count {
                    let added = existing[index + 1]
                    if added.removed == nil, added.range.location == r.location,
                       NSIntersectionRange(added.range, range).length > 0 ||
                        (range.location > r.location && range.location < NSMaxRange(added.range)) { continue }
                }
                if range.location < r.location && r.location < NSMaxRange(range) { continue }
                if range.location == r.location && range.length == 0 && string == deleted { continue }
            }
            if NSMaxRange(r) <= range.location {
                next.append(mark)
            } else if r.location >= NSMaxRange(range) {
                next.append(PromptMark(range: r.shifted(delta), removed: mark.removed))
            } else {
                if mark.removed != nil {
                    next.append(.init(range: .init(location: range.location, length: 0), removed: mark.removed))
                }
                if r.location < range.location {
                    next.append(.init(range: NSRange(location: r.location, length: range.location - r.location)))
                }
                if NSMaxRange(r) > NSMaxRange(range) {
                    next.append(.init(range: NSRange(location: range.location + count, length: NSMaxRange(r) - NSMaxRange(range))))
                }
            }
        }
        if ai {
            if !removed.isEmpty { next.append(.init(range: .init(location: range.location, length: 0), removed: removed)) }
            if count > 0 { next.append(.init(range: .init(location: range.location, length: count))) }
        }
        text = old.replacingCharacters(in: range, with: string)
        var compact: [PromptMark] = []
        for mark in next.sorted(by: { $0.range.location < $1.range.location }) {
            if let last = compact.last, last.removed == nil, mark.removed == nil,
               NSMaxRange(last.range) == mark.range.location {
                compact[compact.count-1].range.length += mark.range.length
            } else { compact.append(mark) }
        }
        marks = compact.isEmpty ? nil : compact
    }

    mutating func revise(_ range: NSRange, to string: String) {
        let old = (text as NSString).substring(with: range)
        guard !old.utf8.elementsEqual(string.utf8) else { return }
        let edits = PromptDifference.edits(from: old, to: string)
        // Install a fresh agent result in one pass, without copying the whole
        // draft and sorting all marks again for each changed word.
        if marks?.isEmpty != false {
            text = (text as NSString).replacingCharacters(in: range, with: string)
            var revision: [PromptMark] = []
            for (before, after) in edits {
                let offset = range.location + after.startIndex.utf16Offset(in: string)
                if !before.isEmpty {
                    revision.append(.init(range: .init(location: offset, length: 0), removed: String(before)))
                }
                if !after.isEmpty {
                    revision.append(.init(range: .init(location: offset, length: after.utf16.count)))
                }
            }
            marks = revision
            alignLineEdits(startingAt: range.location)
            return
        }
        for (before, after) in edits {
            // Earlier edits have already brought this offset into the new coordinate space.
            let offset = range.location + after.startIndex.utf16Offset(in: string)
            replace(.init(location: offset, length: before.utf16.count), with: String(after), ai: true)
        }
    }

    // When two lines share a prefix, a character diff can retain the first prefix
    // and delete the second. Rotate identical text only within the unchanged gap.
    mutating func alignLineEdits(startingAt lowerBound: Int = 0) {
        guard var edits = marks else { return }
        let raw = text as NSString
        for i in edits.indices {
            let edit = edits[i], r = edit.range
            guard r == r.clipped(to: raw.length), r.location > lowerBound,
                  (edit.removed != nil) == (r.length == 0),
                  Range(r, in: text) != nil else { continue }
            let changed = edit.removed ?? raw.substring(with: r)
            guard let newline = changed.lastIndex(where: { $0.isNewline }) else { continue }
            let tail = changed[changed.index(after: newline)...]
            let start = r.location - tail.utf16.count
            guard !tail.isEmpty, start >= lowerBound,
                  raw.lineRange(for: NSRange(location: r.location, length: 0)).location == start,
                  raw.substring(with: NSRange(location: start, length: tail.utf16.count)).utf8.elementsEqual(tail.utf8)
            else { continue }

            // An inline edit to the surviving line may share the same anchor.
            // Keep it with that line when moving a complete insertion before it.
            let paired = i > 0 && edit.removed == nil && edits[i-1].range == NSRange(location: r.location, length: 0)
            let previous = paired ? i - 2 : i - 1
            guard previous < 0 || NSMaxRange(edits[previous].range) < start else { continue }
            var aligned = edit
            aligned.range.location = start
            if edit.removed != nil { aligned.removed = String(tail) + changed[...newline] }
            if paired {
                let removed = edits[i-1].removed
                edits[i-1] = aligned
                edits[i] = .init(range: .init(location: NSMaxRange(r), length: 0), removed: removed)
            } else {
                edits[i] = aligned
            }
        }
        marks = edits
    }
}

private enum PromptDifference {
    typealias Edit = (Substring, Substring)

    // Match text lines before blank lines. Moving an empty line should never make
    // an unchanged paragraph look deleted and reinserted.
    static func edits(from old: String, to new: String) -> [Edit] {
        var budget = 4_000_000
        let gaps = changes(old[...], new[...], units: { linesOfText($0).filter { !$0.allSatisfy(\.isWhitespace) } },
                           budget: &budget)
        var edits: [Edit] = []
        for (before, after) in gaps {
            // An empty line between list items belongs to the preceding item.
            // Don't let matching blank lines pair up unrelated items first.
            if !before.isEmpty, !after.isEmpty,
               let numbered = numberedEdits(before, after, budget: &budget) {
                edits += numbered
                continue
            }
            let runs = changes(before, after, units: { linesOfText($0).filter { $0.allSatisfy(\.isWhitespace) } },
                               budget: &budget)
            for (lhs, rhs) in runs {
                if lhs.isEmpty || rhs.isEmpty {
                    edits.append((lhs, rhs))
                    continue
                }
                // Compare corresponding rewritten lines independently. Keep split
                // and joined paragraphs together so unchanged words remain visible.
                let a = linesOfText(lhs), b = linesOfText(rhs)
                if a.count == b.count && a.count > 1 {
                    for (x, y) in zip(a, b) {
                        edits += changes(x, y, units: characters, budget: &budget)
                    }
                } else {
                    edits += changes(lhs, rhs, units: characters, budget: &budget)
                }
            }
        }
        return edits
    }

    private static func linesOfText(_ text: Substring) -> [Substring] {
        var lines: [Substring] = []
        var start = text.startIndex
        for i in text.indices where text[i].isNewline {
            let end = text.index(after: i)
            lines.append(text[start..<end])
            start = end
        }
        if start < text.endIndex { lines.append(text[start...]) }
        return lines
    }

    private static let listPrefix = try! NSRegularExpression(
        pattern: #"^([ \t]*)([1-9][0-9]{0,8})([.)][ \t]+|[、．）][ \t]*)(?=\S)"#
    )

    // Match unchanged item bodies before comparing their numeric prefixes.
    private static func numberedEdits(_ lhs: Substring, _ rhs: Substring, budget: inout Int) -> [Edit]? {
        guard lhs.first(where: { !$0.isWhitespace })?.isNumber == true,
              rhs.first(where: { !$0.isWhitespace })?.isNumber == true else { return nil }
        let a = linesOfText(lhs).filter { !$0.allSatisfy(\.isWhitespace) }
        let b = linesOfText(rhs).filter { !$0.allSatisfy(\.isWhitespace) }
        guard a.count != b.count else { return nil }
        let deleting = a.count > b.count
        let (long, short) = deleting ? (lhs, rhs) : (rhs, lhs)
        let (more, fewer) = deleting ? (a, b) : (b, a)
        var first: Int?, indent: Substring?, delimiter: Substring?
        struct Item {
            let line, number, body: Substring
        }
        func parse(_ line: Substring, index: Int) -> Item? {
            guard let match = listPrefix.firstMatch(in: String(line), range: NSRange(location: 0, length: line.utf16.count)),
                  let digits = Range(match.range(at: 2), in: line),
                  let separator = Range(match.range(at: 3), in: line),
                  let value = Int(line[digits]) else { return nil }
            let prefix = line[..<digits.lowerBound], suffix = line[separator]
            if first == nil { first = value; indent = prefix; delimiter = suffix }
            guard first == value - index, indent == prefix, delimiter == suffix else { return nil }
            let body = line[separator.upperBound...]
            return .init(line: line, number: line[digits], body: body.last?.isNewline == true ? body.dropLast() : body)
        }
        var items: [Item] = [], positions: [Substring: Int] = [:]
        for (i, line) in more.enumerated() {
            guard let item = parse(line, index: i), positions.updateValue(i, forKey: item.body) == nil else { return nil }
            items.append(item)
        }
        var kept: [Item] = [], matches: [Int] = []
        for (i, line) in fewer.enumerated() {
            guard let item = parse(line, index: i) else { return nil }
            kept.append(item)
        }
        var next = 0
        for i in 0...kept.count {
            guard let index = i == kept.count ? items.count : positions[kept[i].body] else { continue }
            guard index >= next else { return nil }
            let rewritten = i - matches.count
            if rewritten == 1, index - next > 1 {
                // A deletion can sit immediately next to an expanded item.
                // Only pair it when exactly one complete body was extended.
                let body = kept[i-1].body
                let candidates = (next..<index).filter { j in
                    let other = items[j].body
                    return body.hasPrefix(other) || body.hasSuffix(other) ||
                        other.hasPrefix(body) || other.hasSuffix(body)
                }
                guard candidates.count == 1, let candidate = candidates.first else { return nil }
                matches.append(candidate)
            } else if rewritten > 0 {
                guard index - next == rewritten else { return nil }
                matches.append(contentsOf: next..<index)
            }
            if i < kept.count { matches.append(index) }
            next = index + 1
        }

        var result: [Edit] = []
        func emit(_ x: Substring, _ y: Substring) {
            if !x.utf8.elementsEqual(y.utf8) { result.append(deleting ? (x, y) : (y, x)) }
        }
        var x = long.startIndex, y = short.startIndex
        for (i, index) in matches.enumerated() {
            let match = items[index], item = kept[i]
            let start = items[i == 0 ? 0 : matches[i-1] + 1].line.startIndex
            guard long[x..<start].utf8.elementsEqual(short[y..<item.line.startIndex].utf8) else { return nil }
            emit(long[start..<match.line.startIndex], item.line.prefix(0))
            emit(match.number, item.number)
            if !match.body.utf8.elementsEqual(item.body.utf8) {
                let (before, after) = deleting ? (match.body, item.body) : (item.body, match.body)
                result += changes(before, after, units: characters, budget: &budget)
            }
            x = match.body.endIndex
            y = item.body.endIndex
        }
        emit(long[x...], short[y...])
        return result
    }

    // Treat pictures as the same indivisible units as the editor.
    private static func characters(_ text: Substring) -> [Substring] {
        var result: [Substring] = []
        var start = text.startIndex
        if text.contains("⟦图:") {
            for atom in PromptComposition([PromptBlock(text: String(text))]).atoms {
                guard let range = Range(atom.raw, in: text) else { continue }
                for i in text[start..<range.lowerBound].indices { result.append(text[i...i]) }
                result.append(text[range])
                start = range.upperBound
            }
        }
        for i in text[start...].indices { result.append(text[i...i]) }
        return result
    }

    private static func changes(_ old: Substring, _ new: Substring,
                                units: (Substring) -> [Substring], budget: inout Int) -> [Edit] {
        if old.isEmpty || new.isEmpty { return [(old, new)] }
        let a = units(old), b = units(new)
        func equal(_ x: Substring, _ y: Substring) -> Bool { x.utf8.elementsEqual(y.utf8) }
        var first = 0, endA = a.count, endB = b.count
        while first < min(endA, endB), equal(a[first], b[first]) { first += 1 }
        while first < min(endA, endB), equal(a[endA-1], b[endB-1]) {
            endA -= 1
            endB -= 1
        }
        let left = first..<endA, right = first..<endB
        var removed = IndexSet(), inserted = IndexSet()
        if !left.isEmpty, !right.isEmpty, left.count <= budget / right.count,
           max(left.count, right.count) <= 4_000 {
            budget -= left.count * right.count
            for change in b[right].difference(from: a[left], by: equal) {
                switch change {
                case .remove(let i, _, _): removed.insert(first + i)
                case .insert(let i, _, _): inserted.insert(first + i)
                }
            }
        } else {
            removed.insert(integersIn: left)
            inserted.insert(integersIn: right)
        }
        // Units can omit blank lines. Take gaps from the original strings to keep
        // every separator (including CRLF) and every UTF-16 offset intact.
        var result: [Edit] = []
        var x = old.startIndex, y = new.startIndex
        func appendGap(to i: String.Index, _ j: String.Index) {
            guard x < i || y < j else { return }
            let lhs = old[x..<i], rhs = new[y..<j]
            if !equal(lhs, rhs) { result.append((lhs, rhs)) }
        }
        let keptA = a.indices.lazy.filter { !removed.contains($0) }
        let keptB = b.indices.lazy.filter { !inserted.contains($0) }
        for (i, j) in zip(keptA, keptB) {
            appendGap(to: a[i].startIndex, b[j].startIndex)
            x = a[i].endIndex
            y = b[j].endIndex
        }
        appendGap(to: old.endIndex, new.endIndex)
        return result
    }
}

extension Array where Element == PromptBlock {
    mutating func materialize(_ source: UUID, text: String) {
        for i in indices where self[i].source == source {
            self[i].source = nil
            self[i].text = text
        }
    }
}

struct PromptOccurrence: Equatable, Identifiable {
    // A source can occur repeatedly, even under parents with the exact same range.
    let id: [UUID]
    let source: UUID
    let range: NSRange
    let path: [String]
    var depth: Int { path.count - 1 }
}

struct PromptComposition {
    struct Span {
        let index: Int
        let range: NSRange
    }
    struct Atom: Equatable {
        enum Kind: Equatable { case reference(PromptOccurrence), picture(String) }
        let kind: Kind
        let raw: NSRange
        let display: Int
    }
    static let picturePattern = try! NSRegularExpression(pattern: #"⟦图:[0-9A-Fa-f-]+⟧"#)
    static func images(in text: String) -> [String] {
        picturePattern.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)).map {
            (text as NSString).substring(with: $0.range)
        }
    }
    let blocks: [PromptBlock]
    let raw: String
    let spans: [Span]
    let atoms: [Atom]
    var length: Int { raw.utf16.count }
    var full: NSRange { NSRange(location: 0, length: length) }

    let library: PromptLibrary?
    let links: [Span]
    let references: [PromptOccurrence]

    init(_ blocks: [PromptBlock], library: PromptLibrary? = nil, previewLimit: Int? = nil) {
        self.blocks = blocks
        self.library = library
        var text = "", spans: [Span] = [], occurrences: [PromptOccurrence] = []
        var tokens: [(NSRange, Atom.Kind)] = []
        // Use the same separators as PromptLibrary. A parent and its only child
        // may occupy exactly the same range, so retain traversal order.
        func visit(_ parts: [PromptBlock], path: [String], ids: [UUID]) {
            let start = text.utf16.count
            for (index, part) in parts.enumerated() where part.enabled {
                if let previewLimit, text.utf16.count >= previewLimit || (path.isEmpty && Task.isCancelled) { break }
                var body = part.source.flatMap { library?.bodies[$0] } ?? part.text
                guard !body.isEmpty else {
                    if path.isEmpty, part.marks?.isEmpty == false {
                        spans.append(Span(index: index, range: NSRange(location: text.utf16.count, length: 0)))
                    }
                    continue
                }
                if text.utf16.count > start && part.inline != true { text += "\n" }
                // Do not walk or typeset the invisible tail of a long preview.
                // Clip each ancestor and its children at the same UTF-16 offset.
                if let previewLimit, body.utf16.count > previewLimit - text.utf16.count {
                    let left = previewLimit - text.utf16.count
                    guard left > 0 else { break }
                    body = (body as NSString).substring(to: left)
                }
                let range = NSRange(location: text.utf16.count, length: body.utf16.count)
                if path.isEmpty { spans.append(Span(index: index, range: range)) }
                if let id = part.source, let entry = library?.entries[id], library?.invalid == false {
                    let names = path + [entry.title]
                    let ref = PromptOccurrence(id: ids + [part.id], source: id, range: range, path: names)
                    occurrences.append(ref)
                    tokens.append((NSRange(location: range.location, length: 0), .reference(ref)))
                    visit(entry.blocks, path: names, ids: ref.id)
                } else {
                    if body.contains("⟦图:") {
                        for hit in Self.picturePattern.matches(in: body, range: NSRange(location: 0, length: range.length)) {
                            tokens.append((hit.range.shifted(range.location), .picture((body as NSString).substring(with: hit.range))))
                        }
                    }
                    text += body
                }
            }
        }
        visit(blocks, path: [], ids: [])
        raw = text
        self.spans = spans
        links = spans.filter { blocks[$0.index].source != nil }
        references = occurrences
        var offset = 0
        atoms = tokens.map { range, kind in
            defer { offset += range.length - 1 }
            return Atom(kind: kind, raw: range, display: range.location - offset)
        }
    }

    func normalized(_ selection: NSRange, towardLeft: Bool = false) -> NSRange {
        var r = selection.clipped(to: length)
        for link in links {
            if r.length == 0 {
                if r.location > link.range.location && r.location < NSMaxRange(link.range) {
                    return NSRange(location: towardLeft ? link.range.location : NSMaxRange(link.range), length: 0)
                }
            } else if NSIntersectionRange(r, link.range).length > 0 {
                r = NSUnionRange(r, link.range)
            }
        }
        return r
    }

    // Only the referenced bodies changed. Anchor both endpoints to the same
    // surrounding text, even when the same entry occurs several times.
    func remap(_ selection: NSRange, to next: PromptComposition) -> NSRange {
        let sizes = Dictionary(uniqueKeysWithValues: next.spans.map { (next.blocks[$0.index].id, $0.range.length) })
        func offset(_ p: Int) -> Int {
            links.reduce(p) { value, span in
                guard NSMaxRange(span.range) <= p, let size = sizes[blocks[span.index].id] else { return value }
                return value + size - span.range.length
            }
        }
        let r = normalized(selection)
        let start = offset(r.location)
        return next.normalized(NSRange(location: start, length: offset(NSMaxRange(r)) - start))
    }

    func displayRange(_ raw: NSRange) -> NSRange {
        func position(_ n: Int, end: Bool) -> Int {
            var offset = 0
            for atom in atoms {
                if n <= atom.raw.location { break }
                if n < NSMaxRange(atom.raw) { return atom.display + (end ? 1 : 0) }
                offset += atom.raw.length - 1
            }
            return n - offset
        }
        let start = position(raw.location, end: false)
        return .init(location: start, length: raw.length == 0 ? 0 : position(NSMaxRange(raw), end: true) - start)
    }

    func rawRange(_ displayed: NSRange) -> NSRange {
        func position(_ n: Int) -> Int {
            n + atoms.prefix { $0.display < n }.reduce(0) { $0 + $1.raw.length - 1 }
        }
        let r = displayed.clipped(to: displayRange(full).length)
        let start = position(r.location)
        return .init(location: start, length: position(NSMaxRange(r)) - start)
    }

    func splice(_ range: NSRange, with parts: [PromptBlock]) -> [PromptBlock] {
        replacing(normalized(range), with: PromptComposition(parts, library: library), ai: false)
    }

    func revising(_ range: NSRange, with text: String) -> [PromptBlock] {
        replacing(normalized(range), with: PromptComposition([.init(text: text)]), ai: true)
    }

    func extract(_ selection: NSRange) -> [PromptBlock] {
        let r = normalized(selection)
        let text = PromptBlock(text: (raw as NSString).substring(with: r))
        let included: [(NSRange, PromptBlock)] = links.compactMap { link in
            guard NSIntersectionRange(r, link.range) == link.range else { return nil }
            return (link.range.shifted(-r.location), .init(source: blocks[link.index].source))
        }
        return split(text, around: included)
    }

    private func replacing(_ range: NSRange, with inserted: PromptComposition, ai: Bool) -> [PromptBlock] {
        var flat = PromptBlock(text: raw)
        if ai {
            // A diff always compares the immediately preceding draft to the new one.
            flat.revise(range, to: inserted.raw)
        } else {
            if blocks.count == 1 && blocks[0].source == nil && blocks[0].enabled {
                flat = blocks[0]
            } else {
                let marks = spans.flatMap { span in
                    (blocks[span.index].marks ?? []).map {
                        PromptMark(range: $0.range.shifted(span.range.location), removed: $0.removed)
                    }
                }
                if !marks.isEmpty { flat.marks = marks }
            }
            flat.replace(range, with: inserted.raw, ai: false)
        }
        // Rebuild only the plain runs. Links outside the edit retain their
        // identities. Legacy paragraph separators become explicit newlines.
        let delta = inserted.length - range.length
        var retained: [(NSRange, PromptBlock)] = []
        for span in links {
            let r = span.range
            if NSMaxRange(r) <= range.location {
                retained.append((r, blocks[span.index]))
            } else if r.location >= NSMaxRange(range) {
                retained.append((r.shifted(delta), blocks[span.index]))
            }
        }
        for span in inserted.links {
            retained.append((span.range.shifted(range.location), inserted.blocks[span.index]))
        }
        return split(flat, around: retained.sorted { $0.0.location < $1.0.location }) + blocks.filter { !$0.enabled }
    }

    private func split(_ flat: PromptBlock, around retained: [(NSRange, PromptBlock)]) -> [PromptBlock] {
        if retained.isEmpty {
            return flat.text.isEmpty && flat.marks?.isEmpty != false ? [] : [flat]
        }
        var result: [PromptBlock] = []
        var pos = 0
        func appendText(to end: Int) {
            let r = NSRange(location: pos, length: end - pos)
            let marks: [PromptMark] = (flat.marks ?? []).compactMap { mark in
                if let removed = mark.removed {
                    guard (pos...end).contains(mark.range.location) else { return nil }
                    return .init(range: mark.range.shifted(-pos), removed: removed)
                }
                let local = NSIntersectionRange(mark.range, r)
                return local.length > 0 ? .init(range: local.shifted(-pos)) : nil
            }
            if r.length > 0 || !marks.isEmpty {
                result.append(.init(text: (flat.text as NSString).substring(with: r), inline: true,
                                    marks: marks.isEmpty ? nil : marks))
            }
        }
        for (r, var block) in retained {
            appendText(to: r.location)
            block.inline = true
            result.append(block)
            pos = NSMaxRange(r)
        }
        appendText(to: flat.text.utf16.count)
        return result
    }
}

struct PromptReferenceRun {
    let ref: PromptOccurrence
    var range: NSRange
}

// Deletion annotations and source labels are display-only.
struct PromptDisplay {
    struct Removal {
        let range: NSRange
        let text: String
    }
    let composition: PromptComposition
    let removals: [Removal]
    var atoms: [PromptComposition.Atom] {
        composition.atoms.map { .init(kind: $0.kind, raw: $0.raw, display: position($0.display, after: true)) }
    }

    init(_ composition: PromptComposition, show: Bool) {
        self.composition = composition
        var deletes: [Removal] = []
        var delta = 0
        if show {
            for span in composition.spans {
                for mark in composition.blocks[span.index].marks ?? [] {
                    guard let text = mark.removed, !text.isEmpty else { continue }
                    let anchor = span.range.location + min(span.range.length, max(0, mark.range.location))
                    let pos = composition.displayRange(.init(location: anchor, length: 0)).location + delta
                    deletes.append(.init(range: .init(location: pos, length: text.utf16.count), text: text))
                    delta += text.utf16.count
                }
            }
        }
        removals = deletes
    }
    // A nested label at its parent's start occupies its own display position.
    // Close children before consuming the next adjacent label or picture.
    var referenceRuns: [PromptReferenceRun] {
        guard !composition.references.isEmpty else { return [] }
        var runs = [PromptReferenceRun](), open = [Int]()
        var delta = 0
        func close(through offset: Int) {
            while let i = open.last {
                let end = NSMaxRange(runs[i].ref.range)
                guard end <= offset else { break }
                let stop = position(end + delta, after: false)
                runs[i].range.length = stop - runs[i].range.location
                open.removeLast()
            }
        }
        for atom in composition.atoms {
            close(through: atom.raw.location)
            if case .reference(let ref) = atom.kind {
                open.append(runs.count)
                let start = position(atom.display, after: true)
                runs.append(.init(ref: ref, range: NSRange(location: start, length: 0)))
            }
            delta += 1 - atom.raw.length
        }
        close(through: composition.length)
        return runs
    }

    private func position(_ n: Int, after: Bool) -> Int {
        var offset = n
        for deletion in removals {
            if offset < deletion.range.location || (!after && offset == deletion.range.location) { break }
            offset += deletion.range.length
        }
        return offset
    }
    func displayRange(_ raw: NSRange) -> NSRange {
        let range = composition.displayRange(raw)
        let start = position(range.location, after: true)
        return .init(location: start, length: max(0, position(NSMaxRange(range), after: false) - start))
    }
    func rawRange(_ visible: NSRange) -> NSRange {
        func index(_ p: Int) -> Int {
            var result = p
            for deletion in removals where p > deletion.range.location {
                result -= min(p - deletion.range.location, deletion.range.length)
            }
            return result
        }
        let start = index(visible.location)
        return composition.rawRange(.init(location: start, length: index(NSMaxRange(visible)) - start))
    }
}

extension PromptDocument {
    var composition: PromptComposition {
        PromptComposition(draft, library: draft.contains { $0.source != nil } ? PromptLibrary(entries) : nil)
    }

    func plainText(_ text: String) -> String {
        var output = text
        for token in PromptComposition.images(in: text) {
            if let path = pictures?[token] { output = output.replacingOccurrences(of: token, with: path) }
        }
        return output
    }

    mutating func type(_ text: String, in selection: NSRange) {
        let layout = composition
        draft = layout.splice(selection.clipped(to: layout.length), with: [.init(text: text)])
    }
}
