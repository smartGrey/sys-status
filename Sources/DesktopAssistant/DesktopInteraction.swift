import AppKit

extension DesktopBoard {
    func section(at point: NSPoint) -> DesktopSection? {
        guard boardBounds.contains(point) else { return nil }
        return sections.first { $0.frame.contains(point) }
    }

    func makeResizeHandles() -> [DesktopResizeHandle] {
        guard !quick, !filtering, let owner = controller, columns.count == owner.organization.columns.count,
            columns.map(\.source) == Array(owner.organization.columns.indices)
        else { return [] }
        let frames = Dictionary(uniqueKeysWithValues: sections.map { ($0.group.id, $0.frame) })
        let box = boardBounds
        return columns.indices.dropLast().compactMap { i in
            let x = (columns[i].frame.maxX + columns[i + 1].frame.minX) / 2 - horizontal
            let guide = CGRect(x: x - 4, y: box.minY, width: 8, height: box.height)
            // Keep the full guide, but only register the heights occupied on either side.
            let adjacent = (columns[i].ids + columns[i + 1].ids).compactMap { frames[$0] }
            var regions: [CGRect] = []
            for frame in adjacent.sorted(by: { $0.minY < $1.minY }) {
                let visible = frame.intersection(box)
                guard !visible.isEmpty else { continue }
                let region = CGRect(x: guide.minX, y: visible.minY, width: guide.width, height: visible.height)
                if let last = regions.last, last.maxY >= region.minY {
                    regions[regions.count - 1] = last.union(region)
                } else {
                    regions.append(region)
                }
            }
            return regions.isEmpty ? nil : DesktopResizeHandle(index: i, guide: guide, regions: regions)
        }
    }

    func resizeHandle(at point: CGPoint) -> DesktopResizeHandle? {
        handles.first { $0.contains(point) }
    }

    var resizeGuide: CGRect? {
        if let resize { return handles.first { $0.index == resize.index }?.guide }
        return resizeHandle(at: hover)?.guide
    }

    func plusIndex(_ s: DesktopSection, _ p: CGPoint) -> Int? {
        guard !quick, !filtering, draggingGroup == nil, sourceIDs.isEmpty, s.group.ordinary, let i = s.index(at: p) else {
            return nil
        }
        let edge = p.y < s.rect(i).midY ? i : i + 1
        guard let button = s.plus(edge), abs(p.y - button.midY) <= 12, s.body.contains(button) else { return nil }
        return edge
    }

    var canShowTrash: Bool {
        guard let owner = controller else { return false }
        return owner.writable && editing == nil && !scrolling && !inLiveResize && ease == 0
            && (down == nil || trashPress != nil) && sourceIDs.isEmpty && incoming == nil && insertion == nil
            && targetText == nil && !owner.menuTracking.isActive && owner.preview?.isVisible != true && popover?.isShown != true
    }

    func hoveredTrashButton(_ s: DesktopSection, _ index: Int) -> CGRect? {
        guard s.rect(index).contains(hover), s.body.contains(hover), boardBounds.contains(hover),
            canShowTrash, plusIndex(s, hover) == nil else { return nil }
        return s.trashButton(index, in: boardBounds)
    }

    func trashHit(at point: CGPoint) -> DesktopRow? {
        guard let s = section(at: point), let i = s.index(at: point),
            hoveredTrashButton(s, i)?.contains(point) == true else { return nil }
        return DesktopRow(section: s, index: i)
    }

    func cancelTrashPress() {
        guard trashPress != nil else { return }
        resetPointer()
    }

    func refreshTrashControls() {
        if let section = section(at: hover) { setNeedsDisplay(section.frame) }
        window?.invalidateCursorRects(for: self)
        BackgroundCursor.refresh(self)
    }

    func togglePanel(_ id: String) {
        guard let owner = controller else { return }
        owner.panelGroup = owner.panelGroup == id ? nil : id
        reload()
        if let h = sections.first(where: { $0.group.id == id })?.title {
            panelOffset += min(0, h.minY - boardBounds.minY) + max(0, h.minY - boardBounds.maxY + 104)
            reload()
        }
    }
    func editableName(_ section: DesktopSection) -> CGRect {
        guard !quick, !filtering, !section.group.permanent else { return .null }
        return section.headingName(unread: unread(section.group).count, quick: false).text
    }

