import AppKit
@preconcurrency import ApplicationServices

enum VolumeKeyFeedbackState {
    case enabled, standard, starting, permission, unavailable

}

@MainActor
final class VolumeKeyMenu: NSObject, NSMenuDelegate {
    let item = NSMenuItem(title: "音量键微调", action: nil, keyEquivalent: "")
    private let menu = NSMenu(title: "音量键微调")
    private let store: VolumeKeyStore
    private let monitor: VolumeOutputMonitoring
    private let trusted: () -> Bool
    private let authorize: () -> Void
    private let makeSession: () -> VolumeKeyListening
    private let workspace: NotificationCenter
    private var outputs = VolumeKeyOutputs()
    private var settings = VolumeKeySettings()
    private var rows: [StatusMenuToggleItem] = []
    private var storageError: Error?
    private var active = false
    private var target: DeviceKey?
    private var session: VolumeKeyListening?
    private var healthTimer: Timer?
    private var startupTimeout: Timer?
    private var failure: VolumeKeyFailure?
    private let recoveryItem = NSMenuItem()
    var feedbackStateChanged: (() -> Void)?

    func feedbackState(for key: DeviceKey) -> VolumeKeyFeedbackState {
        guard outputs.current == key else { return .unavailable }
        guard settings.devices.contains(key) else { return storageError == nil ? .standard : .unavailable }
        if failure == .permission { return .permission }
        guard session != nil else { return .unavailable }
        return startupTimeout == nil ? .enabled : .starting
    }

    func refreshForFeedback() { refresh() }

