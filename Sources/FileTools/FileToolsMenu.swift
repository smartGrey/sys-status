import AppKit

enum FileTool: CaseIterable, Sendable {
    case count, clean

    var title: String { self == .count ? "统计文本行数" : "清理 Mac 附加文件" }

    @MainActor func selectionPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = self == .count ? "统计" : "清理"
        panel.message = self == .count ? "选择一个文本文件或项目目录。"
            : "将删除所选目录及其子目录中的 .DS_Store 和 Mac 的 ._ 附加文件。"
        panel.canChooseFiles = self == .count
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.canCreateDirectories = false
        return panel
    }

    struct Message: Sendable {
        enum Content: Sendable {
            case lines(ProjectLineCount)
            case cleanup(MacFileCleanup)
            case failure(String)
        }
        let tool: FileTool
        let target: URL
        let content: Content
    }

    func run(at url: URL) -> Message {
        let content: Message.Content
        do {
            switch self {
            case .count: content = .lines(try ProjectLineCount.count(url))
            case .clean: content = .cleanup(try DirectoryFiles.cleanMacFiles(in: url))
            }
        } catch {
            content = .failure(error.localizedDescription)
        }
        return Message(tool: self, target: url, content: content)
    }
}

@MainActor
final class FileToolsMenu: NSObject, NSWindowDelegate {
    private let select: @MainActor (FileTool, URL?, NSWindow?, NSScreen?) async -> URL?
    private let present: (@MainActor (FileTool.Message) -> Void)?
    private var resultPanel: FileToolResultPanel?
    private let locations = NSMenu(title: FileTool.count.title)
    private var favorites: LineCountFavorites
    private var items: [NSMenuItem] = []
    private var busy = false

    init(favoritesFile: URL,
         select: @escaping @MainActor (FileTool, URL?, NSWindow?, NSScreen?) async -> URL? = { tool, directory, parent, screen in
             let panel = tool.selectionPanel()
             if let directory { panel.directoryURL = directory }
             return await WindowPresentation.shared.select(panel, from: parent, on: screen)
         },
         present: (@MainActor (FileTool.Message) -> Void)? = nil) {
        favorites = LineCountFavorites(file: favoritesFile)
        self.select = select
        self.present = present
    }

    func add(to menu: NSMenu) {
        for tool in FileTool.allCases {
            let item = menu.addItem(withTitle: tool.title, action: nil, keyEquivalent: "")
            item.representedObject = tool
            if tool == .count {
                item.submenu = locations
                refreshLocations(in: locations)
            } else {
                item.target = self
                item.action = #selector(choose(_:))
            }
            items.append(item)
        }
    }