    func clickableTitle(_ section: DesktopSection) -> Bool {
        guard section.group.id != DesktopGroup.search else { return false }
        if filtering { return !quick && section.group.collapsed && !section.entries.isEmpty }
        return quick || section.group.id != DesktopGroup.recent || section.entries.count > 3
    }
    var endingInteraction: Bool {
        editing != nil || search.currentEditor() != nil || popover?.isShown == true
            || controller?.preview?.isVisible == true || controller?.hoverPreview.showingHover == true
            || controller?.menuTracking.isActive == true
    }

    private func isWallpaperClick(_ event: NSEvent, at p: CGPoint) -> Bool {
        // The layout viewport excludes the entire Dock strip. macOS still delivers
        // clicks on the wallpaper beyond either end of the Dock to the full board.
        !quick && bounds.contains(p)
            && event.modifierFlags.intersection([.control, .command, .option, .shift, .function]).isEmpty
            && section(at: p) == nil && resizeHandle(at: p) == nil
    }

    func pointerDown(_ event: NSEvent) {
        wallpaper.press = nil
        guard let owner = controller else { return }
        if event.modifierFlags.contains(.control) {
            contextMenu(event)
            return
        }
        if quick { owner.keepPanelOpen?() }
        let p = convert(event.locationInWindow, from: nil)
        let trash = trashHit(at: p)
        let dismissing = dismissingPress === event || endingInteraction
        dismissingPress = nil
        window?.makeKey()
        guard window?.makeFirstResponder(self) != false, editing == nil else { return }
        if let trash {
            touch(trash.section.group.id)
            trashPress = trash
            down = p
            needsDisplay = true
            return
        }
        // Never turn a second press during an in-flight trash operation into a double-click to open.
        if owner.busy, let s = section(at: p), let i = s.index(at: p),
            s.trashButton(i, in: boardBounds)?.contains(p) == true { return }
        if quick && panelSearchFrame.contains(p) {
            focusSearch()
            return
        }
        if isWallpaperClick(event, at: p) {
            if dismissing {
                popover?.close()
                if owner.preview?.isVisible == true { owner.preview?.closePreview() }
                wallpaper.press = .unknown
            } else if let screen = window?.screen {
                wallpaper.press = wallpaper.read(screen)
            } else {
                wallpaper.press = .unknown
            }
        }
        if !quick && owner.groupsHidden {
            if wallpaper.press != nil { down = p }
            return
        }
        if let i = resizeHandle(at: p)?.index {
            var w = columns.map(\.frame.width)
            if event.clickCount == 2 {
                let half = (w[i] + w[i + 1]) / 2
                w[i] = half
                w[i + 1] = half
                owner.change { $0.weights = w }
            } else {
                down = p
                resize = .init(index: i, widths: w, start: p.x, preview: w)
            }
            return
        }
        let section = section(at: p)
        if let s = section {
            touch(s.group.id)
            let g = s.group
            let id = g.id
            if id == DesktopGroup.search {
                if searchDragRect.contains(p) {
                    down = p
                    downGroup = id
                } else {
                    focusSearch()
                }
                return
            }
            if s.title.contains(p) {
                let n = unread(g).count
                if !filtering, n > 0, s.badge(n, quick: quick).contains(p) {
                    revealNew(id)
                    return
                }
                if quick {
                    if !filtering { togglePanel(id) }
                    return
                }
                if filtering {
                    if g.collapsed && !s.entries.isEmpty { showMatches(s) }
                    return
                }
                if g.ordinary && s.more.contains(p) {
                    groupMenu(g, at: p)
                    return
                }
                downGroup = id
            } else if !filtering && g.ordinary && s.body.contains(p) {
                if let i = plusIndex(s, p), s.plus(i)?.contains(p) == true {
                    owner.change { $0.edit(id) { $0.split(before: s.entries[i].id, visualOrder: s.entries.map(\.id)) } }
                    return
                }
                if let d = s.rows.dividers.first(where: { s.line($0.top).contains(p) }) {
                    if s.partArrow(d.top).contains(p) {
                        let offset = s.offset
                        selection.subtract(d.part.items)
                        owner.change {
                            $0.edit(id) { g in
                                if let i = g.parts.firstIndex(where: { $0.id == d.part.id }) { g.parts[i].folded.toggle() }
                            }
                        }
                        if !quick, let updated = sections.first(where: { $0.group.id == id }) {
                            scrollTo(updated, value: offset)
                            reload()
                        }
                    } else if !quick, s.minus(d.top).contains(p) {
                        owner.change { $0.edit(id) { $0.merge(d.part.id) } }
                    } else if !quick, s.partTitle(d.top).contains(p) {
                        beginEdit(.part(id, d.part.id), text: d.part.title, frame: s.partTitle(d.top))
                    }
                    return
                }
            }
        }
        down = p
        let flags = event.modifierFlags
        defer { needsDisplay = true }
        guard let section, let index = section.index(at: p) else {
            if downGroup == nil {
                let additive = !flags.intersection([.command, .shift]).isEmpty
                marqueeSession = DesktopMarquee(board: self, additive: additive)
                // A plain wallpaper press might move windows. Keep the selection
                // until mouse-up or until a drag starts a real marquee.
                if !additive && wallpaper.press == nil { selection.removeAll() }
            }
            return
        }
        let item = section.entries[index]
        if !section.group.ordinary { touchGroups(containing: [item.id]) }
        let row = DesktopRow(section: section, index: index)
        downItem = item.id
        if flags.contains(.shift) {
            selectRow(row, extend: true, additive: flags.contains(.command))
        } else if flags.contains(.command) {
            if selection.insert(item.id).inserted {
                setFocus(row)
            } else {
                selection.remove(item.id)
                resolveFocus(near: p)
            }
        } else {
            if !selection.contains(item.id) { selection = [item.id] }
            setFocus(row)
            if event.clickCount == 2 { open([item]) }
        }
    }

