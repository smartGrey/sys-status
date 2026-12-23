import AppKit
import Combine
@preconcurrency import ApplicationServices

@MainActor
final class PromptQuickController: NSObject, ObservableObject {
    private weak var owner: PromptController?
    private let makeKey: () -> any HotKeyRegistering
    private let permission: () -> Bool
    private let paletteEnabled: @MainActor () -> Bool
    typealias StartPalette = @MainActor (PromptPaletteService.Startup) async throws -> pid_t
    private let startPalette: StartPalette
    private let stopPalette: @MainActor (Bool) throws -> Void
    private var registered: (any HotKeyRegistering)?
    private var monitor: Any?
    private var starting: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    private var componentRequested = false
    private var awaitingEnablement = false
    private var active: (id: UUID, pid: pid_t, exit: DispatchSourceProcess)? {
        willSet { active?.exit.cancel() }
    }
    private var recoveries: [ContinuousClock.Instant] = []
    private var run: PromptQuickRun?
    @Published private(set) var recording = false
    @Published private(set) var conflict: String?
    @Published private(set) var componentIssue: String?
    @Published private(set) var trusted = false
    var saved: ShortcutBinding? { owner?.document.quickShortcut }

    init(owner: PromptController, makeKey: @escaping () -> any HotKeyRegistering = { SystemHotKey() },
         permission: @escaping () -> Bool = { AXIsProcessTrusted() },
         paletteEnabled: @escaping @MainActor () -> Bool = PromptPaletteService.isEnabled,
         startPalette: @escaping StartPalette = PromptPaletteService.start,
         stopPalette: @escaping @MainActor (Bool) throws -> Void = PromptPaletteService.stop) {
        self.owner = owner
        self.makeKey = makeKey
        self.permission = permission
        self.paletteEnabled = paletteEnabled
        self.startPalette = startPalette
        self.stopPalette = stopPalette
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
        updateComponent(force: true, remove: saved == nil)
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
        updateComponent(force: true)
    }

    func refreshTrust() {
        let current = permission()
        if trusted != current {
            trusted = current
            updateComponent(force: false)
        } else if current, awaitingEnablement, paletteEnabled() {
            updateComponent(force: true, mode: .resume)
        }
    }

    func authorize() {
        guard !permission() else { refreshTrust(); return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        polling?.cancel()
        polling = Task { [weak self] in
            for _ in 0..<120 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.refreshTrust()
                if self.trusted { break }
            }
        }
    }

    func retry() { updateComponent(force: true, remove: saved == nil) }

    private func observePalette(_ pid: pid_t) throws {
        guard pid > 0 else { throw PromptPaletteService.Issue.notSelected }
        let id = UUID()
        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        exit.setEventHandler { [weak self] in self?.paletteLost(id) }
        active = (id, pid, exit)
        exit.resume()
        if kill(pid, 0) != 0 && errno == ESRCH { paletteLost(id) }
    }

    // A failed request from an old panel must never restart the replacement process.
    var paletteFailureHandler: (() -> Void)? {
        guard let id = active?.id else { return nil }
        return { [weak self] in self?.paletteLost(id) }
    }

    private func paletteLost(_ id: UUID) {
        guard let active, active.id == id, registered != nil, owner?.document.enabled == true,
              saved != nil else { return }
        guard permission() else { refreshTrust(); return }
        let now = ContinuousClock.now
        recoveries.removeAll { $0.duration(to: now) >= .seconds(30) }
        guard recoveries.count < 2 else {
            self.active = nil
            componentIssue = "字符面板连续失去连接，已暂停自动恢复。仍可复制。"
            return
        }
        recoveries.append(now)
        updateComponent(force: true, mode: .recover(active.pid))
    }

    private func updateComponent(force: Bool, remove: Bool = false, mode: PromptPaletteService.Startup = .request) {
        if force { trusted = permission() }
        let requested = registered != nil && trusted
        guard force || requested != componentRequested else { return }
        starting?.cancel()
        starting = nil
        awaitingEnablement = false
        active = nil
        if mode == .request { recoveries.removeAll() }
        componentIssue = nil
        componentRequested = requested
        if !requested {
            do { try stopPalette(remove) }
            catch { componentIssue = "无法停用自动插入组件，请检查后重试。" }
            return
        }
        starting = Task { [weak self, startPalette, stopPalette] in
            do {
                let pid = try await startPalette(mode)
                guard !Task.isCancelled else { return }
                try self?.observePalette(pid)
            } catch {
                guard !Task.isCancelled else { return }
                let issue = (error as? PromptPaletteService.Issue) ?? .unavailable
                self?.componentIssue = issue.message
                guard issue == .notEnabled else {
                    try? stopPalette(false)
                    return
                }
                // macOS can finish the approval dialog well after startup times out.
                // Observe passively for two minutes, then on activation, settings or hotkey.
                self?.awaitingEnablement = true
                for _ in 0..<120 {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    self.refreshTrust()
                }
            }
        }
    }

    func stop() {
        polling?.cancel()
        stopRecording()
        run?.cancel()
        registered?.unregister()
        registered = nil
        if componentRequested || saved != nil { updateComponent(force: true) }
    }

    private func toggle() {
        if let run { run.cancelSelection(); return }
        guard !recording, let owner, owner.document.enabled, let saved,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? .main
        else { return }
        refreshTrust()
        let session = PromptQuickRun(owner: owner, screen: screen, shortcut: saved.display)
        run = session
        session.finished = { [weak self] in self?.run = nil }
        session.unavailable = paletteFailureHandler
        session.show(canInsert: active != nil && trusted, checkSecureField: trusted)
    }
}
