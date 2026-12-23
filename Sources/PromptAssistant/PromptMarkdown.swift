import AppKit

// Never put the parser's rendered string in a text view. Its soft breaks, escapes,
// tables and attachments do not have the same offsets as the user's source.
struct PromptMarkdown: Sendable {
    enum Style: Equatable {
        case heading(Int), item(Int), quote, table, strong, emphasis, strike
        case code, link, marker
    }
    struct Span: Equatable {
        var range: NSRange
        let style: Style
    }
    var spans: [Span] = []

    private static let prefix = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:>[ \t]*)*(?:[-+*]|[0-9]{1,9}[.)])[ \t]+(?:\[[ xX]\][ \t]+)?"#)
    private static let divider = try! NSRegularExpression(
        pattern: #"^[ \t]*\|?[ \t]*:?-+:?[ \t]*(?:\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*$"#)
    private static let rule = try! NSRegularExpression(pattern: #"^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$"#)
    private static let pipe = try! NSRegularExpression(pattern: #"(?<!\\)\|"#)
    private static let task = CharacterSet(charactersIn: "#*-+~>`[|_.):=\n")
    private static let delimiters = CharacterSet(charactersIn: "*_~`")

    static func parse(_ source: String, protected: [NSRange] = []) -> Self {
        guard !source.isEmpty, source.rangeOfCharacter(from: task) != nil else { return Self() }
        let offset = source.hasPrefix("/goal ") ? 6 : 0
        var input = source
        if !protected.isEmpty || offset != 0 {
            let mask = NSMutableString(string: source)
            for range in protected where range.length > 0 && range == range.clipped(to: mask.length) {
                mask.replaceCharacters(in: range, with: String(repeating: "占", count: range.length))
            }
            input = mask.substring(from: offset)
        }
        // MarkdownSourcePosition maps UTF-8 positions back into our UTF-16
        // ranges. Bridged NSMutableString storage otherwise transcodes per run.
        input.makeContiguousUTF8()
        let raw = input as NSString
        let options = AttributedString.MarkdownParsingOptions(appliesSourcePositionAttributes: true)
        guard let parsed = try? AttributedString(markdown: input, options: options) else { return Self() }
        let all = NSRange(location: 0, length: raw.length)
        var blocks: [Span] = [], inline: [Span] = [], markers: [Span] = []
        var lines = Set<Int>(), tables = Set<Int>(), codeLines = Set<Int>()
        func mark(_ r: NSRange) {
            if r.length > 0 { markers.append(.init(range: r, style: .marker)) }
        }
        func symbol(_ i: Int, _ chars: CharacterSet) -> Bool {
            guard i >= 0, i < raw.length, let s = UnicodeScalar(raw.character(at: i)) else { return false }
            return chars.contains(s)
        }
        func surround(_ r: NSRange) {
            var start = r.location, end = NSMaxRange(r)
            while start > 0 && symbol(start-1, delimiters) { start -= 1 }
            while end < raw.length && symbol(end, delimiters) { end += 1 }
            mark(.init(location: start, length: r.location - start))
            mark(.init(location: NSMaxRange(r), length: end - NSMaxRange(r)))
        }
        func content(_ pos: Int) -> NSRange {
            var start = 0, end = 0
            raw.getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: pos, length: 0))
            return NSRange(location: start, length: end-start)
        }
        for run in parsed.runs {
            if Task.isCancelled { return Self() }
            guard let pos = run.markdownSourcePosition, let range = Range(pos, in: input) else { continue }
            let r = NSRange(range, in: input)
            guard r.length > 0, r == r.clipped(to: all.length) else { continue }
            var header: Int?, list = false, quote = false, table = false, head = false, code = false
            for component in run.presentationIntent?.components ?? [] {
                switch component.kind {
                case .header(let level): header = level
                case .codeBlock: code = true
                case .listItem: list = true
                case .blockQuote: quote = true
                case .table: table = true
                case .tableHeaderRow: head = true
                default: break
                }
            }
            if code {
                blocks.append(.init(range: r, style: .code))
                raw.enumerateSubstrings(in: r, options: [.byLines, .substringNotRequired]) { _, line, _, _ in
                    codeLines.insert(line.location)
                    let s = raw.substring(with: line).promptTrimmed
                    if s.hasPrefix("```") || s.hasPrefix("~~~") { mark(line) }
                }
                continue
            }
            if header != nil || list || table || quote {
                let line = content(r.location)
                if lines.insert(line.location).inserted {
                    if quote { blocks.append(.init(range: line, style: .quote)) }
                    if list, let m = prefix.firstMatch(in: input, range: line) {
                        blocks.append(.init(range: line, style: .item(m.range.length)))
                    }
                    if let header { blocks.append(.init(range: line, style: .heading(header))) }
                    if table {
                        tables.insert(line.location)
                        if head {
                            blocks.append(.init(range: line, style: .table))
                            let next = NSMaxRange(raw.lineRange(for: line))
                            if next < raw.length {
                                let separator = content(next)
                                if divider.firstMatch(in: input, range: separator) != nil {
                                    mark(separator)
                                    tables.insert(next)
                                }
                            }
                        }
                        for match in pipe.matches(in: input, range: line) { mark(match.range) }
                    }
                }
            }
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                inline.append(.init(range: r, style: .code))
                surround(r)
                continue
            }
            if intent.contains(.stronglyEmphasized) { inline.append(.init(range: r, style: .strong)) }
            if intent.contains(.emphasized) { inline.append(.init(range: r, style: .emphasis)) }
            if intent.contains(.strikethrough) { inline.append(.init(range: r, style: .strike)) }
            if !intent.intersection([.stronglyEmphasized, .emphasized, .strikethrough]).isEmpty { surround(r) }
            if run.link != nil {
                inline.append(.init(range: r, style: .link))
                if r.location > 0 && raw.character(at: r.location-1) == 91 {
                    mark(.init(location: r.location-1, length: 1))
                }
                let end = NSMaxRange(r)
                if end+1 < raw.length && raw.character(at: end) == 93 && raw.character(at: end+1) == 40 {
                    let limit = NSMaxRange(content(end))
                    var depth = 0
                    for i in (end+1)..<limit {
                        if raw.character(at: i) == 40 { depth += 1 }
                        if raw.character(at: i) == 41 { depth -= 1 }
                        if depth == 0 { mark(.init(location: end, length: i-end+1)); break }
                    }
                }
            }
        }
        // Thematic breaks have no source run. Do not treat a table rule or
        // literal lines inside a fenced block as an independent break.
        raw.enumerateSubstrings(in: all, options: [.byLines, .substringNotRequired]) { _, line, _, _ in
            if line.length >= 3 && !tables.contains(line.location) && !codeLines.contains(line.location),
               Self.rule.firstMatch(in: input, range: line) != nil { mark(line) }
        }
        return Self(spans: (blocks + inline + markers).map { Span(range: $0.range.shifted(offset), style: $0.style) })
    }
}