    func pointerUp(_ event: NSEvent) {
        guard let down, let owner = controller else { return }
        let p = convert(event.locationInWindow, from: nil)
        defer {
            if let id = downGroup { touch(id) }
            if let item = downItem { touchGroups(containing: [item]) }
            if marquee != nil {
                resolveFocus(near: p)
                touchGroups(containing: Array(selection))
            }
            resetPointer()
            owner.flush()
        }
        if let press = trashPress {
            guard let row = trashHit(at: p), row.section.group.id == press.section.group.id, row.item == press.item else { return }
            owner.trash([row.item], from: self, clickedRow: row)
        } else if let resize {
            hover = p
            self.resize = nil
            if resize.widths != resize.preview { owner.change { $0.weights = resize.preview } }
            reload()
        } else if draggingGroup != nil {
            let next = groupPreview
            groupPreview = nil
            if boardBounds.contains(p), let next {
                owner.change {
                    $0.columns = next.columns
                    $0.bottom = next.bottom
                }
            }
            reload()
            if draggingGroup == DesktopGroup.search && filtering { freezeSearchLayout() }
        } else if let id = downGroup, let s = section(at: p), s.group.id == id, s.title.contains(p),
            hypot(p.x - down.x, p.y - down.y) < 4 {
            if id == DesktopGroup.search {
                focusSearch()
            } else if editableName(s).contains(down) {
                let f = CGRect(x: s.title.minX + 14, y: s.title.midY - 14, width: s.title.width - 85, height: 28)
                beginEdit(.group(id), text: s.group.name, frame: f)
            } else if id == DesktopGroup.recent {
                if s.entries.count > 3 {
                    recentExpanded.toggle()
                    scrollStates[id] = nil
                    reload()
                }
            } else {
                owner.change { $0.edit(id) { $0.collapsed.toggle() } }
            }
        } else if let downItem, event.modifierFlags.intersection([.shift, .command]).isEmpty {
            selection = [downItem]
        } else if marquee != nil {
            dragPoint = p
            refreshMarquee()
        } else if wallpaper.press != nil, let screen = window?.screen,
            hypot(p.x - down.x, p.y - down.y) < 4, isWallpaperClick(event, at: p) {
            switch wallpaper.finish(on: screen, at: event.timestamp, single: event.clickCount == 1) {
            case .ignore: break
            case .deselect: clearSelection()
            case .toggle: toggleSystemDesktop()
            }
        } else if marqueeSession != nil, selection.isEmpty {
            clearSelection()
        }
    }
    func resetPointer() {
        let changed = groupPreview != nil || resize != nil || draggingGroup != nil
        down = nil
        trashPress = nil
        wallpaper.press = nil
        downGroup = nil
        downItem = nil
        resize = nil
        draggingGroup = nil
        groupPreview = nil
        liftFrame = nil
        marquee = nil
        marqueeSession = nil
        if !quick { controller?.finishMarquee() }
        clearDrop()
        if changed { reload() }
        needsDisplay = true
    }
    func dragGroup(to p: CGPoint) {
        guard let id = downGroup, let down, let owner = controller,
            let s = sections.first(where: { $0.group.id == id })
        else { return }
        if draggingGroup == nil {
            draggingGroup = id
            dragPoint = down
            liftFrame = s.frame
            startEdgeScroll()
        }
        if let last = dragPoint { liftFrame = liftFrame?.offsetBy(dx: p.x - last.x, dy: p.y - last.y) }
        dragPoint = p
        syncGlass()
        needsDisplay = true
        guard boardBounds.contains(p),
            let col = columns.min(by: { abs($0.frame.midX - horizontal - p.x) < abs($1.frame.midX - horizontal - p.x) })
        else { return }
        var state = owner.organization
        let others = col.ids.compactMap { key in sections.first { $0.group.id == key && key != id } }
        let bottom: Bool
        if p.y <= boardBounds.minY + 32 {
            bottom = false
        } else if p.y >= boardBounds.maxY - 32 {
            bottom = true
        } else if let neighbor = others.first(where: { $0.frame.minY <= p.y && $0.frame.maxY >= p.y }) {
            bottom = state.bottom.contains(neighbor.group.id)
        } else if abs(p.y - boardBounds.midY) < 10, let preview = groupPreview {
            bottom = preview.bottom.contains(id)
        } else {
            bottom = p.y > boardBounds.midY
        }
        let same = others.filter { state.bottom.contains($0.group.id) == bottom }
        let before = same.first { $0.frame.midY > p.y }?.group.id
        let target =
            (before ?? same.last?.group.id).flatMap { item in state.columns.firstIndex { $0.contains(item) } } ?? col.source
        state.place(id, in: target, before: before, atBottom: bottom)
        if groupPreview != state {
            animateLayout()
            groupPreview = state
            reload()
        }
    }
    func pointerDragged(_ event: NSEvent) {
        guard let down else { return }
        let p = convert(event.locationInWindow, from: nil)
        if trashPress != nil {
            if trashHit(at: p) == nil { cancelTrashPress() }
            updateHover(p)
            return
        }
        if var resize {
            let i = resize.index
            let w = resize.widths
            let dx = min(w[i + 1] - DesktopLayout.minimum, max(DesktopLayout.minimum - w[i], p.x - resize.start))
            resize.preview[i] = w[i] + dx
            resize.preview[i + 1] = w[i + 1] - dx
            self.resize = resize
            reload()
            return
        }
        guard marquee != nil || hypot(p.x - down.x, p.y - down.y) >= 4 else { return }
        wallpaper.press = nil
        if !quick && controller?.groupsHidden == true { return }
        if downGroup != nil {
            dragGroup(to: p)
        } else if let downItem {
            if selection.contains(downItem) { beginFiles(event, point: p) }
        } else if marqueeSession != nil {
            dragPoint = p
            refreshMarquee(delta: event.deltaY)
        }
    }

