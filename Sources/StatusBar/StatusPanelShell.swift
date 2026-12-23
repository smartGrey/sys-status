import AppKit
import QuartzCore

@MainActor
final class StatusPanelShell {
    private let item: NSStatusItem
    private let content: PanelContent
    var allowsPreview: () -> Bool = { true }
    var didPresentPreview: (() -> Void)?
    var openedChanged: ((Bool) -> Void)?
    var containsEntry: (NSPoint) -> Bool = { _ in false }
    private(set) var opened = false
    private var waitingForWake: (frame: NSRect, beforeFill: NSRect?)?
    var editing: Bool {
        guard let panel, panel.isVisible else { return false }
        return content.isEditing() || panel.protectsInteraction() || panel.hasActiveTextInput
    }
    var previewing: Bool { anchor != nil && !opened && !isPinned }
    private let menuIsOpening: () -> Bool
    private var screens: [NSScreen] = []
    private var menuIsOpen = false
    private var suppressedAnchor: NSRect?
    private var anchor: NSRect?
    private var panel: StatusPanelWindow?
    var isPinned: Bool { panel?.isMovable == true }
    private var dismissal: Timer?
    init(item: NSStatusItem, content: PanelContent,
         menuIsOpening: @escaping () -> Bool = { false }) {
        self.item = item
        self.content = content
        self.menuIsOpening = menuIsOpening
    }

