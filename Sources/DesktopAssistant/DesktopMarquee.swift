import AppKit

struct DesktopMarquee {
    struct Edge {
        let group: String
        let since: TimeInterval
        var lastTick: TimeInterval
        var velocity: CGFloat // Board points per second, positive downwards.
        var limit: CGFloat
        var push: CGFloat = 0
        var pinned = false
        var retreat: CGFloat = 0

        // Only a new drag sample can add distance. A timer or layout pass
        // must preserve the held speed even if the cursor is motionless.
        mutating func updatePush(distance: CGFloat, tolerance: CGFloat, delta: CGFloat?) {
            guard let delta else { return }
            // Converting the last screen point into scaled board coordinates
            // can round the distance up by a few ulps.
            let atEdge = distance <= tolerance + 1e-6
            if pinned && atEdge {
                let outward = velocity < 0 ? -delta : delta
                push = min(4 * DesktopLayout.row, max(0, push + outward * 0.25))
            }
            pinned = atEdge
            let inward = atEdge ? 0 : min(12, distance - tolerance)
            if inward > retreat {
                let fraction = (12 - inward) / (12 - retreat)
                push *= fraction * fraction
            }
            retreat = inward
        }
    }

    let previous: Set<String>
    let base: Set<String>
    let horizontal: CGFloat
    let panelOffset: CGFloat
    let offsets: [String: CGFloat]
    var edge: Edge?
    var panelEdge: (step: CGFloat, since: TimeInterval)?

    @MainActor init(board: DesktopBoard, additive: Bool) {
        previous = board.selection
        base = additive ? previous : []
        horizontal = board.horizontal
        panelOffset = board.panelOffset
        offsets = Dictionary(uniqueKeysWithValues: board.sections.map { ($0.group.id, $0.offset) })
    }

    // Reserve headroom for continued pushing even on a display with
    // a large area of wallpaper beyond the list.
    static func speed(distance: CGFloat, band: CGFloat, push: CGFloat) -> CGFloat {
        let row = DesktopLayout.row
        let outside = max(0, distance)
        let d = max(0, band + min(0, distance)) + row * outside / (row + outside) + push
        return row * 24 * d * d / (64 * 64 + d * d)
    }

    mutating func trackList(_ section: DesktopSection, visible: CGRect, screen: CGRect, tolerance: CGFloat,
                            start: CGFloat, pointer: CGPoint, delta: CGFloat?, now: TimeInterval) {
        let body = section.body.intersection(visible)
        guard !body.isEmpty, screen.contains(pointer) else { edge = nil; return }
        let id = section.group.id
        let up = pointer.y < body.midY
        let band = min(22, body.height / 3)
        let distance = up ? body.minY - pointer.y : pointer.y - body.maxY
        let initial = offsets[id] ?? section.offset
        // If the drag began outside, bringing it back must stop precisely
        // at the original row, including after a fast tick.
        var limit: CGFloat = up ? 0 : section.maxOffset
        if up && start <= section.body.minY && pointer.y <= section.body.minY { limit = initial }
        if !up && start >= section.body.maxY && pointer.y >= section.body.maxY { limit = initial }
        guard distance > -band, up ? section.offset > limit : section.offset < limit else {
            edge = nil
            return
        }
        let sign: CGFloat = up ? -1 : 1
        let continuing = edge?.group == id && edge?.velocity.sign == sign.sign
        var next = Edge(group: id, since: now, lastTick: now, velocity: sign, limit: limit)
        if continuing, let edge { next = edge }
        let toEdge = up ? pointer.y - screen.minY : screen.maxY - pointer.y
        next.updatePush(distance: toEdge, tolerance: tolerance, delta: delta)
        next.limit = limit
        next.velocity = sign * Self.speed(distance: distance, band: band, push: next.push)
        edge = next
    }

    static func panelStep(at pointerY: CGFloat, in body: CGRect, offset: CGFloat, maximum: CGFloat) -> CGFloat {
        guard maximum > 0, !body.isEmpty else { return 0 }
        let band = min(22, body.height / 3)
        let y = min(body.maxY, max(body.minY, pointerY))
        let penetration = max(0, y - body.maxY + band) - max(0, body.minY + band - y)
        return min(maximum - offset, max(-offset, penetration / band * 10))
    }
}