    func scroll(_ event: NSEvent) {
        cancelTrashPress()
        guard editing == nil else { return }
        let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 24
        let dx = event.scrollingDeltaX * factor
        let dy = event.scrollingDeltaY * factor
        if let s = section(at: convert(event.locationInWindow, from: nil)) { touch(s.group.id) }
        if quick {
            panelOffset -= dy
        } else if abs(dx) > abs(dy) || event.modifierFlags.contains(.shift) {
            horizontal -= abs(dx) > abs(dy) ? dx : dy
        } else if let s = section(at: convert(event.locationInWindow, from: nil)) {
            if s.group.id != DesktopGroup.recent || recentExpanded { scrollTo(s, value: s.offset - dy) }
        } else {
            horizontal -= dy
        }
        horizontalAim = nil
        scrolling = true
        scrollTimer?.invalidate()
        scrollTimer = Timer.scheduledTimer(withTimeInterval: 0.18, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scrolling = false
                self?.refreshTrashControls()
                self?.needsDisplay = true
                self?.controller?.flush()
                self?.refreshSelectionPreview()
            }
        }
        reload()
    }

    func handleKey(_ event: NSEvent) -> Bool {
        guard let owner = controller else { return false }
        let command = event.modifierFlags.contains(.command)
        if !command && (123...126).contains(event.keyCode) {
            guard !event.modifierFlags.contains(.control), !event.modifierFlags.contains(.option) else { return false }
            step(keyCode: event.keyCode, extend: event.modifierFlags.contains(.shift))
            owner.flush()
            return true
        }
        let key = event.charactersIgnoringModifiers?.lowercased()
        let files = selected
        if command, !quick, ["+", "=", "-", "0"].contains(key ?? "") {
            let feedback = OperationFeedback(screen: window?.screen ?? OperationFeedback.shortcut.screen)
            let zoom = key == "0" ? 100 : max(80, min(180, owner.settings.style.zoom + (key == "-" ? -10 : 10)))
            if owner.changeStyle({ $0.zoom = zoom }) {
                feedback.show("桌面缩放 \(owner.settings.style.zoom)%")
            }
            return true
        }
        if command {
            guard !event.modifierFlags.contains(.control), !event.modifierFlags.contains(.shift),
                !event.modifierFlags.contains(.option) || event.keyCode == 8
            else { return false }
            switch event.keyCode {
            case 51: if !event.isARepeat { owner.trash(files, from: self) }
            case 8: copyFiles(files, paths: event.modifierFlags.contains(.option))
            case 6: if !event.isARepeat { owner.undo() }
            case 0:
                selection = Set(sections.flatMap { accessible($0) }.filter { !$0.volume }.map(\.id))
                resolveFocus()
                setFocus(focusedRow)
            case 3: focusSearch()
            case 31: open(files)
            default: return false
            }
        } else if event.keyCode == 53 {
            if down != nil {
                if let marqueeSession { selection = marqueeSession.previous }
                resetPointer()
            } else if !search.stringValue.isEmpty {
                finishSearch()
            } else if !selection.isEmpty {
                clearSelection()
            } else if !quick && owner.filtering != nil {
                owner.filtering = nil
                owner.redraw()
            } else if quick {
                owner.hidePanel?()
            } else {
                window?.resignKey()
            }
        } else if event.keyCode == 49, let first = files.first {
            owner.showQuickLook(first)
        } else if event.keyCode == 36, files.count == 1 {
            editFile(files[0])
        } else if key == "t", !files.isEmpty, !files.contains(where: \.volume) {
            present(tagMenu(owner, ids: files.map(\.id)), at: menuPoint(for: files[0].id))
        } else {
            return false
        }
        if !(command && event.keyCode == 3) {
            touchGroups(containing: selected.map(\.id))
        }
        needsDisplay = true
        owner.flush()
        refreshSelectionPreview()
        return true
    }

    private func menuPoint(for id: String) -> NSPoint {
        for section in sections {
            if let i = section.entries.firstIndex(where: { $0.id == id }) {
                return NSPoint(x: section.icon(i).maxX, y: section.rect(i).midY)
            }
        }
        return .zero
    }
}
