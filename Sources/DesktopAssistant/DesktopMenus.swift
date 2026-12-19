import AppKit

@MainActor
private final class DesktopAction: NSMenuItem {
    private let actionBody: () -> Void
    init(_ title: String, _ handler: @escaping () -> Void) {
        actionBody = handler
        super.init(title: title, action: #selector(performAction), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func performAction() { actionBody() }
}

@MainActor
extension NSMenu {
    @discardableResult
    fileprivate func command(_ title: String, checked: Bool = false, _ handler: @escaping () -> Void) -> NSMenuItem {
        let item = DesktopAction(title, handler)
        item.state = checked ? .on : .off
        addItem(item)
        return item
    }
    fileprivate func submenu(_ title: String, _ menu: NSMenu) {
        let item = addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.submenu = menu
    }
}

extension DesktopBoard {
    func present(_ menu: NSMenu, at p: NSPoint) {
        guard let owner = controller else { return }
        owner.hoverPreview.cancel()
        if quick { owner.keepPanelOpen?() }
        owner.menuTracking.track(menu) { menu.popUp(positioning: nil, at: p, in: self) }
        if let s = section(at: p) {
            touch(s.group.id)
            if s.index(at: p) != nil { touchGroups(containing: selected.map(\.id)) }
        }
        owner.flush()
        resumeFollowing()
        refreshSelectionPreview()
    }

    func open(_ items: [DesktopItem], using app: URL? = nil) {
        guard let owner = controller else { return }
        let urls = items.compactMap { $0.volume ? $0.url : owner.validated($0)?.url }
        guard !urls.isEmpty, urls.count == items.count else { return }
        if let app {
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            for url in urls where !NSWorkspace.shared.open(url) { owner.feedback("无法打开“\(url.lastPathComponent)”") }
        }
    }

    func copyFiles(_ files: [DesktopItem], paths: Bool) {
        guard let owner = controller else { return }
        let urls = files.compactMap { owner.validated($0)?.url }
        guard !urls.isEmpty, urls.count == files.count else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if paths {
            pasteboard.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
        } else {
            pasteboard.writeObjects(urls.map { $0 as NSURL })
        }
    }

    func tagMenu(_ owner: DesktopAssistantController, ids: [String]) -> NSMenu {
        let menu = NSMenu()
        for tag in owner.organization.tags {
            let count = ids.filter { owner.organization.labels[$0]?.contains(tag.id) == true }.count
            let item = menu.command(tag.name, checked: count == ids.count) { owner.setTag(tag.id, on: ids) }
            if count > 0 && count < ids.count { item.state = .mixed }
            item.image = owner.settings.tagStyle.swatch(tag.color)
            if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
        }
        if !owner.organization.tags.isEmpty { menu.addItem(.separator()) }
        menu.command("新建标签") { owner.editTag(assign: ids) }
        menu.command("管理标签") { owner.showSettings() }
        return menu
    }

    private func fileMenu(_ owner: DesktopAssistantController, files: [DesktopItem]) -> NSMenu {
        let menu = NSMenu()
        menu.command("打开") { self.open(files) }
        guard !files.contains(where: \.volume), let first = files.first else { return menu }
        if files.count == 1 {
            let choices = NSMenu()
            let ws = NSWorkspace.shared
            let primary = ws.urlForApplication(toOpen: first.url)?.standardizedFileURL
            var seen = Set<URL>()
            func addApp(_ url: URL, primary: Bool) {
                guard seen.insert(url.standardizedFileURL).inserted else { return }
                let item = choices.command(url.deletingPathExtension().lastPathComponent + (primary ? "（默认）" : "")) {
                    self.open(files, using: url)
                }
                let icon = ws.icon(forFile: url.path)
                icon.size = .init(width: 16, height: 16)
                item.image = icon
            }
            if let primary { addApp(primary, primary: true) }
            for app in ws.urlsForApplications(toOpen: first.url) where app.standardizedFileURL != primary {
                if primary != nil && choices.items.count == 1 { choices.addItem(.separator()) }
                addApp(app, primary: false)
            }
            if !choices.items.isEmpty { menu.submenu("打开方式", choices) }
        }
        menu.addItem(.separator())
        menu.submenu("标签", tagMenu(owner, ids: files.map(\.id)))
        menu.addItem(.separator())
        menu.command("拷贝") { self.copyFiles(files, paths: false) }
        menu.command("创建副本") { owner.duplicate(files) }
        menu.command("复制绝对路径") { self.copyFiles(files, paths: true) }
        if files.count == 1 { menu.command("重命名") { DispatchQueue.main.async { self.editFile(first) } } }
        menu.addItem(.separator())
        menu.command("移到废纸篓") { owner.trash(files, from: self) }
        menu.command("彻底删除") { owner.confirmErasure(files, from: self) }
        return menu
    }

    func groupMenu(_ group: DesktopGroup, at point: NSPoint) {
        guard let owner = controller, group.ordinary else { return }
        let menu = NSMenu()
        menu.command("目录优先", checked: group.directoriesFirst) {
            owner.change { $0.edit(group.id) { $0.directoriesFirst.toggle() } }
        }
        if !group.permanent {
            menu.addItem(.separator())
            menu.command("移除分组") { owner.change { $0.remove(group.id) } }
        }
        present(menu, at: point)
    }

    private func backgroundMenu(_ owner: DesktopAssistantController) -> NSMenu {
        let menu = NSMenu()
        if owner.groupsHidden {
            menu.command("显示所有分组") {
                owner.groupsHidden = false
                owner.redraw()
            }
            menu.command("更换背景") { owner.chooseWallpaper() }
            return menu
        }
        menu.command("新建分组") { owner.createGroup(with: []) }
        menu.command("新建文件夹") { owner.createFolder() }
        menu.addItem(.separator())
        menu.command("更换背景") { owner.chooseWallpaper() }
        menu.command("隐藏所有分组") {
            owner.groupsHidden = true
            owner.redraw()
        }
        menu.addItem(.separator())
        let filters = NSMenu()
        filters.command("全部项目", checked: owner.filtering == nil) {
            owner.filtering = nil
            owner.redraw()
        }
        for tag in owner.organization.tags {
            let item = filters.command(tag.name, checked: owner.filtering == tag.id) {
                owner.filtering = tag.id
                owner.redraw()
            }
            item.image = owner.settings.tagStyle.swatch(tag.color)
            if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
        }
        menu.submenu("按标签筛选", filters)
        menu.addItem(.separator())
        menu.command("整理原生桌面") { owner.previewFinder(restore: false) }
        if owner.finder.hasBackup { menu.command("恢复上次原生布局") { owner.previewFinder(restore: true) } }
        return menu
    }

    func contextMenu(_ event: NSEvent) {
        guard let owner = controller else { return }
        guard window?.makeFirstResponder(self) != false else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let section = section(at: point) {
            if let index = section.index(at: point) {
                let id = section.entries[index].id
                if !selection.contains(id) { selection = [id] }
                setFocus(DesktopRow(section: section, index: index))
                needsDisplay = true
                present(fileMenu(owner, files: selected), at: point)
                return
            }
            if section.body.contains(point), section.rows.dividers.contains(where: { section.line($0.top).contains(point) }) {
                return
            }
            if section.title.contains(point), !quick {
                groupMenu(section.group, at: point)
                return
            }
        }
        clearSelection()
        needsDisplay = true
        if !quick { present(backgroundMenu(owner), at: point) }
    }
}
