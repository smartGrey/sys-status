import AppKit
import Combine
import Darwin
import OSLog

@MainActor
final class DesktopAssistantController: NSObject {
    static let log = Logger(subsystem: "com.smartgrey.netrate", category: "DesktopAssistant")
    let store: DesktopStore
    let root: URL
    let operations: DesktopFileOperations
    @Published private(set) var settings = DesktopSettings()
    private(set) var items: [String: DesktopItem] = [:]
    private(set) var volumes: [String] = []
    private(set) var rootIdentity: DesktopStamp?
    var organization: DesktopOrganization { settings.organization }
    var didUpdate: ((Bool) -> Void)?
    var keepPanelOpen: (() -> Void)?
    var hidePanel: (() -> Void)?
    var openPanel: (() -> Void)?
    var history: [(DesktopOrganization, [DesktopChange])] = []
    var busy = false {
        didSet {
            surface?.board.refreshTrashControls()
            quickBoard?.refreshTrashControls()
        }
    }
    @Published var protected = false
    var revealed = false
    var filtering: String?
    var panelGroup: String?
    var groupsHidden = false
    var displayChange: Task<Void, Never>?
    @Published var preferencesTab = 0
    var wallpaperSession = UUID()
    var unseen = Set<String>()
    var finderWindow: NSWindow?
    lazy var wallpapers = DesktopWallpaperStore(
        directory: store.url.deletingLastPathComponent().appending(path: "DesktopWallpapers"))
    lazy var finder = FinderDesktopLayout(directory: store.url.deletingLastPathComponent())
    var quick: StatusPanelWindow?
    var quickBoard: DesktopBoard?
    var surface: DesktopWindow?
    let hoverPreview = DesktopHoverPreview()
    var preview: DesktopPreview?
    var settingsWindow: NSWindow?
    var keyRecorder: DesktopKeyRecorder?
    let panelHotKey = SystemHotKey()
    let revealHotKey = SystemHotKey()
    let menuTracking = PanelMenuTracking()
    var shortcutConflict: ((ShortcutBinding) -> Bool)?
    var awake = false
    private var watcher: DispatchSourceFileSystemObject?
    private var scheduled: Task<Void, Never>?
    private var refreshTimer: Timer?
    private var epoch = UUID()
    private var request = 0
    private var pending: DesktopIndex?
    private var reportedFailure = false
    private var initialError: Error?
    private let capture: Bool
    var desktopVisible: Bool { !groupsHidden && !revealed && (!capture || surface?.isVisible == true) }

    lazy var menuItem: StatusMenuToggleItem = {
        let item = StatusMenuToggleItem.make(title: "桌面助手", action: #selector(toggle))
        item.target = self
        return item
    }()

    let report: @MainActor (Error) -> Void

    init(url: URL, root: URL = .desktopDirectory, presentDesktop: Bool = true, operations: DesktopFileOperations? = nil,
         report: @escaping @MainActor (Error) -> Void) {
        self.report = report
        store = .init(url: url)
        self.operations = operations ?? .init(
            journal: url.deletingLastPathComponent().appendingPathComponent("desktop-operation.json"), desktopRoot: root)
        self.root = root
        capture = presentDesktop
        super.init()
        panelHotKey.onPress = { [weak self] in self?.openPanel?() }
        revealHotKey.onPress = { [weak self] in self?.toggleReveal() }
    }

    func restore() {
        do {
            settings = try store.load()
            initialError = nil
        } catch { initialError = error }
        reflectState()
    }

    private func reflectState() {
        menuItem.state = settings.enabled ? .on : .off
        menuItem.refreshRow()
        didUpdate?(settings.enabled)
    }

    @objc private func toggle() {
        menuItem.afterClosingMenu { [weak self] in
            guard let self else { return }
            if initialError != nil {
                restore()
                if let initialError {
                    let alert = NSAlert(error: initialError)
                    alert.messageText = "桌面助手配置无法读取"
                    alert.informativeText = "可恢复上次保存的备份。当前文件会单独保留。"
                    alert.addButton(withTitle: "取消")
                    if (try? store.read(store.backup)) != nil { alert.addButton(withTitle: "恢复备份") }
                    guard WindowPresentation.shared.run(alert) == .alertSecondButtonReturn else { return }
                    do {
                        var restored = try store.read(store.backup)
                        restored.enabled = false
                        try FileManager.default.copyItem(at: store.url, to: store.url.appendingPathExtension(UUID().uuidString))
                        try AppDataFile.write(restored, to: store.url)
                        restore()
                    } catch {
                        report(error)
                        return
                    }
                }
            }
            setEnabled(!settings.enabled)
        }
    }

    func setEnabled(_ on: Bool) {
        guard !busy else {
            feedback("文件操作进行中，请稍后再试")
            return
        }
        guard settings.enabled != on, initialError == nil else { return }
        var next = settings
        next.enabled = on
        if persist(next) {
            reflectState()
            if on && awake { start() }
            if !on {
                stop()
                revealed = false
                history.removeAll()
            }
        } else if !on {
            // Always let the user remove the overlay, even if preferences cannot be written.
            stop()
            settings.enabled = false
            reflectState()
        }
    }

    func setAwake(_ value: Bool) {
        guard awake != value else { return }
        awake = value
        if value && settings.enabled { start() }
        if !value { suspend() }
    }

    private func start() {
        guard awake, settings.enabled else { return }
        registerShortcuts()
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification,
        ] {
            center.addObserver(self, selector: #selector(volumesChanged), name: name, object: nil)
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
        if !busy { checkJournal() }
    }

    private func suspend() {
        hoverPreview.reset()
        displayChange?.cancel()
        deferredScreenUpdate = false
        wallpaperSession = UUID()
        surface?.board.cancelTransient()
        finderWindow?.close()
        epoch = UUID()
        scheduled?.cancel()
        watcher?.cancel()
        watcher = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        pending = nil
        panelHotKey.unregister()
        revealHotKey.unregister()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        surface?.orderOut(nil)
        surface = nil
        preview?.closePreview()
    }

    func stop() {
        suspend()
        hidePanel?()
        keyRecorder?.cancel()
        settingsWindow?.orderOut(nil)
        items.removeAll()
        rootIdentity = nil
        volumes = []
        filtering = nil
        groupsHidden = false
        panelGroup = nil
        unseen.removeAll()
    }

    @objc private func volumesChanged() { refresh() }

    private func observe() {
        guard watcher == nil else { return }
        let fd = open(root.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .attrib, .revoke], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, let watcher else { return }
            if !watcher.data.intersection([.delete, .rename, .revoke]).isEmpty {
                watcher.cancel()
                self.watcher = nil
            }
            refresh(delay: true)
        }
        source.setCancelHandler { close(fd) }
        watcher = source
        source.resume()
    }

    func invalidateRead() {
        scheduled?.cancel()
        request += 1
        pending = nil
    }

    func refresh(delay: Bool = false) {
        guard settings.enabled, awake, !busy else { return }
        observe()
        request += 1
        let (token, generation, folder, disks, includeInternal) = (
            epoch, request, root, settings.showDisks, settings.internalDisks
        )
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            if delay { try? await Task.sleep(for: .milliseconds(140)) }
            guard !Task.isCancelled else { return }
            do {
                let index = try await Task.detached(priority: .utility) {
                    try DesktopIndex.read(folder, mounts: disks, internalDisks: includeInternal)
                }.value
                guard let self, token == epoch, generation == request, !busy else { return }
                receive(index)
            } catch {
                guard let self, token == epoch, generation == request, !busy else { return }
                readFailed(error)
            }
        }
    }