    private func refreshLocations(in menu: NSMenu, retainingTitle: Bool = false, excluding currentID: UUID? = nil) {
        menu.autoenablesItems = false
        menu.showsStateColumn = false
        if retainingTitle {
            while menu.numberOfItems > 1 { menu.removeItem(at: menu.numberOfItems - 1) }
        } else {
            menu.removeAllItems()
        }
        let choose = menu.addItem(withTitle: "选择统计位置", action: #selector(selectCountLocation(_:)), keyEquivalent: "")
        choose.target = self
        let alternatives = favorites.entries.filter { $0.id != currentID }
        guard !alternatives.isEmpty else { return }
        menu.addItem(.separator())
        let titles = LineCountFavorite.menuTitles(for: favorites.entries)
        for entry in alternatives {
            let item = menu.addItem(withTitle: titles[entry.id] ?? entry.url.lastPathComponent,
                                    action: #selector(selectCountLocation(_:)), keyEquivalent: "")
            item.toolTip = entry.url.path
            item.representedObject = entry.id
            item.target = self
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let tool = sender.representedObject as? FileTool else { return }
        run(tool, screen: OperationFeedback.menu.screen)
    }

    @objc private func selectCountLocation(_ sender: NSMenuItem) {
        guard let menu = sender.menu else { return }
        let parent: FileToolResultPanel?
        if menu === locations {
            parent = nil
        } else {
            guard let panel = resultPanel, panel.locationChoices === menu else { return }
            parent = panel
        }
        let screen = parent?.screen ?? OperationFeedback.menu.screen
        if let id = sender.representedObject as? UUID {
            guard let entry = favorites.entries.first(where: { $0.id == id }) else { return }
            run(.count, favorite: entry, screen: screen, parent: parent)
        } else {
            run(.count, from: parent?.target.deletingLastPathComponent(), screen: screen, parent: parent)
        }
    }

    private func setBusy(_ value: Bool) {
        busy = value
        items.forEach { $0.isEnabled = !value }
        resultPanel?.setActionsEnabled(!value)
    }

    private func run(_ tool: FileTool, from directory: URL? = nil, favorite: LineCountFavorite? = nil,
                     screen: NSScreen?, parent: FileToolResultPanel? = nil, refreshing: Bool = false) {
        guard !busy else { return }
        let replacing = tool == .count ? parent : nil
        let item = items.first { $0.representedObject as? FileTool == tool }
        setBusy(true)
        if refreshing { replacing?.setRefreshing(true) }
        Task {
            defer {
                item?.title = tool.title
                if refreshing { replacing?.setRefreshing(false) }
                setBusy(false)
            }
            let url: URL
            var resolved: LineCountFavorite.Resolution?
            if let favorite {
                do {
                    let location = try await Task.detached(priority: .utility) { try favorite.resolve() }.value
                    resolved = location
                    url = location.url
                } catch {
                    show(.init(tool: tool, target: favorite.url, content: .failure(error.localizedDescription)),
                         favoriteID: favorite.id, on: screen, replacing: replacing)
                    return
                }
            } else if refreshing, let replacing {
                url = replacing.target
            } else {
                if parent == nil || tool == .count {
                    // A native menu may still be tracking when its action runs.
                    await withCheckedContinuation { continuation in
                        RunLoop.main.perform(inModes: [.default]) { continuation.resume() }
                    }
                }
                if let replacing, replacing !== resultPanel { return }
                guard let selected = await select(tool, directory, parent, screen) else { return }
                url = selected
            }
            item?.title = tool == .count ? "正在统计文本行数…" : "正在清理 Mac 附加文件…"
            let entries = favorites.entries
            let (message, matched) = await Task.detached(priority: .utility) {
                let message = tool.run(at: url)
                let match = tool == .count && favorite == nil ? LineCountFavorite.match(url, in: entries) : nil
                return (message, match)
            }.value
            let location = resolved ?? matched
            var warning: String?
            if let location, location.needsUpdate {
                do {
                    let updated = try await Task.detached(priority: .utility) {
                        try LineCountFavorite(url: location.url, id: location.original.id)
                    }.value
                    try favorites.refreshBookmark(updated)
                    refreshLocations(in: locations)
                } catch { warning = error.localizedDescription }
            }
            show(message, favoriteID: location?.original.id, warning: warning, on: screen, replacing: replacing, refreshing: refreshing)
        }
    }

    private func show(_ message: FileTool.Message, favoriteID: UUID?, warning: String? = nil, on screen: NSScreen?,
                      replacing: FileToolResultPanel? = nil, refreshing: Bool = false) {
        if let replacing {
            guard replacing === resultPanel else { return }
            if case .failure(let reason) = message.content {
                replacing.showFavoriteError(reason, title: "无法读取所选位置")
                return
            }
        }
        if let present { present(message); return }
        let tool = message.tool, url = message.target
        var currentID = favoriteID
        let previous = resultPanel
        let destination = (replacing?.screen ?? screen).flatMap { NSScreen.screens.contains($0) ? $0 : nil }
        let saved = favorites.entries.first { $0.id == currentID }
        let panel = FileToolResultPanel(message, isFavorite: currentID != nil, screen: destination,
                                       excludedPaths: refreshing ? replacing?.excludedPaths ?? [] : Set(saved?.excludedPaths ?? []), saveSelection: { [weak self] paths in
            guard let self, let currentID else { return }
            try favorites.setExclusions(paths, for: currentID)
        }, toggleFavorite: { [weak self] in
            guard let self else { throw CancellationError() }
            let source = resultPanel
            currentID = try await self.toggleFavorite(at: url, currentID: currentID)
            if let menu = source?.locationChoices { refreshLocations(in: menu, retainingTitle: true, excluding: currentID) }
            return currentID != nil
        }) { [weak self] in
            guard let self, let parent = resultPanel else { return }
            run(tool, from: url.deletingLastPathComponent(), screen: parent.screen, parent: parent)
        }
        panel.onRefresh = { [weak self] source in
            guard let self, source === resultPanel else { return }
            let favorite = favorites.entries.first { $0.id == currentID }
            run(.count, favorite: favorite, screen: source.screen, parent: source, refreshing: true)
        }
        if let menu = panel.locationChoices { refreshLocations(in: menu, retainingTitle: true, excluding: currentID) }
        if let replacing {
            if refreshing { panel.restoreDisclosures(from: replacing) }
            panel.inheritLayout(from: replacing)
        }
        if let warning { panel.showFavoriteError(warning) }
        resultPanel = panel
        panel.delegate = self
        WindowPresentation.shared.show(panel, centeredOn: replacing == nil ? destination ?? .main : nil)
        previous?.close()
        if case .lines(let count) = message.content, let repository = count.repositoryRoot {
            panel.loadTrend(in: repository)
        }
    }

    private func toggleFavorite(at url: URL, currentID: UUID?) async throws -> UUID? {
        guard !busy else { throw FileToolError("请稍后重试。") }
        setBusy(true)
        defer { setBusy(false) }
        let nextID: UUID?
        if let currentID {
            try favorites.remove(currentID)
            nextID = nil
        } else {
            let sourcePanel = resultPanel
            var entry = try await Task.detached(priority: .utility) { try LineCountFavorite(url: url) }.value
            entry.setExclusions(sourcePanel?.excludedPaths ?? [])
            try favorites.store(entry)
            nextID = entry.id
        }
        refreshLocations(in: locations)
        return nextID
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? FileToolResultPanel else { return }
        panel.cancelTrend()
        if panel === resultPanel { resultPanel = nil }
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        (notification.object as? FileToolResultPanel)?.hasManualSize = true
    }
}