    init(store: VolumeKeyStore = VolumeKeyStore(), monitor: VolumeOutputMonitoring = VolumeKeyOutputMonitor(),
         trusted: @escaping () -> Bool = { AXIsProcessTrusted() },
         authorize: @escaping () -> Void = {
             let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
             _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
             if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                 NSWorkspace.shared.open(url)
             }
         },
         makeSession: @escaping () -> VolumeKeyListening = { VolumeKeySession() },
         workspace: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.store = store
        self.monitor = monitor
        self.trusted = trusted
        self.authorize = authorize
        self.makeSession = makeSession
        self.workspace = workspace
        super.init()
        item.submenu = menu
        menu.autoenablesItems = false
        menu.delegate = self
        recoveryItem.target = self
        recoveryItem.action = #selector(recover)
    }

    func restore() {
        guard !active else { return }
        active = true
        loadSettings()
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
        monitor.start { [weak self] snapshot in
            guard let self, self.active else { return }
            self.outputs = snapshot
            self.reconcile()
        }
    }

    private func loadSettings() {
        do { settings = try store.load(); storageError = nil }
        catch { storageError = error }
    }

    func stop() {
        active = false
        monitor.stop()
        workspace.removeObserver(self)
        target = nil
        stopSession()
        setHealthMonitoring(false)
    }

    @objc private func toggle(_ sender: StatusMenuToggleItem) {
        guard let key = sender.representedObject as? DeviceKey else { return }
        monitor.refresh()
        guard active, storageError == nil, let output = outputs.devices.first(where: { $0.key == key }) else { return }
        var next = settings
        let enable = !next.devices.contains(key)
        if enable { next.devices.append(key) } else { next.devices.removeAll { $0 == key } }
        do {
            try store.save(next)
            settings = next
            reconcile()
            OperationFeedback.menu.show(output.name + (enable ? "已设为微调步长" : "已恢复默认步长"))
        } catch {
            storageError = error
            updateMenu()
        }
    }

    @objc private func recover() {
        if storageError != nil { loadSettings() }
        else if failure == .permission, !trusted() { authorize() }
        else { failure = nil }
        refresh()
    }

    @objc private func refresh() {
        guard active else { return }
        monitor.refresh()
        checkHealth()
    }

    private func reconcile() {
        let desired = outputs.current.flatMap { settings.devices.contains($0) ? $0 : nil }
        if desired != target {
            target = desired
            failure = nil
            // Two selected outputs use the same key transform, including during a held key.
            if desired == nil { stopSession() }
        }
        if !settings.devices.isEmpty && !trusted() {
            stopSession()
            failure = .permission
        } else if failure == .permission {
            failure = nil
        }
        if target != nil, failure == nil, session == nil { startSession() }
        setHealthMonitoring(target != nil && (failure == nil || failure == .permission))
        updateMenu()
    }

    private func startSession() {
        let current = makeSession()
        session = current
        let timeout = Timer(timeInterval: 5, target: self, selector: #selector(startupDidTimeOut(_:)),
                            userInfo: nil, repeats: false)
        startupTimeout = timeout
        RunLoop.main.add(timeout, forMode: .common)
        current.start { [weak self, weak current] event in
            guard let self, let current, self.session === current else { return }
            switch event {
            case .ready:
                guard self.startupTimeout != nil else { return }
                guard self.trusted() else { self.fail(.permission); return }
                if let issue = current.checkHealth() { self.fail(issue); return }
                self.startupTimeout?.invalidate()
                self.startupTimeout = nil
                self.updateMenu()
            case .disabled:
                self.checkHealth()
            case .unavailable:
                self.fail(self.trusted() ? .unavailable : .permission)
            }
        }
    }

    @objc private func startupDidTimeOut(_ timer: Timer) {
        guard startupTimeout === timer else { return }
        fail(trusted() ? .unavailable : .permission)
    }

    private func setHealthMonitoring(_ enabled: Bool) {
        if !enabled {
            healthTimer?.invalidate()
            healthTimer = nil
        } else if healthTimer == nil {
            let timer = Timer(timeInterval: 5, target: self, selector: #selector(checkHealth), userInfo: nil, repeats: true)
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            healthTimer = timer
        }
    }

    @objc private func checkHealth() {
        guard active else { return }
        reconcile()
        if startupTimeout == nil, let issue = session?.checkHealth() { fail(issue) }
    }

    private func fail(_ issue: VolumeKeyFailure) {
        stopSession()
        failure = issue
        setHealthMonitoring(issue == .permission && target != nil)
        updateMenu()
    }

    private func stopSession() {
        let current = session
        session = nil
        current?.stop()
        startupTimeout?.invalidate()
        startupTimeout = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) { StatusMenuToggleItem.setHighlight(in: menu, to: item) }
    func menuDidClose(_ menu: NSMenu) { StatusMenuToggleItem.setHighlight(in: menu, to: nil) }

    private func updateMenu() {
        defer { feedbackStateChanged?() }
        let keys = outputs.devices.map(\.key)
        if keys != rows.compactMap({ $0.representedObject as? DeviceKey }) || menu.items.isEmpty {
            menu.removeAllItems()
            rows = outputs.devices.map { output in
                let row = StatusMenuToggleItem.make(title: output.name, action: #selector(toggle(_:)))
                row.target = self
                row.representedObject = output.key
                menu.addItem(row)
                return row
            }
            if rows.isEmpty {
                menu.addItem(withTitle: "暂无可微调的输出设备", action: nil, keyEquivalent: "").isEnabled = false
            }
        }
        for (row, output) in zip(rows, outputs.devices) {
            let name = output.name + (outputs.current == output.key ? "（当前输出）" : "")
            let state: NSControl.StateValue = settings.devices.contains(output.key) ? .on : .off
            let enabled = storageError == nil
            if row.title != name || row.state != state || row.isEnabled != enabled {
                row.title = name
                row.state = state
                row.isEnabled = enabled
                row.refreshRow()
            }
        }
        if storageError != nil || failure != nil {
            if storageError != nil {
                recoveryItem.title = "配置不可用，重新读取"
                recoveryItem.toolTip = storageError?.localizedDescription
            } else {
                recoveryItem.title = failure == .permission ? "前往授权辅助功能" : "监听异常，重试"
                recoveryItem.toolTip = failure?.help
            }
            if recoveryItem.menu == nil {
                menu.addItem(.separator())
                menu.addItem(recoveryItem)
            }
        } else if recoveryItem.menu != nil {
            menu.removeItem(recoveryItem)
            menu.removeItem(at: menu.numberOfItems - 1) // The recovery section's separator.
        }
    }
}
