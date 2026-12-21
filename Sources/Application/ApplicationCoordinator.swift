import AppKit

@MainActor
final class ApplicationCoordinator: NSObject, NSApplicationDelegate {
    private(set) lazy var statusEntry = StatusEntry()
    let stopwatch: StopwatchController
    private let preferences: StatusPreferences
    let systemStatus: SystemStatusController
    private let prompts: PromptController
    private let desktop: DesktopAssistantController
    private let hearing: HearingController
    private let networkPanel = NetworkPanel()
    private var panels: [StatusEntry.Region: StatusPanelShell] = [:]
    private lazy var hover = StatusHover(resolve: { [weak self] point in
        self?.statusEntry.hoverSample(at: point) ?? .outside
    }, present: { [weak self] hit in
        self?.panels[hit.module]?.presentPreview(hit)
    })
    private var localPointer: Any?
    private var globalPointer: Any?
    private var samplingActive = false
    private var networkActive = false
    private let probes: ProbeController
    private let login = LoginItemMenu()
    private let systemSleep = SystemSleepMenu()
    private let volumeKeys: VolumeKeyMenu
    private let audioDevices = DefaultAudioDevices()
    private var audioRouteObserver: UUID?
    private lazy var toast = OperationToast()
    private lazy var audioFeedback = AudioRouteFeedback { [weak self] change in
        guard let self else { return }
        if change.output != nil { volumeKeys.refreshForFeedback() }
        toast.showAudio { [weak self] in
            change.rows { self?.volumeKeys.feedbackState(for: $0) ?? .unavailable }
        }
    }
    private let localUpdates: LocalUpdateMenu
    private let fileTools: FileToolsMenu
    private var latestSpeed: Speed?
    private var connectivity = ConnectivityState()
    private var isTerminating = false

    private lazy var sampler = NetworkSampler(sampled: { [weak self] speed in self?.display(speed) },
                                             networkChanged: { [weak self] in
                                                 self?.probes.monitor.networkDidChange()
                                                 self?.networkPanel.networkChanged()
                                             })

