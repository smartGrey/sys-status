import AppKit

struct DesktopDrop {
    let group: String
    let before: String?
    let folder: DesktopItem?
    var marker: NSRect?
    var part: String?
    var actualY: CGFloat?
    var mixed = false
}

extension DesktopBoard {
    func dragImage(for item: DesktopItem, count: Int) -> NSImage {
        let icon = image(for: item)
        let font = NSFont.systemFont(ofSize: 14, weight: .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        let label = NSAttributedString(
            string: item.name.replacingOccurrences(of: "\n", with: " "),
            attributes: [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: paragraph])
        let width = min(225, ceil(label.size().width) + 3)
        let total = NSAttributedString(
            string: "\(count)",
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: DesktopPalette.ink])
        let badge = ceil(total.size().width) + 14
        let size = CGSize(width: width + 72 + (count > 1 ? badge + 6 : 0), height: 54)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }
        DesktopPalette.color(0x252C35, 0.96).setFill()
        NSBezierPath(roundedRect: CGRect(origin: .zero, size: size), xRadius: 13, yRadius: 13).fill()
        let scale = 40 / max(1, icon.size.width, icon.size.height)
        let extent = CGSize(width: icon.size.width * scale, height: icon.size.height * scale)
        icon.draw(in: CGRect(x: 28 - extent.width / 2, y: 27 - extent.height / 2, width: extent.width, height: extent.height))
        label.draw(in: CGRect(x: 57, y: 27 - label.size().height / 2, width: width, height: label.size().height + 1))
        if count > 1 {
            let r = CGRect(x: size.width - badge - 10, y: 16, width: badge, height: 22)
            DesktopPalette.mint.setFill()
            NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11).fill()
            total.draw(at: CGPoint(x: r.midX - total.size().width / 2, y: r.midY - total.size().height / 2))
        }
        return image
    }

    func beginFiles(_ event: NSEvent, point: NSPoint) {
        guard let owner = controller, sourceIDs.isEmpty else { return }
        let order = selected.map(\.id)
        var files = selected
        if let first = files.firstIndex(where: { $0.id == downItem }), first > 0 {
            files.insert(files.remove(at: first), at: 0)
        }
        guard !files.isEmpty, files.allSatisfy({ owner.validated($0) != nil }) else { return }
        let items = files.enumerated().map { i, item in
            let drag = NSDraggingItem(pasteboardWriter: item.url as NSURL)
            let preview = i == 0 ? dragImage(for: item, count: files.count) : image(for: item)
            let size = i == 0 ? preview.size : CGSize(width: 40, height: 40)
            drag.setDraggingFrame(
                .init(x: point.x - 28, y: point.y - size.height / 2, width: size.width, height: size.height), contents: preview)
            return drag
        }
        sourceIDs = order
        localDrop = false
        resetPointer()
        let session = beginDraggingSession(with: items, event: event, source: self)
        session.draggingFormation = items.count > 1 ? .stack : .none
        session.animatesToStartingPositionsOnCancelOrFail = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.generic, .move, .copy] : [.move, .copy, .link, .generic]
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        touchGroups(containing: sourceIDs)
        sourceIDs.removeAll()
        clearDrop()
        if !operation.isEmpty {
            if quick, !localDrop, window?.isMovable != true { (window as? StatusPanelWindow)?.dismissPanel?() }
            controller?.refresh()
        }
        localDrop = false
        refreshSelectionPreview()
    }

    func clearDrop() {
        cancelDropReveal()
        edgeTimer?.invalidate()
        edgeTimer = nil
        dragPoint = nil
        incoming = nil
        previousInsertion = nil
        insertion = nil
        folderTarget = nil
        targetText = nil
        needsDisplay = true
        controller?.flush()
        controller?.surface?.board.resumeFollowing()
    }

    func destination(at point: NSPoint, directories: Bool? = nil, mixed: Bool = false) -> DesktopDrop? {
        guard let drop = rawDestination(at: point), drop.folder == nil,
            directories != nil || mixed, let section = section(at: point), section.group.directoriesFirst,
            let part = drop.part ?? section.group.parts.last?.id
        else { return rawDestination(at: point) }
        let members = section.entries.indices.filter { section.rows.partIDs[$0] == part }
        guard let first = members.first, let last = members.last else { return drop }
        let boundary = members.first { !section.entries[$0].folder } ?? last + 1
        let raw = drop.before.flatMap { key in members.first { section.entries[$0].id == key } } ?? last + 1
        let i = mixed ? boundary : (directories == true ? min(boundary, raw) : max(boundary, raw))
        let next = i <= last && (mixed || section.entries[i].folder == directories) ? section.entries[i].id : nil
        let y = i == first ? section.rect(i).minY : section.rect(i - 1).maxY
        let marker = CGRect(
            x: section.body.minX, y: min(section.body.maxY, max(section.body.minY, y)) - 1, width: section.body.width, height: 3
        )
        return DesktopDrop(group: drop.group, before: next, folder: nil, marker: marker, part: part, actualY: y, mixed: mixed)
    }

    private func dropTarget(_ sender: NSDraggingInfo) -> DesktopDrop? {
        let p = convert(sender.draggingLocation, from: nil)
        if let lockedDrop {
            if hypot(p.x - lockedDrop.point.x, p.y - lockedDrop.point.y) < 7 { return lockedDrop.target }
            cancelDropReveal()
        }
        let types =
            localSource(sender)?.sourceIDs.compactMap { controller?.items[$0]?.folder } ?? incoming?.files.map {
                $0.stamp.folder
            } ?? []
        let mixed = Set(types).count > 1
        return destination(at: p, directories: mixed ? nil : types.first, mixed: mixed)
    }

    private func rawDestination(at point: NSPoint) -> DesktopDrop? {
        guard boardBounds.contains(point), !filtering, quick || controller?.groupsHidden == false else { return nil }
        guard let section = section(at: point) else {
            return .init(
                group: quick
                    ? controller?.panelGroup.flatMap { controller?.organization.group($0)?.ordinary == true ? $0 : nil }
                        ?? DesktopGroup.inbox : DesktopGroup.inbox,
                before: nil, folder: nil, marker: nil)
        }
        let group = section.group.id
        guard section.group.ordinary else { return nil }
        let body = section.body
        if let i = section.index(at: point) {
            let item = section.entries[i]
            let icon = section.icon(i)
            if item.folder && icon.contains(point) {
                return .init(group: group, before: nil, folder: item, marker: icon)
            }
            let after = point.y >= section.rect(i).midY
            let part = section.rows.partIDs[i]
            let index = after ? i + 1 : i
            let next =
                section.entries.indices.contains(index) && section.rows.partIDs[index] == part ? section.entries[index].id : nil
            let y = after ? section.rect(i).maxY : section.rect(i).minY
            let line = NSRect(x: body.minX, y: y - 1, width: body.width, height: 3)
            return .init(group: group, before: next, folder: nil, marker: line, part: part)
        }
        if let d = section.rows.dividers.first(where: { section.line($0.top).contains(point) }) {
            return .init(
                group: group, before: d.part.items.first, folder: nil,
                marker: CGRect(x: body.minX, y: section.line(d.top).maxY - 1, width: body.width, height: 3), part: d.part.id)
        }
        let y = min(body.maxY, body.minY + section.rows.height - section.offset)
        return .init(
            group: group, before: nil, folder: nil, marker: .init(x: body.minX, y: y - 2, width: body.width, height: 3))
    }

    private func localSource(_ sender: NSDraggingInfo) -> DesktopBoard? {
        guard let source = sender.draggingSource as? DesktopBoard, source.controller === controller,
            !source.sourceIDs.isEmpty
        else { return nil }
        return source
    }

    private func droppedURLs(_ sender: NSDraggingInfo) -> [URL]? {
        let pasteboard = sender.draggingPasteboard
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
            !urls.isEmpty, urls.count == pasteboard.pasteboardItems?.count, Set(urls).count == urls.count
        else { return nil }
        return urls
    }

    // Read once per drag. Checking every file again on every mouse move stalls network volumes.
    private func inputs(_ sender: NSDraggingInfo) -> [DesktopFile]? {
        if incoming?.sequence == sender.draggingSequenceNumber { return incoming?.files }
        guard let urls = droppedURLs(sender),
            let files = try? urls.map({ try DesktopFile($0) })
        else { return nil }
        incoming = (sender.draggingSequenceNumber, files)
        return files
    }

    private func cancelDropReveal() {
        revealDropTimer?.invalidate()
        revealDropTimer = nil
        pendingDrop = nil
        lockedDrop = nil
    }

    func scheduleReveal(_ drop: DesktopDrop, at point: CGPoint) {
        guard lockedDrop == nil else { return }
        guard let s = section(at: point), let y = drop.actualY, !s.group.collapsed else {
            cancelDropReveal()
            return
        }
        let visible = s.body.intersection(boardBounds)
        guard y < visible.minY || y > visible.maxY else {
            cancelDropReveal()
            return
        }
        if let pendingDrop, pendingDrop.group == drop.group, pendingDrop.part == drop.part, pendingDrop.before == drop.before {
            return
        }
        cancelDropReveal()
        pendingDrop = drop
        let timer = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.revealDrop() }
        }
        revealDropTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func revealDrop() {
        guard var target = pendingDrop, let y = target.actualY, let p = dragPoint,
            let s = section(at: p), s.group.id == target.group
        else {
            cancelDropReveal()
            return
        }
        cancelDropReveal()
        let old = quick ? panelOffset : s.offset
        if quick { panelOffset += y - boardBounds.midY } else { scrollTo(s, value: s.offset + y - s.body.midY) }
        reload()
        guard let updated = sections.first(where: { $0.group.id == target.group }) else { return }
        let nextY = y + old - (quick ? panelOffset : updated.offset)
        target.actualY = nextY
        target.marker?.origin.y = nextY - 1
        insertion = target.marker
        previousInsertion = nil
        // Scrolling may have exposed a real folder icon beneath the cursor.
        lockedDrop = (p, target)
        needsDisplay = true
    }

    func updateDrop(_ sender: NSDraggingInfo) -> NSDragOperation {
        if localSource(sender) == nil { _ = inputs(sender) }
        let old = insertion
        insertion = nil
        folderTarget = nil
        targetText = nil
        defer {
            if insertion == nil { cancelDropReveal() }
            if old != insertion {
                previousInsertion = old
                animateLayout()
            }
            needsDisplay = true
        }
        guard let owner = controller, !owner.busy, let identity = owner.rootIdentity,
            let drop = dropTarget(sender)
        else { return [] }
        dragPoint = convert(sender.draggingLocation, from: nil)
        startEdgeScroll()
        let group = owner.organization.group(drop.group)?.name ?? "默认分组"
        let source = localSource(sender)
        if let source, drop.folder == nil {
            guard !source.sourceIDs.isEmpty else { return [] }
            insertion = drop.marker
            if let dragPoint { scheduleReveal(drop, at: dragPoint) }
            targetText = source.sourceIDs.count > 1 ? "将 \(source.sourceIDs.count) 项分组到「\(group)」" : "分组到「\(group)」 · 文件位置不变"
            if drop.mixed { targetText = "目录和文件将分别按类型插入" }
            return .generic
        }
        guard owner.writable else { return [] }
        let device = drop.folder?.stamp?.device ?? identity.device
        let mask = sender.draggingSourceOperationMask
        var copy = NSEvent.modifierFlags.contains(.option) || !mask.contains(.move)
        if let source {
            if let folder = drop.folder, source.sourceIDs.contains(folder.id) { return [] }
        } else {
            guard let files = inputs(sender) else {
                targetText = "此项目请使用访达处理"
                return []
            }
            if !copy { copy = files.contains { $0.stamp.device != device } }
            if files.contains(where: { $0.stamp == drop.folder?.stamp || $0.stamp == identity }) { return [] }
        }
        let operation: NSDragOperation = copy ? .copy : .move
        guard mask.contains(operation) else { return [] }
        let verb = copy ? "拷贝到" : "移动到"
        if let folder = drop.folder {
            folderTarget = drop.marker
            targetText = "\(verb)文件夹「\(folder.name)」"
        } else {
            insertion = drop.marker
            if let dragPoint { scheduleReveal(drop, at: dragPoint) }
            targetText = "\(verb)桌面 · \(group)"
        }
        return operation
    }

    func commitDrop(_ sender: NSDraggingInfo) -> Bool {
        let operation = updateDrop(sender)
        defer { clearDrop() }
        guard !operation.isEmpty, let owner = controller,
            let drop = dropTarget(sender)
        else { return false }
        do {
            let files: [DesktopFile]
            if let source = localSource(sender) {
                source.localDrop = true
                files = source.sourceIDs.compactMap { owner.items[$0].flatMap(owner.validated) }
                guard files.count == source.sourceIDs.count else { return false }
                if drop.folder == nil {
                    touch(drop.group)
                    animateLayout()
                    let folders = Set(owner.items.values.filter(\.folder).map(\.id))
                    owner.change {
                        $0.put(source.sourceIDs, in: drop.group, before: drop.before, part: drop.part, folders: folders)
                    }
                    return true
                }
            } else {
                guard let captured = inputs(sender), let urls = droppedURLs(sender),
                    captured.map(\.url) == urls.map(\.standardizedFileURL)
                else { return false }
                try captured.forEach { try $0.verify() }
                files = captured
            }
            return owner.accept(
                files, folder: drop.folder, copy: operation == .copy,
                group: drop.folder == nil ? drop.group : nil, before: drop.before, part: drop.part, fromPanel: quick)
        } catch {
            owner.report(error)
            return false
        }
    }
}