    func start() {
        screens = NSScreen.screens
        if let previous = waitingForWake, let screen = screens.first(where: { $0.frame.intersects(previous.frame) }) ?? screens.first {
            waitingForWake = nil
            let rect = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 1, height: 1)
            show(under: rect, on: screen)
            pinPanel()
            guard let panel else { return }
            if let original = previous.beforeFill {
                panel.resumeFill(restoring: original, on: screen)
            } else {
                panel.setFrame(StatusPanelGeometry.pinnedFrame(size: panel.frame.size, previous: previous.frame,
                                                              within: screen.visibleFrame), display: true)
            }
        }
    }

    func stop(rememberPins: Bool = false) {
        waitingForWake = rememberPins && isPinned ? panel.map { ($0.frame, $0.frameBeforeFill) } : nil
        hide()
    }

    func resetPosition(spaceChanged: Bool = false) {
        screens = NSScreen.screens
        suppressedAnchor = nil
        guard let panel, let screen = panel.screen ?? screens.first, isPinned || !spaceChanged else {
            hide()
            return
        }
        if let original = panel.frameBeforeFill {
            panel.resumeFill(restoring: original, on: screen)
        } else if isPinned {
            panel.setFrame(StatusPanelGeometry.pinnedFrame(size: panel.frame.size, previous: panel.frame, within: screen.visibleFrame), display: true)
        } else {
            hide()
        }
    }

    func trackAnchor(_ resolve: (NSScreen) -> NSRect?) {
        guard !isPinned else { return }
        guard let anchor else { return }
        guard let screen = screens.first(where: { $0.frame.contains(anchor) }),
              let rect = resolve(screen) else {
            // A status item may temporarily disappear or move while its width
            // changes. Keep a click-opened panel at its last valid position.
            dismissPreview()
            return
        }
        self.anchor = rect
        content.follow(rect, screen)
    }

    func setMenuOpen(_ open: Bool) {
        menuIsOpen = open
        if open && !isPinned { hide() }
    }

    func handle(_ event: NSEvent, at pointer: NSPoint, hovering: NSRect? = nil) {
        guard !isPinned else { return }
        if event.type == .mouseMoved || event.type == .leftMouseUp {
            guard !opened, event.type == .mouseMoved || previewing else { return }
            if let suppressedAnchor, !suppressedAnchor.contains(pointer) { self.suppressedAnchor = nil }
            if let anchor, let panel, hovering == anchor || Self.retainsHover(at: pointer, anchor: anchor, panel: panel.frame) {
                cancelDismissal()
            } else {
                deferDismissal()
            }
        } else if let panel, event.window === panel || event.window?.parent === panel || panel.protectsInteraction() {
            cancelDismissal()
        } else if panel?.isVisible != true || panel?.frame.contains(pointer) != true {
            if !containsEntry(pointer) { hide() }
        }
    }

    static func retainsHover(at point: NSPoint, anchor: NSRect, panel: NSRect) -> Bool {
        let bridge = NSRect(x: anchor.minX, y: panel.maxY, width: anchor.width,
                            height: max(0, anchor.minY - panel.maxY))
        return panel.contains(point) || bridge.contains(point)
    }

    private func cancelDismissal() {
        dismissal?.invalidate()
        dismissal = nil
    }

    private func deferDismissal() {
        guard previewing, !editing, dismissal == nil else { return }
        let timer = Timer(timeInterval: 0.18, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.dismissal = nil
                if self.previewing && !self.editing && NSEvent.pressedMouseButtons == 0 { self.hide() }
            }
        }
        dismissal = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func presentPreview(_ hit: StatusHover.Hit) {
        guard !menuIsOpen, !menuIsOpening(), item.isVisible, allowsPreview(), !opened, !isPinned,
              suppressedAnchor == nil, NSEvent.pressedMouseButtons == 0 else { return }
        show(under: hit.anchor, on: hit.screen)
    }

    func show(under rect: NSRect, on screen: NSScreen) {
        guard !isPinned else { return }
        cancelDismissal()
        guard anchor != rect else { return }
        let wasHidden = anchor == nil
        if wasHidden {
            guard let window = content.show(rect, screen, opened) else { return }
            panel = window
            window.isMovable = false
            window.togglePinned = { [weak self] in self?.togglePin() }
            window.beginPinning = { [weak self] in self?.pinPanel() }
            window.keepPreviewOpen = { [weak self] in self?.keepPreviewOpen() }
            window.dismissPanel = { [weak self] in self?.hide() }
        } else { content.follow(rect, screen) }
        anchor = rect
        if wasHidden, let panel {
            if !opened { didPresentPreview?() }
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + (opened ? 0 : 1))
            reveal(panel)
        }
    }

    func click(under rect: NSRect, on screen: NSScreen) {
        if isPinned { panel?.orderFrontRegardless(); return }
        if opened {
            suppressedAnchor = rect
            hide()
            return
        }
        cancelDismissal()
        opened = true
        show(under: rect, on: screen)
        guard let panel, panel.isVisible else { opened = false; return }
        WindowPresentation.shared.track(panel)
        panel.level = .statusBar
        panel.makeKeyAndOrderFront(nil)
        openedChanged?(true)
    }

    func keepPreviewOpen() {
        guard previewing, let panel, panel.isVisible else { return }
        cancelDismissal()
        opened = true
        panel.level = .statusBar
        WindowPresentation.shared.track(panel)
        panel.makeKeyAndOrderFront(nil)
        openedChanged?(true)
    }

    func dismissPreview() { if previewing { hide() } }

    private func reveal(_ panel: NSPanel) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = reduceMotion ? 1 : 0.2
        panel.orderFrontRegardless()
        guard !reduceMotion else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    private func togglePin() {
        if isPinned {
            hide()
        } else {
            pinPanel()
        }
    }

    private func pinPanel() {
        guard !isPinned, let panel, panel.isVisible else { return }
        cancelDismissal()
        panel.isMovable = true
        WindowPresentation.shared.track(panel)
        panel.level = .statusBar
        if opened { opened = false; openedChanged?(false) }
        panel.pinChanged?(true)
    }

    func hide() {
        cancelDismissal()
        guard anchor != nil else { return }
        if let panel { WindowPresentation.shared.untrack(panel) }
        if opened { opened = false; openedChanged?(false) }
        panel?.isMovable = false
        panel?.pinChanged?(false)
        anchor = nil
        content.close()
        panel?.alphaValue = 1
        panel = nil
    }

    static func replicaFrame(of button: NSRect, from source: NSRect, to destination: NSRect,
                             topRightArea: NSRect?) -> NSRect? {
        guard !button.isEmpty, source.contains(button), source.maxY - button.midY < 48 else { return nil }
        let frame = button.offsetBy(dx: destination.maxX - source.maxX, dy: destination.maxY - source.maxY)
        guard destination.contains(frame), frame.minX >= (topRightArea ?? destination).minX else { return nil }
        return frame
    }
}
