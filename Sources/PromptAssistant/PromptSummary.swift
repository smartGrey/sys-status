import SwiftUI
import CoreText

struct PromptRowDivider: View {
    var body: some View {
        Divider().opacity(0.55).padding(.horizontal, 9).allowsHitTesting(false)
    }
}

struct PromptSummaryText: View, Equatable {
    let text: String
    let width: CGFloat
    private static let size: CGFloat = 12

    var body: some View {
        Text(verbatim: Self.wrapped(text, width: width))
            .font(.system(size: Self.size)).foregroundStyle(.secondary)
            .lineLimit(3).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(text)
    }

    // Only offer extra break points inside long Latin runs. Leave punctuation,
    // graphemes and truncation to the system, and never modify the stored text.
    static func wrapped(_ text: String, width: CGFloat) -> String {
        guard width > 0 else { return text }
        let sample = String(text.prefix(512))
        guard sample.utf8.contains(where: { $0 < 128 && $0 > 32 }) else { return text }
        let source = sample as NSString
        let typesetter = CTTypesetterCreateWithAttributedString(
            NSAttributedString(string: sample, attributes: [.font: NSFont.systemFont(ofSize: size)]))
        var start = 0
        var breaks: [Int] = []
        for _ in 0..<2 {
            let count = CTTypesetterSuggestLineBreak(typesetter, start, width)
            let next = start + count
            guard count > 0, next < source.length else { break }
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            let used = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
            let lineStart = start
            start = next
            guard width - used >= size * 3 else { continue }
            let end = lineStart + CTTypesetterSuggestClusterBreak(typesetter, lineStart, width - 1)
            guard end > next, end < source.length else { continue }
            let token = source.substring(with: NSRange(location: next, length: end - next + 1))
            guard token.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { continue }
            let segment = source.substring(with: NSRange(location: next, length: end - next)) as NSString
            let separator = segment.rangeOfCharacter(from: CharacterSet(charactersIn: "/-_."), options: .backwards)
            var cut = end
            if separator.location != NSNotFound {
                let boundary = next + NSMaxRange(separator)
                let prefix = CTTypesetterCreateLine(typesetter, CFRange(location: lineStart, length: boundary - lineStart))
                if width - CTLineGetTypographicBounds(prefix, nil, nil, nil) < size * 3 { cut = boundary }
            }
            // A one- or two-letter tail is harder to scan than moving a few letters.
            if cut == end {
                var tail = 0
                while tail < 3, end + tail < source.length {
                    let unit = source.character(at: end + tail)
                    guard (65...90).contains(unit) || (97...122).contains(unit) else { break }
                    tail += 1
                }
                if (1...2).contains(tail), cut - next > 4 { cut -= 3 - tail }
            }
            breaks.append(cut)
            start = cut
        }
        guard !breaks.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for position in breaks.reversed() { result.insert("\u{200B}", at: position) }
        return result as String
    }
}
