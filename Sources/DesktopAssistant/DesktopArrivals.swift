import AppKit

extension DesktopBoard {
    func unread(_ group: DesktopGroup) -> Set<String> {
        group.ordinary && !unseen.isEmpty ? unseen.intersection(group.items) : []
    }

    // Imports are explicit destinations, even if a panel has already marked the file as seen.
    func noteArrivals(_ ids: [String], imported: [String] = []) {
        guard !quick, !ids.isEmpty || !imported.isEmpty else { return }
        let added = Set(ids)
        for section in sections where section.group.ordinary {
            let id = section.group.id
            let members = Set(section.group.items)
            let incoming = added.intersection(members)
            if let target = imported.last(where: { members.contains($0) }) {
                importTargets[id] = target
            } else {
                guard !incoming.isEmpty else { continue }
                if !filtering && section.atBottom { flash(incoming) }
                guard !unread(section.group).isDisjoint(with: incoming) else { continue }
            }
            awaitingFollow.insert(id)
            followIfIdle(id, now: ProcessInfo.processInfo.systemUptime)
        }
    }

    func revealPanelImport(_ ids: [String], group: String) {
        guard quick, !filtering, !interacting, window?.isVisible == true,
            let s = sections.first(where: { $0.group.id == group }), !s.group.collapsed,
            let target = ids.last, let index = s.entries.firstIndex(where: { $0.id == target }) else { return }
        let rect = s.rect(index)
        if !boardBounds.contains(rect) {
            panelOffset += rect.midY - boardBounds.midY
            reload()
        }
        flash([target])
    }

    func touchGroups(containing files: [String]) {
        guard !files.isEmpty, let owner = controller else { return }
        let keys = Set(files)
        for group in owner.organization.groups where group.ordinary && !keys.isDisjoint(with: group.items) {
            touch(group.id)
        }
    }

    func touch(_ id: String) {
        guard controller?.organization.group(id)?.ordinary == true else { return }
        if quick {
            controller?.surface?.board.touch(id)
            return
        }
        lastInteraction[id] = ProcessInfo.processInfo.systemUptime
        followTimers.removeValue(forKey: id)?.invalidate()
        resumeFollowing()
    }

    private func canFollow(_ section: DesktopSection) -> Bool {
        guard let owner = controller, !quick, owner.desktopVisible, !filtering, !section.group.collapsed,
            !interacting, !owner.menuTracking.isActive, owner.quickBoard?.interacting != true,
            owner.quickBoard?.filtering != true,
            let target = importTargets[section.group.id] ?? newest(in: section.group)
        else { return false }
        return section.entries.contains { $0.id == target }
    }
    private func newest(in group: DesktopGroup) -> String? {
        let ids = unread(group)
        let times = controller?.settings.arrivals ?? [:]
        return group.items.filter(ids.contains).reversed().max { (times[$0] ?? .distantPast) < (times[$1] ?? .distantPast) }
    }

    private func remaining(_ section: DesktopSection, now: TimeInterval) -> TimeInterval {
        let id = section.group.id
        guard !section.atBottom, importTargets[id] == nil, let action = lastInteraction[id] else { return 0 }
        return max(0, 10 - (now - action))
    }

    func resumeFollowing() {
        guard !quick else { return }
        for id in awaitingFollow {
            let group = controller?.organization.group(id)
            if let target = importTargets[id], group?.items.contains(target) != true { importTargets[id] = nil }
            guard let group, importTargets[id] != nil || !unread(group).isEmpty else {
                awaitingFollow.remove(id)
                followTimers.removeValue(forKey: id)?.invalidate()
                continue
            }
            guard let section = sections.first(where: { $0.group.id == id }), followTimers[id] == nil, canFollow(section) else { continue }
            let delay = max(0.01, remaining(section, now: ProcessInfo.processInfo.systemUptime))
            followTimers[id] = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.followIfIdle(id, now: ProcessInfo.processInfo.systemUptime) }
            }
        }
    }
    func followIfIdle(_ id: String, now: TimeInterval) {
        followTimers.removeValue(forKey: id)?.invalidate()
        guard awaitingFollow.contains(id),
            let section = sections.first(where: { $0.group.id == id }), canFollow(section), remaining(section, now: now) == 0
        else {
            resumeFollowing()
            return
        }
        revealNew(id, automatic: true)
    }
    func revealNew(_ id: String = DesktopGroup.inbox, automatic: Bool = false) {
        guard let owner = controller, let group = owner.organization.group(id), let target = importTargets[id] ?? newest(in: group) else { return }
        let direct = importTargets.removeValue(forKey: id) != nil
        awaitingFollow.remove(id)
        followTimers.removeValue(forKey: id)?.invalidate()
        let ids: Set<String> = direct ? [target] : unread(group)
        if !automatic {
            if filtering {
                owner.filtering = nil
                finishSearch()
            }
            if quick { owner.panelGroup = id }
            owner.change {
                $0.edit(id) { g in
                    if !quick { g.collapsed = false }
                    if let i = g.parts.firstIndex(where: { $0.items.contains(target) }) { g.parts[i].folded = false }
                }
            }
            reload()
        }
        guard let s = sections.first(where: { $0.group.id == id }), let i = s.entries.firstIndex(where: { $0.id == target })
        else { return }
        if quick {
            panelOffset += s.rect(i).midY - boardBounds.midY
        } else {
            if !s.body.contains(s.rect(i)) {
                let end = s.rows.tops[i] + DesktopLayout.row - s.body.height
                scrollTo(s, value: s.rect(i).minY < s.body.minY ? s.rows.tops[i] : end)
            }
            if !automatic || direct { horizontal += min(0, s.frame.minX - boardBounds.minX) + max(0, s.frame.maxX - boardBounds.maxX) }
        }
        flash(ids)
        reload()
    }
}
