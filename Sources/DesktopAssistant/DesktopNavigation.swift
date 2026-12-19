import AppKit

// The same file can have a row both in Recent and in its home group.
struct DesktopRow {
    let section: DesktopSection
    let index: Int
    var item: DesktopItem { section.entries[index] }
    var rect: CGRect { section.rect(index) }
}

extension DesktopBoard {
    var focusedRow: DesktopRow? {
        guard let anchor, selection.contains(anchor),
            let section = sections.first(where: { $0.group.id == selectionGroup }),
            let i = accessible(section).firstIndex(where: { $0.id == anchor }) else { return nil }
        return DesktopRow(section: section, index: i)
    }

    func setFocus(_ row: DesktopRow?, extending: Bool = false, aim: CGFloat? = nil) {
        if !extending { rangeStart = row?.item.id }
        anchor = row?.item.id
        selectionGroup = row?.section.group.id
        horizontalAim = aim
        selectionRevision += 1
        previewDismissed = false
        needsDisplay = true
    }

    func clearSelection() {
        selection.removeAll()
        setFocus(nil)
    }

    // Resolve a marquee at mouse-up, never on each drag sample. For a plain
    // refresh, retain the existing focus if it is still accessible.
    func resolveFocus(near point: CGPoint? = nil) {
        if point == nil && focusedRow != nil { return }
        var nearest: DesktopRow?
        var distance = CGFloat.infinity
        if !selection.isEmpty {
            for section in sections {
                for (i, item) in accessible(section).enumerated() where selection.contains(item.id) {
                    let row = DesktopRow(section: section, index: i)
                    guard let point else { setFocus(row); return }
                    let r = row.rect.intersection(section.body).intersection(boardBounds)
                    guard !r.isEmpty else { continue }
                    let dx = max(0, r.minX - point.x, point.x - r.maxX)
                    let dy = max(0, r.minY - point.y, point.y - r.maxY)
                    let d = dx * dx + dy * dy
                    if d < distance { nearest = row; distance = d }
                }
            }
            if point != nil && nearest == nil { resolveFocus(); return }
        }
        if nearest != nil || anchor != nil || selectionGroup != nil { setFocus(nearest) }
    }

    func selectRow(_ row: DesktopRow, extend: Bool = false, additive: Bool = false, aim: CGFloat? = nil) {
        let section = row.section
        if extend, section.group.id == selectionGroup, let rangeStart,
            let start = accessible(section).firstIndex(where: { $0.id == rangeStart })
        {
            let ids = section.entries[min(start, row.index)...max(start, row.index)].map(\.id)
            selection = additive ? selection.union(ids) : Set(ids)
            setFocus(row, extending: true)
        } else {
            selection = [row.item.id]
            setFocus(row, aim: aim)
        }
    }

    func revealSelection(_ row: DesktopRow) {
        touchGroups(containing: [row.item.id])
        let s = row.section
        let box = quick ? boardBounds : s.body
        let dy = min(0, row.rect.minY - box.minY) + max(0, row.rect.maxY - box.maxY)
        let dx = min(0, s.frame.minX - boardBounds.minX) + max(0, s.frame.maxX - boardBounds.maxX)
        if quick {
            panelOffset += dy
        } else {
            if dy != 0 { scrollTo(s, value: s.offset + dy) }
            horizontal += dx
        }
        if dy != 0 || dx != 0 { reload() }
        refreshSelectionPreview()
    }

    private func boundaryRow(in s: DesktopSection, forward: Bool) -> DesktopRow? {
        var section = s
        // An accordion can have content in a closed group. Open only the chosen
        // group and take the new frames before computing scroll distances.
        if quick && !filtering && section.group.collapsed && !section.entries.isEmpty {
            controller?.panelGroup = section.group.id
            reload()
            guard let updated = sections.first(where: { $0.group.id == s.group.id }) else { return nil }
            section = updated
        }
        let count = accessible(section).count
        guard count > 0 else { return nil }
        return DesktopRow(section: section, index: forward ? 0 : count - 1)
    }

    private func verticalNeighbor(of row: DesktopRow, forward: Bool, extend: Bool) -> DesktopRow? {
        let s = row.section
        let next = row.index + (forward ? 1 : -1)
        if accessible(s).indices.contains(next) { return DesktopRow(section: s, index: next) }
        guard !extend else { return nil }
        let adjacent = sections.filter {
            $0.frame.minX == s.frame.minX && (forward ? $0.frame.minY > s.frame.minY : $0.frame.minY < s.frame.minY)
        }
        for candidate in adjacent.sorted(by: { forward ? $0.frame.minY < $1.frame.minY : $0.frame.minY > $1.frame.minY }) {
            if let result = boundaryRow(in: candidate, forward: forward) { return result }
        }
        return nil
    }

    private func horizontalNeighbor(of row: DesktopRow, right: Bool, y: CGFloat) -> DesktopRow? {
        let x = row.section.frame.minX
        var best: DesktopRow?
        var rank = (CGFloat.infinity, CGFloat.infinity, CGFloat.infinity)
        for s in sections where right ? s.frame.minX > x : s.frame.minX < x {
            let dx = abs(s.frame.minX - x)
            guard dx <= rank.0 else { continue }
            // Include overflow columns beyond the horizontal viewport, but only
            // compare rows actually exposed by each group's own scroll position.
            let available = accessible(s)
            for i in s.visible(in: s.body) where available.indices.contains(i) {
                let mid = s.rect(i).midY
                let score = (dx, abs(mid - y), mid)
                if score < rank {
                    rank = score
                    best = DesktopRow(section: s, index: i)
                }
            }
        }
        return best
    }

    func step(keyCode: UInt16, extend: Bool) {
        let horizontal = keyCode == 123 || keyCode == 124
        guard !horizontal || (!quick && !extend) else { return }
        let forward = keyCode == 124 || keyCode == 125
        resolveFocus()
        var target: DesktopRow?
        var aim: CGFloat?
        if let row = focusedRow {
            if horizontal {
                let y = horizontalAim ?? row.rect.midY
                target = horizontalNeighbor(of: row, right: forward, y: y)
                aim = y
            } else {
                horizontalAim = nil
                target = verticalNeighbor(of: row, forward: forward, extend: extend)
            }
            if target == nil && !extend { target = row }
        } else {
            let ordered = forward ? sections : Array(sections.reversed())
            let visible = ordered.filter { !accessible($0).isEmpty }
            for s in visible.isEmpty ? ordered : visible {
                if let row = boundaryRow(in: s, forward: forward) { target = row; break }
            }
        }
        guard let target else { return }
        selectRow(target, extend: extend, aim: aim)
        revealSelection(target)
    }
}
