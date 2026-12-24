import AppKit
import Combine
@preconcurrency import ApplicationServices

@MainActor
final class PromptQuickController: NSObject, ObservableObject {
    private weak var owner: PromptController?
    private let makeKey: () -> any HotKeyRegistering
    private let permission: () -> PromptPasteStatus
    private var registered: (any HotKeyRegistering)?
    private var monitor: Any?
    private var polling: Task<Void, Never>?
    private var run: PromptQuickRun?
    @Published private(set) var recording = false
    @Published private(set) var conflict: String?
    @Published private(set) var access: PromptPasteStatus = .unauthorized
    var saved: ShortcutBinding? { owner?.document.quickShortcut }

    func settingsStatus(for shortcut: ShortcutBinding?) -> PromptPasteStatus {
        guard shortcut != nil else { return saved == nil ? .unconfigured : .inactive("保存后停用") }
        if saved == nil { return .inactive("保存快捷键后启用") }
        if conflict != nil { return .inactive(shortcut == saved ? "请先解决快捷键冲突" : "保存快捷键后启用") }
        return access
    }

    init(owner: PromptController, makeKey: @escaping () -> any HotKeyRegistering = { SystemHotKey() },
         permission: @escaping () -> PromptPasteStatus = { .access }) {
        self.owner = owner
        self.makeKey = makeKey
        self.permission = permission
        super.init()
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(returned), name: name, object: nil)
        }
    }

    @objc private func returned() {
        if registered != nil || owner?.presentingDialog == true { refreshTrust() }
    }

    func startRecording(_ button: PromptKeyButton) {
        stopRecording()
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak button] event in
            guard let button, let window = button.window, event.window === window, window.firstResponder === button
            else { return event }
            return button.accept(event) ? nil : event
        }
    }

    func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if recording { recording = false }
    }

    /// Reserve the new key before persistence. The old registration stays usable on failure.
    @MainActor final class Prepared {
        fileprivate var key: (any HotKeyRegistering)?
        init(_ key: (any HotKeyRegistering)?) { self.key = key }
        func discard() { key?.unregister(); key = nil }
    }

    func prepare(_ binding: ShortcutBinding?) throws -> Prepared? {
        guard binding != saved else { return nil }
        guard let binding, owner?.document.enabled == true else { return Prepared(nil) }
        let candidate = makeKey()
        if let error = candidate.register(binding) {
            candidate.unregister()
            throw NSError(domain: "PromptShortcut", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
        }
        return Prepared(candidate)
    }

    func adopt(_ prepared: Prepared?) {
        guard let prepared else { return }
        run?.cancel()
        registered?.unregister()
        registered = prepared.key
        prepared.key = nil
        conflict = nil
        if owner?.document.enabled != true { registered?.unregister(); registered = nil }
        registered?.onPress = { [weak self] in self?.toggle() }
        refreshTrust()
    }

    func restore() {
        guard let saved, owner?.document.enabled == true else { stop(); return }
        registered?.unregister()
        registered = nil
        let candidate = makeKey()
        conflict = candidate.register(saved)
        if conflict == nil {
            registered = candidate
            candidate.onPress = { [weak self] in self?.toggle() }
        } else { candidate.unregister() }
        refreshTrust()
    }

    func refreshTrust() {
        let current = permission()
        guard access != current else { return }
        access = current
        run?.updateAccess(current)
    }

    func authorize() {
        refreshTrust()
        guard access != .ready else { return }
        if access == .unauthorized {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        } else {
            _ = CGRequestPostEventAccess()
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        polling?.cancel()
        polling = Task { [weak self] in
            for _ in 0..<120 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.refreshTrust()
                if self.access == .ready { break }
            }
        }
    }

    func stop() {
        polling?.cancel()
        stopRecording()
        run?.cancel()
        registered?.unregister()
        registered = nil
        conflict = nil
    }

    private func toggle() {
        if let run { run.cancelSelection(); return }
        guard !recording, let owner, owner.document.enabled, saved != nil,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? .main
        else { return }
        refreshTrust()
        let session = PromptQuickRun(owner: owner, screen: screen)
        run = session
        session.finished = { [weak self] in self?.run = nil }
        session.show(access: access)
    }
}
