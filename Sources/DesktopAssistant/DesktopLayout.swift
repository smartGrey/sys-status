import AppKit

struct DesktopColumn {
    let source: Int
    let ids: [String]
    let frame: CGRect
    let heights: [CGFloat]
    var top: CGFloat
    var bottomStart: Int?
    var extraGap: CGFloat = 0
}

enum DesktopLayout {
    static let header: CGFloat = 44, row: CGFloat = 54, divider: CGFloat = 28, minimum: CGFloat = 228
    static func fit(_ heights: [CGFloat], available: CGFloat) -> [CGFloat] {
        var result = heights
        var remaining = max(0, available)
        for (i, index) in heights.indices.sorted(by: { heights[$0] < heights[$1] }).enumerated() {
            result[index] = min(heights[index], remaining / CGFloat(heights.count - i))
            remaining -= result[index]
        }
        return result
    }

    static func arrange(
        _ state: DesktopOrganization, heights: [String: CGFloat], box: CGRect, gap: CGFloat
    ) -> (columns: [DesktopColumn], width: CGFloat) {
        guard box.width > 0, box.height > 0 else { return ([], 0) }
        let capacity = max(1, Int((box.width + gap) / (minimum + gap)))
        var slots = state.columns.enumerated().map {
            (key: $0.offset, ids: $0.element.filter { heights[$0] != nil }, weight: state.weights[$0.offset])
        }
        while slots.count > capacity, let empty = slots.lastIndex(where: { $0.ids.isEmpty }) { slots.remove(at: empty) }
        while slots.count > capacity {
            let i = (1..<slots.count).min {
                slots[$0].ids.count + slots[$0 - 1].ids.count < slots[$1].ids.count + slots[$1 - 1].ids.count
            }!
            let removed = slots.remove(at: i)
            slots[i - 1].ids += removed.ids
            slots[i - 1].weight += removed.weight
        }
        let minimumWidth = min(box.width, minimum)
        var remaining = box.width - CGFloat(slots.count - 1) * gap
        var sum = slots.map(\.weight).reduce(0, +)
        var widths = slots.map(\.weight)
        for i in slots.indices.sorted(by: { slots[$0].weight < slots[$1].weight }) {
            widths[i] = max(minimumWidth, remaining * slots[i].weight / max(0.000001, sum))
            remaining -= widths[i]
            sum -= slots[i].weight
        }
        var result: [DesktopColumn] = []
        var x = box.minX
        // The original slots fit exactly. Only extra stacks extend the scrollable width.
        var contentWidth = box.width
        for (index, slot) in slots.enumerated() {
            var stacks: [[String]] = [[]]
            var minimumHeight: CGFloat = 0
            for id in slot.ids.filter({ !state.bottom.contains($0) }) + slot.ids.filter(state.bottom.contains) {
                let h = min(heights[id]!, header + row + 9)
                if minimumHeight > 0 && minimumHeight + h > box.height {
                    stacks.append([])
                    minimumHeight = 0
                }
                stacks[stacks.count - 1].append(id)
                minimumHeight += h + gap
            }
            contentWidth += CGFloat(stacks.count - 1) * (widths[index] + gap)
            for ids in stacks {
                let spacing = CGFloat(max(0, ids.count - 1)) * gap
                let sizes = fit(ids.compactMap { heights[$0] }, available: box.height - spacing)
                let firstBottom = ids.firstIndex(where: state.bottom.contains)
                let space = max(0, box.height - sizes.reduce(0, +) - spacing)
                let top = box.minY + (firstBottom == 0 ? space : 0)
                result.append(
                    .init(
                        source: slot.key, ids: ids,
                        frame: CGRect(x: x, y: box.minY, width: widths[index], height: box.height),
                        heights: sizes, top: top, bottomStart: firstBottom, extraGap: firstBottom == 0 ? 0 : space))
                x += widths[index] + gap
            }
        }
        return (result, contentWidth)
    }
}