    init(dataDirectory: URL = AppDataFile.directory, defaults: UserDefaults = .standard) {
        localUpdates = LocalUpdateMenu(historyFile: AppDataFile.recentUpdates.url(in: dataDirectory))
        fileTools = FileToolsMenu(favoritesFile: AppDataFile.lineCountFavorites.url(in: dataDirectory))
        prompts = PromptController(url: AppDataFile.prompts.url(in: dataDirectory))
        desktop = DesktopAssistantController(url: AppDataFile.desktop.url(in: dataDirectory),
                                             report: DesktopAssistantController.presentError)
        preferences = StatusPreferences(url: AppDataFile.preferences.url(in: dataDirectory))
        systemStatus = SystemStatusController(url: AppDataFile.systemStatus.url(in: dataDirectory), audioDevices: audioDevices)
        probes = ProbeController(store: ProbeConfigurationStore(url: AppDataFile.probes.url(in: dataDirectory), defaults: defaults))
        volumeKeys = VolumeKeyMenu(store: VolumeKeyStore(url: AppDataFile.volumeKeys.url(in: dataDirectory), defaults: defaults))
        stopwatch = StopwatchController(store: StopwatchStore(url: AppDataFile.stopwatch.url(in: dataDirectory)))
        hearing = HearingController(store: HearingStore(url: AppDataFile.hearing.url(in: dataDirectory)))
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        OperationFeedback.deliver = { [weak self] message, screen in self?.toast.show(message, on: screen) }
        probes.load()
        probes.didUpdate = { [weak self] in
            guard let self else { return }
            self.syncSpeedSampling()
            self.connectivity = self.probes.state
            self.networkPanel.update(self.connectivity)
            self.display(self.latestSpeed)
        }
        let entry = statusEntry
        networkPanel.setTooltip = { [weak entry] in entry?.item.button?.toolTip = entry?.enabledModules == [.network] ? $0 : nil }
        networkPanel.readTimeline = { [weak probes] in probes?.monitor.timeline ?? ProbeTimeline() }
        networkPanel.probeNow = { [weak probes] in _ = probes?.monitor.probeNow() }
        probes.monitor.timingDidChange = { [weak self] in self?.networkPanel.refreshTiming() }
        connectPanels(to: entry)
        networkPanel.keepOpen = { [weak self] in self?.panels[.network]?.keepPreviewOpen() }
        networkPanel.bandwidthBusyChanged = { [weak probes] busy in probes?.monitor.setBandwidthTesting(busy) }
        connectShortcuts()
        let menu = NSMenu()
        menu.autoenablesItems = false
        entry.onMainMenuVisibilityChanged = { [weak self] open in
            guard let self else { return }
            if open { hover.cancel() }
            panels.values.forEach { $0.setMenuOpen(open) }
            if open {
                systemSleep.refresh()
                login.refresh()
            }
        }
        let switches: [StatusModule: NSMenuItem] = [.network: probes.menuItem, .hearing: hearing.menuItem,
                                                    .stopwatch: stopwatch.menuItem, .system: systemStatus.menuItem,
                                                    .desktop: desktop.menuItem, .prompts: prompts.menuItem]
        for module in preferences.order { if let item = switches[module] { menu.addItem(item) } }
        menu.addItem(.separator())
        menu.addItem(systemSleep.item)
        menu.addItem(volumeKeys.item)
        menu.addItem(.separator())
        fileTools.add(to: menu)
        menu.addItem(.separator())
        menu.addItem(login.item)
        menu.addItem(localUpdates.item)
        let settings = menu.addItem(withTitle: "偏好设置", action: #selector(StatusPreferences.show), keyEquivalent: ",")
        settings.target = preferences
        preferences.didChange = { [weak entry, weak menu] order in
            entry?.applyOrder(order)
            guard let menu else { return }
            for (index, module) in order.enumerated() {
                guard let item = switches[module], menu.index(of: item) != index else { continue }
                menu.removeItem(item)
                menu.insertItem(item, at: index)
            }
        }
        entry.onModulesChanged = { [weak preferences, weak entry] in
            preferences?.enabled = Set(entry?.enabledModules ?? [])
        }
        preferences.networkDisplayChanged = { [weak networkPanel] in networkPanel?.displaySettings = $0 }
        networkPanel.saveDisplaySettings = { [weak preferences] in preferences?.setNetworkDisplay($0) ?? false }
        preferences.restore()
        networkPanel.showAllSites = preferences.showAllSites
        networkPanel.setShowAllSites = { [weak preferences] in preferences?.setShowAllSites($0) ?? false }
        networkPanel.configure = { [weak probes] in probes?.configureSites(on: $0) }
        networkPanel.withSiteMenu = { [weak probes] id, present in
            probes?.withSiteMenu(id: id, present: present)
        }
        let quit = menu.addItem(withTitle: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        entry.installMenu(menu)
        stopwatch.restore(afterUpdate: UpdateWorkspace.launchedUpdate(in: CommandLine.arguments))
        hearing.restore()
        systemStatus.restore()
        desktop.restore()
        prompts.restore()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(systemWillPowerOff), name: NSWorkspace.willPowerOffNotification, object: nil)
        center.addObserver(self, selector: #selector(startSampling), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(spaceChanged),
                           name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        volumeKeys.restore()
        volumeKeys.feedbackStateChanged = { [weak self] in self?.toast.updateAudio() }
        preferences.audioRouteFeedbackChanged = { [weak self] enabled in self?.setAudioFeedback(enabled) }
        setAudioFeedback(preferences.audioRouteFeedback)
        startSampling()
        display(nil)
    }

    private func setAudioFeedback(_ enabled: Bool) {
        audioFeedback.setEnabled(enabled)
        if enabled, audioRouteObserver == nil {
            audioRouteObserver = audioDevices.observe { [weak self] routes in self?.audioFeedback.receive(routes) }
        } else if !enabled, let audioRouteObserver {
            audioDevices.remove(audioRouteObserver)
            self.audioRouteObserver = nil
            toast.discardAudio()
        }
    }

    private func connectPanels(to entry: StatusEntry) {
        let contents: [(StatusEntry.Region, PanelContent)] = [
            (.network, networkPanel.panelContent), (.stopwatch, stopwatch.panelContent),
            (.hearing, hearing.panelContent), (.system, systemStatus.panelContent),
            (.desktop, desktop.panelContent), (.prompts, prompts.panelContent)
        ]
        for (region, content) in contents {
            let shell = StatusPanelShell(item: entry.item, content: content,
                                         menuIsOpening: { [weak entry] in entry?.isOpeningMenu == true })
            panels[region] = shell
        }
        for (region, shell) in panels {
            shell.openedChanged = { [weak entry] in entry?.panelVisibilityChanged(region, visible: $0) }
            shell.containsEntry = { [weak entry] in entry?.containsButton(at: $0) == true }
            shell.allowsPreview = { [weak self] in self?.panels.values.contains(where: { $0.editing }) != true }
            shell.didPresentPreview = { [weak self] in
                for (other, panel) in self?.panels ?? [:] where other != region && panel.previewing { panel.dismissPreview() }
            }
        }
        entry.onLayoutChange = { [weak self, weak entry] in
            DispatchQueue.main.async { [weak self, weak entry] in
                guard let self, let entry, !isTerminating else { return }
                for (part, panel) in panels {
                    if let button = entry.item.button, entry.region(part, of: button.bounds) == nil { panel.hide() }
                    else { panel.trackAnchor { entry.region(part, on: $0) } }
                }
            }
        }
        entry.onClosePanel = { [weak self] part in self?.panels[part]?.hide() }
        entry.onTogglePanel = { [weak self] part, anchor, screen in
            for (other, shell) in self?.panels ?? [:] where other != part { shell.dismissPreview() }
            self?.hover.cancel()
            self?.panels[part]?.click(under: anchor, on: screen)
        }
        prompts.enabledChanged = { [weak entry] in entry?.updatePrompts($0) }
        prompts.keepOpen = { [weak self] in self?.panels[.prompts]?.keepPreviewOpen() }
        desktop.didUpdate = { [weak entry] enabled in entry?.updateDesktop(enabled) }
        desktop.keepPanelOpen = { [weak self] in self?.panels[.desktop]?.keepPreviewOpen() }
        desktop.hidePanel = { [weak self] in self?.panels[.desktop]?.hide() }
        desktop.openPanel = { [weak self] in
            guard let self, let panel = panels[.desktop],
                  let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? .main else { return }
            if !panel.isPinned { panel.hide() }
            let point = NSEvent.mouseLocation
            let anchor = NSRect(x: point.x, y: screen.visibleFrame.maxY, width: 1, height: 1)
            panel.click(under: anchor, on: screen)
        }
        systemStatus.didUpdate = { [weak entry] in entry?.updateSystem($0) }
        hearing.didUpdate = { [weak entry] in entry?.updateHearing($0) }
        stopwatch.didUpdate = { [weak entry] in entry?.updateStopwatch($0) }
        stopwatch.openPanelFromShortcut = { [weak entry] in entry?.openPanelFromShortcut(.stopwatch) }
    }

    private func connectShortcuts() {
        desktop.shortcutConflict = { [weak hearing, weak stopwatch] key in
            hearing?.usesShortcut(key) == true || stopwatch?.owner(of: key) != nil
        }
        hearing.shortcutConflict = { [weak stopwatch] key in
            return stopwatch?.owner(of: key).map { key.stopwatchLabel + " 已用于秒表" + $0.title }
        }
        stopwatch.hearingUsesShortcut = { [weak hearing] key in
            hearing?.usesShortcut(key) == true
        }
        stopwatch.interceptShortcut = { [weak hearing] key in
            guard let shortcuts = hearing?.model?.shortcuts, shortcuts.isRecording else { return false }
            shortcuts.accept(key)
            return true
        }
        hearing.interceptShortcut = { [weak stopwatch] key in
            stopwatch?.receiveWhileRecording(key) == true
        }
    }

    @objc func startSampling() {
        guard !isTerminating, !samplingActive else { return }
        samplingActive = true
        WindowPresentation.shared.startObservingInteractions()
        audioDevices.refresh()
        audioFeedback.resume()
        desktop.setAwake(true)
        systemStatus.setAwake(true)
        probes.monitor.start()
        for shell in panels.values { shell.start() }
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp]
        localPointer = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.handlePointer(event, global: false)
            return event
        }
        globalPointer = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.handlePointer(event, global: true) }
        }
    }

    private func syncSpeedSampling() {
        let active = samplingActive && probes.monitor.enabled
        guard active != networkActive else { return }
        networkActive = active
        if active {
            sampler.observeNetworkChanges()
            sampler.start()
        } else {
            latestSpeed = nil
            networkPanel.networkChanged()
            sampler.stop()
            sampler.stopObservingNetworkChanges()
        }
    }

    private func handlePointer(_ event: NSEvent, global: Bool) {
        if !global, event.type == .leftMouseDown, let window = event.window as? DesktopWindow,
            statusEntry.isOpeningMenu || panels.values.contains(where: { !$0.isPinned && ($0.opened || $0.previewing) })
        {
            window.board.dismissingPress = event
        }
        if event.type != .mouseMoved { hover.cancel() }
        guard !desktop.menuTracking.owns(event), !networkPanel.ownsSiteMenuEvent(event), !systemStatus.audioMenuTracking.owns(event) else {
            hover.cancel()
            return
        }
        if global, statusEntry.handlePanelStatusClick(event) { return }
        if statusEntry.handleMenuPointer(event) { return }
        let pointer = NSEvent.mouseLocation
        let hit = event.type == .mouseMoved ? hover.sample(at: pointer, moved: true) : nil
        for (module, shell) in panels {
            shell.handle(event, at: pointer, hovering: hit?.module == module ? hit?.anchor : nil)
        }
    }

    private func stopSampling(rememberPins: Bool = false) {
        samplingActive = false
        hover.cancel()
        WindowPresentation.shared.stopObservingInteractions()
        statusEntry.dismissMainMenu()
        desktop.setAwake(false)
        systemStatus.setAwake(false)
        for token in [localPointer, globalPointer].compactMap({ $0 }) { NSEvent.removeMonitor(token) }
        localPointer = nil
        globalPointer = nil
        probes.monitor.stop()
        for shell in panels.values { shell.stop(rememberPins: rememberPins) }
        display(nil)
    }

    private func display(_ speed: Speed?) {
        guard !isTerminating else { return }
        latestSpeed = speed
        statusEntry.updateNetwork(speed: speed, connectivity: connectivity)
    }

    @objc func systemWillSleep() {
        guard samplingActive else { return }
        audioFeedback.suspend()
        toast.discardAudio()
        stopwatch.pauseForSystemSleep()
        stopSampling(rememberPins: true)
    }

    @objc private func systemWillPowerOff() { stopwatch.pauseForSystemSleep() }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        resetHoverPosition(spaceChanged: false)
        toast.screensChanged()
    }

    @objc private func spaceChanged() { resetHoverPosition(spaceChanged: true) }

    private func resetHoverPosition(spaceChanged: Bool) {
        hover.cancel()
        statusEntry.dismissMainMenu()
        desktop.screensChanged(spaceChanged: spaceChanged)
        panels.values.forEach { $0.resetPosition() }
    }

    @objc private func quitApp() {
        // Leave AppKit's menu selection stack before starting termination.
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        if desktop.busy { OperationFeedback.menu.show("桌面文件操作尚未完成"); return .terminateCancel }
        if let update = localUpdates.pending {
            do {
                try stopwatch.prepareForUpdate(update.id) {
                    try update.approval.write(contentsOf: UpdateWorkspace.approval)
                }
            } catch {
                OperationFeedback.menu.show("无法保存秒表或确认升级，已取消更新")
                return .terminateCancel
            }
        }
        isTerminating = true
        OperationFeedback.deliver = nil
        setAudioFeedback(false)
        toast.hide()
        prompts.stop()
        desktop.stop()
        statusEntry.removeForExit()
        // Runtime cleanup must not resize or repaint the removed status item.
        systemStatus.didUpdate = nil
        hearing.didUpdate = nil
        stopwatch.didUpdate = nil
        stopwatch.stopForExit()
        volumeKeys.stop()
        stopSampling()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        guard let stop = hearing.stop() else { return .terminateNow }
        Task.detached {
            await stop.value
            // AppKit waits for .terminateLater in the modal run-loop mode.
            RunLoop.main.perform(inModes: [.modalPanel, .default]) {
                MainActor.assumeIsolated { sender.reply(toApplicationShouldTerminate: true) }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        return .terminateLater
    }
}