    func readFailed(_ error: Error) {
        rootIdentity = nil
        pending = nil
        surface?.orderOut(nil)
        surface = nil
        items.removeAll()
        volumes.removeAll()
        quickBoard?.reload()
        if !reportedFailure {
            reportedFailure = true
            report(error)
        }
    }

    private var interacting: Bool {
        menuTracking.isActive || surface?.board.interacting == true || quickBoard?.interacting == true
    }

    func receive(_ index: DesktopIndex) {
        if rootIdentity != nil, interacting {
            pending = index
            return
        }
        apply(index)
    }

    func flush(force: Bool = false) {
        defer { surface?.board.resumeFollowing() }
        guard !busy, let pending, !interacting else { return }
        apply(pending)
    }

    func apply(_ index: DesktopIndex, organization preferred: DesktopOrganization? = nil, imported: [String] = []) {
        pending = nil
        let arrived =
            rootIdentity == index.identity
            ? index.entries.filter { items[$0.id] == nil && (settings.showHidden || !$0.hidden) }.map(\.id) : []
        reportedFailure = false
        rootIdentity = index.identity
        let indexed = Dictionary((index.entries + index.volumes).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var next = settings
        next.organization = preferred ?? organization
        next.index(index.entries)
        let changed = next != settings || indexed != items || volumes != index.volumes.map(\.id)
        items = indexed
        volumes = index.volumes.map(\.id)
        if next != settings, !persist(next) {
            // Keep a complete view in memory. Never treat an inaccessible item as a deletion.
            settings = next
        }
        if changed {
            unseen.formUnion(arrived)
            unseen = unseen.filter { id in indexed[id].map { !$0.hidden || settings.showHidden } ?? false }
            redraw()
            let visibleImports = imported.filter { key in indexed[key].map { !$0.hidden || settings.showHidden } ?? false }
            surface?.board.noteArrivals(arrived, imported: visibleImports)
        } else {
            surface?.board.expireRecent()
            quickBoard?.expireRecent()
        }
        if surface == nil { showDesktop() }
    }

    @discardableResult func persist(_ next: DesktopSettings) -> Bool {
        do {
            try store.save(next)
            settings = next
            return true
        } catch {
            report(error)
            return false
        }
    }

    func record(_ old: DesktopOrganization, changes: [DesktopChange] = []) {
        history.append((old, changes))
        if history.count > 40 { history.removeFirst() }
    }

    func change(_ edit: (inout DesktopOrganization) -> Void) {
        guard !busy, settings.enabled else { return }
        var next = settings
        let before = organization
        edit(&next.organization)
        guard before != next.organization, persist(next) else { return }
        record(before)
        redraw()
    }

    func redraw() {
        if let filtering, !organization.tags.contains(where: { $0.id == filtering }) { self.filtering = nil }
        if let panelGroup, organization.group(panelGroup) == nil || (panelGroup == DesktopGroup.disks && !settings.showDisks) {
            self.panelGroup = nil
        }
        surface?.updateScale()
        surface?.updateMaterial()
        surface?.board.reload()
        quickBoard?.reload()
    }

    @Published private var materialPreview: DesktopStyle?
    var displayStyle: DesktopStyle { materialPreview ?? settings.style }

    func previewMaterial(_ key: WritableKeyPath<DesktopStyle, Double>, value: Double) {
        var style = settings.style
        style[keyPath: key] = value
        materialPreview = style
        surface?.updateMaterial()
    }

    func commitMaterial() {
        guard let preview = materialPreview else { return }
        materialPreview = nil
        changeStyle {
            $0.density = preview.density
            $0.blur = preview.blur
            $0.brightness = preview.brightness
        }
        surface?.updateMaterial()
    }

    @discardableResult func changeStyle(_ edit: (inout DesktopStyle) -> Void) -> Bool {
        var next = settings
        edit(&next.style)
        guard next != settings else { return true }
        guard persist(next) else { return false }
        redraw()
        return true
    }

    private var deferredScreenUpdate = false

    func finishMarquee() {
        guard deferredScreenUpdate else { return }
        deferredScreenUpdate = false
        updateScreen()
    }

    func screensChanged(spaceChanged: Bool = false) {
        guard settings.enabled, awake else { return }
        surface?.board.wallpaper.reset()
        Self.log.notice("Display configuration changed, screens=\(NSScreen.screens.count)")
        displayChange?.cancel()
        deferredScreenUpdate = false
        if quickBoard?.marqueeSession != nil { quickBoard?.resetPointer() }
        if let surface, surface.board.marqueeSession != nil {
            if !spaceChanged, let screen = DesktopDisplay.target(settings.display), surface.sameDisplayGeometry(screen) {
                // Menu bar and Dock animations can change visibleFrame mid-drag.
                deferredScreenUpdate = true
                return
            }
            surface.board.resetPointer()
        }
        displayChange = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(130))
            guard !Task.isCancelled else { return }
            self?.updateScreen()
        }
    }

    func updateScreen() {
        guard capture, awake, settings.enabled else { return }
        guard let screen = DesktopDisplay.target(settings.display) else {
            surface?.board.cancelTransient()
            surface?.orderOut(nil)
            return
        }
        if let surface {
            if surface.board.marqueeSession != nil, surface.sameDisplayGeometry(screen) {
                deferredScreenUpdate = true
                return
            }
            surface.configure(screen)
            if !revealed && !surface.isVisible {
                surface.orderFrontRegardless()
                surface.board.reload()
            }
        } else {
            showDesktop()
        }
    }

    func toggleReveal() {
        hoverPreview.cancel()
        revealed.toggle()
        if revealed {
            surface?.board.endEditing(commit: false)
            surface?.orderOut(nil)
            flush(force: true)
            feedback("已显示原生桌面，点击“助手”返回")
        } else {
            showDesktop()
        }
        quickBoard?.reload()
    }

    private func showDesktop() {
        guard capture, awake, settings.enabled, !revealed, rootIdentity != nil,
            let screen = DesktopDisplay.target(settings.display)
        else { return }
        if surface == nil { surface = DesktopWindow(owner: self, screen: screen) }
        surface?.configure(screen)
        surface?.orderFrontRegardless()
        surface?.board.reload()
    }

    func feedback(_ message: String) { OperationFeedback.menu.show(message) }
    static func presentError(_ error: Error) {
        DispatchQueue.main.async {
            let alert = NSAlert(error: error)
            WindowPresentation.shared.alert(alert)
        }
    }

    func checkJournal() {
        do {
            guard let entry = try operations.pending() else {
                protected = false
                return
            }
            protected = true
            let alert = NSAlert()
            alert.messageText = "请核对未完成的“\(entry.action)”操作"
            alert.informativeText = "以下为涉及的位置。助手不会自动重试或删除任何项目。\n\n" + entry.locations.map(\.path).joined(separator: "\n")
            if let completed = entry.completed, let remaining = entry.remaining {
                alert.informativeText =
                    "已完成 \(completed.count) 项。请核对其余 \(remaining.count) 项，助手不会自动重试。\n\n"
                    + remaining.map(\.path).joined(separator: "\n")
            }
            alert.addButton(withTitle: "在访达中检查")
            alert.addButton(withTitle: "已核对，恢复操作")
            alert.addButton(withTitle: "稍后")
            switch WindowPresentation.shared.run(alert) {
            case .alertFirstButtonReturn:
                NSWorkspace.shared.activateFileViewerSelecting(
                    entry.locations.filter { FileManager.default.fileExists(atPath: $0.path) })
            case .alertSecondButtonReturn:
                try operations.finish()
                protected = false
            default: break
            }
        } catch {
            protected = true
            report(error)
        }
    }
}