struct DesktopRows {
    var entries: [DesktopItem] = []
    var partIDs: [String] = []
    var tops: [CGFloat] = []
    var dividers: [(top: CGFloat, part: DesktopPart, count: Int)] = []
    var height: CGFloat = 0
    mutating func append(_ items: [DesktopItem], part: DesktopPart? = nil, line: Bool = false, folded: Bool = false) {
        if line, let part {
            dividers.append((height, part, items.count))
            height += DesktopLayout.divider
            if folded { return }
        }
        for item in items {
            tops.append(height)
            entries.append(item)
            partIDs.append(part?.id ?? "")
            height += DesktopLayout.row
        }
    }
    func firstEnding(after y: CGFloat) -> Int {
        var l = 0
        var h = tops.count
        while l < h {
            let m = (l + h) / 2
            if tops[m] + DesktopLayout.row <= y { l = m + 1 } else { h = m }
        }
        return l
    }
}

struct DesktopSection {
    var group: DesktopGroup
    var frame: NSRect
    var rows: DesktopRows
    var offset: CGFloat
    var entries: [DesktopItem] { rows.entries }
    var title: NSRect { NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: DesktopLayout.header) }
    var body: NSRect {
        NSRect(x: frame.minX + 8, y: title.maxY, width: frame.width - 16, height: max(0, frame.height - title.height - 9))
    }
    var maxOffset: CGFloat { max(0, rows.height - body.height) }
    var atBottom: Bool { offset >= maxOffset - 2 }
    func scrollThumb(cornerRadius: CGFloat) -> CGRect? {
        // Center the thumb in the existing gutter and stop before the card curves inward.
        let width: CGFloat = 3
        let x = (body.maxX + frame.maxX - width) / 2
        let track = min(body.maxY, frame.maxY - cornerRadius) - body.minY
        guard maxOffset > 0, track > 0 else { return nil }
        let height = min(track, max(14, track * body.height / rows.height))
        let y = body.minY + offset / maxOffset * (track - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
    func rect(_ i: Int) -> NSRect {
        NSRect(
            x: body.minX, y: body.minY + (rows.tops.indices.contains(i) ? rows.tops[i] : rows.height) - offset,
            width: body.width, height: DesktopLayout.row)
    }
    func index(at point: NSPoint) -> Int? {
        guard body.contains(point) else { return nil }
        let i = rows.firstEnding(after: point.y - body.minY + offset)
        return entries.indices.contains(i) && rect(i).contains(point) ? i : nil
    }
    func icon(_ i: Int) -> NSRect {
        let row = rect(i)
        return NSRect(x: row.minX + 6, y: row.minY + 7, width: 40, height: 40)
    }
    func trashButton(_ i: Int, in viewport: CGRect) -> CGRect? {
        guard !group.collapsed, !entries[i].volume else { return nil }
        let row = rect(i)
        let button = CGRect(x: row.maxX - 31, y: row.midY - 13, width: 26, height: 26)
        return body.contains(button) && viewport.contains(button) ? button : nil
    }
    func visible(in viewport: NSRect) -> Range<Int> {
        let region = body.intersection(viewport)
        guard !region.isEmpty else { return 0..<0 }
        let lo = rows.firstEnding(after: region.minY - body.minY + offset)
        var hi = lo
        while hi < entries.count && rect(hi).minY < region.maxY { hi += 1 }
        return lo..<hi
    }
    func line(_ y: CGFloat) -> CGRect {
        CGRect(x: body.minX, y: body.minY + y - offset, width: body.width, height: DesktopLayout.divider)
    }
    var arrow: CGRect { CGRect(x: title.maxX - 37, y: title.minY + 6, width: 31, height: 32) }
    var more: CGRect { arrow.offsetBy(dx: -31, dy: 0) }
    var controlsX: CGFloat { group.ordinary ? more.minX : arrow.minX }
    // Drawing and hit testing must agree when the badge or a narrow column clips the name.
    func headingName(unread: Int, quick: Bool) -> (frame: CGRect, text: CGRect) {
        let limit = unread > 0 ? badge(unread, quick: quick).minX - 4 : (quick ? title.maxX - 36 : controlsX)
        let left = title.minX + 15
        let frame = CGRect(x: left, y: title.midY - 10, width: max(20, limit - left - (unread > 0 ? 0 : 34)), height: 22)
        let width = (group.name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold)]).width
        return (frame, frame.divided(atDistance: min(frame.width, ceil(width)), from: .minXEdge).slice)
    }
    func badge(_ count: Int, quick: Bool = false) -> CGRect {
        let w: CGFloat = 55 + CGFloat(String(count).count) * 8
        return CGRect(x: (quick ? arrow.minX : controlsX) - w - 4, y: title.midY - 12, width: w, height: 24)
    }
    func partArrow(_ y: CGFloat) -> CGRect {
        let l = line(y)
        return CGRect(x: l.minX, y: l.midY - 12, width: 24, height: 24)
    }
    func minus(_ y: CGFloat) -> CGRect {
        let l = line(y)
        return CGRect(x: l.maxX - 28, y: l.midY - 11, width: 22, height: 22)
    }
    func partTitle(_ y: CGFloat) -> CGRect { line(y).insetBy(dx: 26, dy: 0) }
    func plus(_ i: Int) -> CGRect? {
        guard i > 0, i < entries.count, rows.partIDs[i] == rows.partIDs[i - 1] else { return nil }
        return CGRect(x: body.maxX - 28, y: rect(i).minY - 11, width: 22, height: 22)
    }
}

