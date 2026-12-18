import AppKit

/// Presentation of windows opened by an explicit action in the menu bar app.
@MainActor
final class WindowPresentation: NSObject {
    static let shared = WindowPresentation()

    private weak var raisedWindow: NSWindow?
    private var originalLevel = NSWindow.Level.normal
    private var monitors: [Any] = []
    private let openWindows = NSHashTable<NSWindow>.weakObjects()
    private var interactionMonitor: Any?

    func track(_ window: NSWindow) { openWindows.add(window) }

    func untrack(_ window: NSWindow) { openWindows.remove(window) }

    func startObservingInteractions() {
        guard interactionMonitor == nil else { return }
        interactionMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel
        ]) { [weak self] event in
            if let window = event.window, Self.beginsInteraction(event) {
                self?.raiseOpenWindows(from: window)
            }
            return event
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(menuInteraction(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuInteraction(_:)), name: NSMenu.willSendActionNotification, object: nil)
    }

    func stopObservingInteractions() {
        if let interactionMonitor { NSEvent.removeMonitor(interactionMonitor) }
        interactionMonitor = nil
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil)
        center.removeObserver(self, name: NSMenu.willSendActionNotification, object: nil)
    }

    private static func beginsInteraction(_ event: NSEvent) -> Bool {
        switch event.type {
        case .keyDown: return !event.isARepeat
        case .scrollWheel: return event.phase.contains(.began) || (event.phase.isEmpty && event.momentumPhase.isEmpty)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: return true
        default: return false
        }
    }

    @objc private func menuInteraction(_ notification: Notification) {
        // Native menu tracking can consume input before local event monitors.
        if notification.name == NSMenu.didBeginTrackingNotification,
           (notification.object as? NSMenu)?.supermenu != nil { return }
        raiseOpenWindows(from: NSApp.keyWindow)
    }

    func raiseOpenWindows(from source: NSWindow? = nil) {
        guard !(source is DesktopWindow), openWindows.count > 0 else { return }
        // AppKit lists visible windows in front-to-back order in active Spaces
        // across the displays. Reorder only roots, so their sheets travel with them.
        let numbers = NSWindow.windowNumbers(options: []) ?? []
        let ordered = numbers.reversed().compactMap { NSApp.window(withWindowNumber: $0.intValue) }.filter {
            openWindows.contains($0) && $0.parent == nil && $0.sheetParent == nil && !$0.isMiniaturized && $0.isVisible
        }
        var front = NSApp.modalWindow ?? source
        while let parent = front?.sheetParent ?? front?.parent { front = parent }
        for window in ordered where window !== front { window.orderFrontRegardless() }
        if let front, ordered.contains(front) { front.orderFrontRegardless() }
    }

    func show(_ window: NSWindow, centeredOn screen: NSScreen? = nil) {
        finish()
        track(window)
        window.collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
        if let screen, NSScreen.screens.contains(screen) {
            let area = screen.visibleFrame
            let frame = NSRect(x: round(area.midX - window.frame.width / 2),
                               y: round(area.midY - window.frame.height / 2),
                               width: window.frame.width, height: window.frame.height)
            window.setFrame(window.constrainFrameRect(frame, to: screen), display: false)
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        // A menu bar command may leave another app active. Request keyboard focus
        // for the explicit command as well as ordering the window on its display.
        NSApp.activate(ignoringOtherApps: true)
        if !NSApp.isActive {
            // Activation is cooperative. Keep the requested window above ordinary windows
            // until the user interacts or activation completes.
            raisedWindow = window
            originalLevel = window.level
            if window.level.rawValue < NSWindow.Level.floating.rawValue { window.level = .floating }
            let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            if let token = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
                self?.finish()
                return event
            }) { monitors.append(token) }
            if let token = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
                MainActor.assumeIsolated { self?.finish() }
            }) { monitors.append(token) }
            if window is NSOpenPanel {
                // A native picker can open just as menu dismissal reactivates Finder.
                NotificationCenter.default.addObserver(self, selector: #selector(finish),
                    name: NSApplication.didBecomeActiveNotification, object: NSApp)
            } else {
                NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(finish),
                    name: NSWorkspace.didActivateApplicationNotification, object: nil)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(finish),
                name: NSWindow.willCloseNotification, object: window)
        }
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        window.attachedSheet?.makeKeyAndOrderFront(nil)
    }

    private func didDismiss(_ window: NSWindow) {
        if raisedWindow === window { finish() }
    }

    @objc private func finish() {
        raisedWindow?.level = originalLevel
        raisedWindow = nil
        for token in monitors { NSEvent.removeMonitor(token) }
        monitors.removeAll()
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    func select(_ panel: NSOpenPanel, from parent: NSWindow?, on screen: NSScreen?) async -> URL? {
        if let parent, parent.isVisible {
            let response = await panel.beginSheetModal(for: parent)
            return response == .OK ? panel.url : nil
        }
        // A status-bar panel can hand focus back to Finder while the picker opens.
        // Keep the standalone picker visible through that handoff.
        panel.hidesOnDeactivate = false
        // Let AppKit create its native service-backed picker before ordering it.
        return await withCheckedContinuation { continuation in
            panel.begin { response in
                self.didDismiss(panel)
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
            show(panel, centeredOn: screen)
        }
    }

    func alert(_ alert: NSAlert, from parent: NSWindow? = nil) {
        if let parent, parent.isVisible, parent.attachedSheet == nil {
            alert.beginSheetModal(for: parent)
        } else {
            _ = run(alert)
        }
    }

    func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
        alert.layout()
        let window = alert.window
        show(window, centeredOn: OperationFeedback.menu.screen)
        defer { didDismiss(window) }
        return alert.runModal()
    }
}