@MainActor
final class PromptHighlight {
    private static let gold = PromptInk.adaptive(light: 0x89571C, dark: 0xF3C680)
    private static let sea = PromptInk.adaptive(light: 0x286A77, dark: 0x90C9D4)
    private static let blue = PromptInk.adaptive(light: 0x2E65B0, dark: 0x8BBAFF)
    private static let violet = PromptInk.adaptive(light: 0x6952A1, dark: 0xC6B3EC)

    private var text = ""
    private var protected: [NSRange] = []
    private var work: Task<Void, Never>?
    private(set) var syntax = PromptMarkdown()

    func update(_ source: String, protected ranges: [NSRange], refresh: @escaping () -> Void) {
        guard !source.utf8.elementsEqual(text.utf8) || ranges != protected else { return }
        work?.cancel()
        defer { text = source; protected = ranges }
        if source.utf16.count < 2400 {
            syntax = PromptMarkdown.parse(source, protected: ranges)
            return
        }
        // Keep unchanged paragraphs styled while the background pass catches up.
        let old = text as NSString, new = source as NSString
        var start = 0, tail = 0
        let common = min(old.length, new.length)
        while start < common, old.character(at: start) == new.character(at: start) { start += 1 }
        while tail < common - start, old.character(at: old.length-tail-1) == new.character(at: new.length-tail-1) { tail += 1 }
        syntax.spans = syntax.spans.compactMap { span in
            if NSMaxRange(span.range) <= start { return span }
            if span.range.location >= old.length-tail {
                return .init(range: span.range.shifted(new.length-old.length), style: span.style)
            }
            return nil
        }
        work = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let parse = Task.detached(priority: .userInitiated) { PromptMarkdown.parse(source, protected: ranges) }
            let result = await withTaskCancellationHandler(operation: { await parse.value }, onCancel: { parse.cancel() })
            guard let self, !Task.isCancelled else { return }
            syntax = result
            refresh()
        }
    }

    func paint(_ output: NSMutableAttributedString, size: CGFloat, compact: Bool = false) {
        Self.paint(syntax, on: output, size: size, compact: compact)
    }

    static func paint(_ syntax: PromptMarkdown, on output: NSMutableAttributedString, size: CGFloat, compact: Bool = false) {
        for span in syntax.spans {
            let r = span.range
            guard r.length > 0 && r == r.clipped(to: output.length) else { continue }
            func color(_ c: NSColor) { output.addAttribute(.foregroundColor, value: c, range: r) }
            func font(_ f: NSFont) { output.addAttribute(.font, value: f, range: r) }
            switch span.style {
            case .heading(let level):
                let scale: CGFloat = compact ? 1 : [1: 1.28, 2: 1.15, 3: 1.06][level] ?? 1
                font(.systemFont(ofSize: (size * scale).rounded(), weight: level <= 3 ? .semibold : .medium))
                color(Self.gold)
            case .item(let length):
                color(Self.sea)
                let prefix = NSRange(location: r.location, length: min(length, r.length))
                output.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .semibold), range: prefix)
                guard !compact else { continue }
                let p = (output.attribute(.paragraphStyle, at: r.location, effectiveRange: nil)
                         as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                p.headIndent = min(110, output.attributedSubstring(from: prefix).size().width)
                output.addAttribute(.paragraphStyle, value: p, range: r)
            case .quote:
                color(.secondaryLabelColor)
                let sign = (output.string as NSString).range(of: ">", range: r)
                if sign.location != NSNotFound {
                    output.addAttribute(.foregroundColor, value: Self.sea, range: sign)
                }
            case .table, .strong:
                let current = output.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont
                font(.systemFont(ofSize: current?.pointSize ?? size, weight: .semibold))
                color(Self.blue)
            case .emphasis:
                output.addAttribute(.obliqueness, value: 0.12, range: r)
            case .code:
                font(.monospacedSystemFont(ofSize: compact ? size : size * 0.94, weight: .regular))
                color(Self.violet)
            case .link: color(.linkColor)
            case .marker: color(.secondaryLabelColor)
            case .strike:
                color(.secondaryLabelColor)
                output.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: r)
                output.addAttribute(.strikethroughColor, value: NSColor.secondaryLabelColor, range: r)
            }
        }
    }
}
