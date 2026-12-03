import AppKit

/// Presentation of windows opened by an explicit action in the menu bar app.
@MainActor
final class WindowPresentation: NSObject {
    static let shared = WindowPresentation()

    private weak var raisedWindow: NSWindow?
    private var originalLevel = NSWindow.Level.normal
    private var monitors: [Any] = []

    func show(_ window: NSWindow, centeredOn screen: NSScreen? = nil) {
        finish()
        window.collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
        if let screen, NSScreen.screens.contains(screen) {
            let area = screen.visibleFrame
            let frame = NSRect(x: round(area.midX - window.frame.width / 2),
                               y: round(area.midY - window.frame.height / 2),
                               width: window.frame.width, height: window.frame.height)
            window.setFrame(window.constrainFrameRect(frame, to: screen), display: false)
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        // A menu bar click leaves the browser active. Request keyboard focus for
        // this explicit command as well as ordering the window on its display.
        NSApp.activate(ignoringOtherApps: true)
        if !NSApp.isActive {
            // Activation is cooperative. Keep the requested window above ordinary windows
            // until the user interacts or another app takes focus.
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
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(finish),
                name: NSWorkspace.didActivateApplicationNotification, object: nil)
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
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    func select(_ panel: NSOpenPanel, from parent: NSWindow?, on screen: NSScreen?) async -> URL? {
        if let parent, parent.isVisible {
            let response = await panel.beginSheetModal(for: parent)
            return response == .OK ? panel.url : nil
        }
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