struct DesktopScrollState {
    var offset: CGFloat = 0
    var follows = true
    var anchor: String?
    var delta: CGFloat = 0
    mutating func remember(_ section: DesktopSection, at value: CGFloat) {
        offset = min(section.maxOffset, max(0, value))
        follows = section.group.ordinary && offset >= section.maxOffset - 2
        let i = section.rows.firstEnding(after: offset)
        anchor = nil
        if section.entries.indices.contains(i) {
            anchor = section.entries[i].id
            delta = offset - section.rows.tops[i]
        }
    }
    func resolve(_ section: DesktopSection) -> CGFloat {
        if follows && section.group.ordinary { return section.maxOffset }
        let y = anchor.flatMap { id in section.entries.firstIndex { $0.id == id }.map { section.rows.tops[$0] + delta } }
        return max(0, min(y ?? offset, section.maxOffset))
    }
}

extension DesktopAssistantController {
    func rows(_ group: DesktopGroup, query: String, filterTags: Bool, now: Date = Date()) -> DesktopRows {
        var out = DesktopRows()
        let tag = filterTags ? filtering : nil
        func matches(_ item: DesktopItem, inMatchingPart: Bool = false) -> Bool {
            guard settings.showHidden || !item.hidden else { return false }
            let tags = organization.labels[item.id] ?? []
            if let tag, !tags.contains(tag) { return false }
            return query.isEmpty || inMatchingPart || item.name.localizedCaseInsensitiveContains(query)
                || organization.tags.contains(where: { tags.contains($0.id) && $0.name.localizedCaseInsensitiveContains(query) }
                )
        }
        if group.id == DesktopGroup.disks {
            out.append(volumes.compactMap { items[$0] }.filter { matches($0) })
        } else if group.id == DesktopGroup.recent {
            let times = settings.arrivals
            let ids = times.keys.filter { id in
                let age = now.timeIntervalSince(times[id]!)
                return age >= 0 && age < Double(settings.recentHours) * 3600
            }.sorted { times[$0] == times[$1] ? $0 < $1 : times[$0]! > times[$1]! }
            out.append(ids.compactMap { items[$0] }.filter { matches($0) })
        } else if group.ordinary {
            for (idx, part) in group.parts.enumerated() {
                let titleHit = idx > 0 && !query.isEmpty && part.title.localizedCaseInsensitiveContains(query)
                var entries = part.items.compactMap { items[$0] }.filter { matches($0, inMatchingPart: titleHit) }
                if group.directoriesFirst { entries = entries.filter(\.folder) + entries.filter { !$0.folder } }
                let filtered = !query.isEmpty || tag != nil
                // Empty named dividers survive file moves and can still be found by title.
                let emptyTitleHit = titleHit && part.items.isEmpty && tag == nil
                if filtered && entries.isEmpty && !emptyTitleHit { continue }
                var visiblePart = part
                if filtered { visiblePart.folded = false }
                out.append(
                    entries, part: visiblePart, line: idx > 0 && (!filtered || !part.title.isEmpty || !out.entries.isEmpty),
                    folded: visiblePart.folded)
            }
        }
        return out
    }
}