extension DesktopBoard {
    // The panel scrolls as a single document. Desktop groups share x but each
    // has its own content-space origin, including when the drag began outside.
    func refreshMarquee(delta: CGFloat? = nil, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard var session = marqueeSession, let down, let p = dragPoint else { return }
        let box = boardBounds
        var start = CGPoint(x: down.x + session.horizontal - horizontal, y: down.y + session.panelOffset - panelOffset)
        let end = CGPoint(x: min(box.maxX, max(box.minX, p.x)), y: min(box.maxY, max(box.minY, p.y)))
        func frame() -> CGRect {
            CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                   width: abs(start.x - end.x), height: abs(start.y - end.y))
        }
        let rect = frame()
        var result = session.base
        var covered = 0
        var single: DesktopSection?
        for s in sections where !s.group.collapsed && s.group.id != DesktopGroup.disks && !s.entries.isEmpty {
            let body = s.body
            guard !body.isEmpty, rect.maxX > body.minX, rect.minX < body.maxX else { continue }
            let initial = session.offsets[s.group.id] ?? s.offset
            // A drag that began outside can return to the header with the
            // original row still above the viewport. Let it scroll back to it.
            let above = rect.maxY <= body.minY
            let below = rect.minY >= body.maxY
            if above && s.offset <= initial || below && s.offset >= initial { continue }
            covered += 1
            single = s
            let a = min(body.height, max(0, start.y - body.minY)) + initial
            let b = min(body.height, max(0, end.y - body.minY)) + s.offset
            guard a != b else { continue }
            let limit = s.group.id == DesktopGroup.recent && !recentExpanded ? min(3, s.entries.count) : s.entries.count
            var index = s.rows.firstEnding(after: min(a, b))
            while index < limit && s.rows.tops[index] < max(a, b) {
                result.insert(s.entries[index].id)
                index += 1
            }
        }
        selection = result

        if quick {
            let step = box.insetBy(dx: 0, dy: -12).contains(p)
                ? DesktopMarquee.panelStep(at: p.y, in: box, offset: panelOffset, maximum: panelHeight - box.height) : 0
            let since = session.panelEdge.flatMap { $0.step.sign == step.sign ? $0.since : nil } ?? now
            session.panelEdge = step == 0 ? nil : (step, since)
        } else if covered == 1, let s = single {
            let id = s.group.id
            // The flipped board spans the physical display, including the
            // menu bar and Dock. Only drawing and selection use the inset box.
            let target = section(at: p)?.group.id
            if target == nil || target == id, id != DesktopGroup.recent || recentExpanded {
                session.trackList(s, visible: box, screen: bounds, tolerance: bounds.height / max(1, self.frame.height),
                                  start: down.y, pointer: p, delta: delta, now: now)
            } else {
                session.edge = nil
            }
            if let initial = session.offsets[id], initial != s.offset {
                let origin = min(s.body.maxY, max(s.body.minY, down.y))
                start.y = min(s.body.maxY, max(s.body.minY, origin + initial - s.offset))
            }
        } else {
            session.edge = nil
        }
        marquee = frame().intersection(box)
        marqueeSession = session
        if session.edge == nil && session.panelEdge == nil {
            edgeTimer?.invalidate()
            edgeTimer = nil
        } else {
            startEdgeScroll()
        }
        needsDisplay = true
    }

    func advanceMarquee(at now: TimeInterval) {
        // Keep sorted/filtered rows intact. Only move their viewport.
        if let edge = marqueeSession?.edge {
            let elapsed = min(0.05, now - max(edge.lastTick, edge.since + 0.2))
            guard elapsed > 0, let i = sections.firstIndex(where: { $0.group.id == edge.group }) else { return }
            marqueeSession?.edge?.lastTick = now
            let proposed = sections[i].offset + edge.velocity * elapsed
            sections[i].offset = edge.velocity < 0 ? max(edge.limit, proposed) : min(edge.limit, proposed)
            scrollTo(sections[i], value: sections[i].offset)
        } else {
            guard let (step, since) = marqueeSession?.panelEdge, now >= since + 0.2 else { return }
            panelOffset += step
            for i in columns.indices { columns[i].top -= step }
            for i in sections.indices { sections[i].frame.origin.y -= step }
        }
        updateVisibleRows()
        refreshMarquee(now: now)
    }
}
