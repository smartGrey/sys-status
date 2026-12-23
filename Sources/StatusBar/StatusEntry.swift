import AppKit

/// The WindowServer replicates this one system button on each menu bar.
@MainActor
final class StatusEntry: NSObject, NSViewToolTipOwner {
    typealias Region = StatusModule
    private(set) var moduleOrder = Region.allCases
    var onModulesChanged: (() -> Void)?
    private var usesNativeHighlight = false
    private var hearing: HearingPresentation?
    private var systemFace: SystemStatusFace?
    private var desktopIcon: NSImage?
    private var promptIcon: NSImage?
    private var systemImage: NSImage?
    private var hearingImage: NSImage?
    private var appearanceObservation: NSKeyValueObservation?
    private var contrastObservation: NSObjectProtocol?
    private var iconAppearance: NSAppearance.Name?
    private var increasedContrast = false
    private var hearingTip: NSView.ToolTipTag?

    let item: NSStatusItem
    private var face = StatusFace()
    private var networkEnabled = true
    private var watch: StopwatchStatusFace?
    private var watchWidth: CGFloat?
    private var focusTransition: StopwatchStatusFace.FocusTransition?
    private var focusTimer: Timer?
    private var commandPanel: StatusCommandPanel?
    private var menuOpen = false
    private var menuOnAnotherScreen = false
    private var pendingMenuOpen: UUID?
    private var visiblePanel: Region?
    private var panelVisible: Bool { visiblePanel != nil }
    private var switchingPanels = false
    private var removed = false
    var onLayoutChange: (() -> Void)?
    var onMainMenuVisibilityChanged: ((Bool) -> Void)?
    var onClosePanel: ((Region) -> Void)?
    var onTogglePanel: ((Region, NSRect, NSScreen) -> Void)?

    override init() {
        let width = face.width + 2 * StatusStripLayout.inset
        item = NSStatusBar.system.statusItem(withLength: width)
        super.init()
        item.autosaveName = "NetRate"
        item.button?.setAccessibilityLabel(StatusModule.network.title)
    }

    var isSplit: Bool { watch != nil || hearing != nil || systemFace != nil || desktopIcon != nil || promptIcon != nil }
    private var layout: StatusStripLayout {
        var widths: [Region: CGFloat] = [:]
        if networkEnabled { widths[.network] = face.width }
        widths[.hearing] = hearing.map { _ in StatusIconState.size.width }
        widths[.stopwatch] = watchWidth
        widths[.system] = systemFace?.width
        widths[.prompts] = promptIcon?.size.width
        widths[.desktop] = desktopIcon?.size.width
        return StatusStripLayout(order: moduleOrder, widths: widths)
    }
    private var totalWidth: CGFloat { layout.width }
    var enabledModules: [Region] { layout.slots.map(\.module) }

    func applyOrder(_ order: [Region]) {
        let next = Region.ordered(order)
        guard !removed, next != moduleOrder else { return }
        moduleOrder = next
        item.length = totalWidth
        configureInput()
        draw()
        updateAccessibility()
        layoutChanged()
    }

    static func desktopGlyph() -> NSImage {
        NSImage(size: NSSize(width: 18, height: 15), flipped: false) { rect in
            NSColor.labelColor.withAlphaComponent(1).setFill()
            for box in [NSRect(x: 0, y: 0, width: 9, height: 7),
                        NSRect(x: 0, y: 9, width: 9, height: 6),
                        NSRect(x: 11, y: 0, width: 7, height: 15)] {
                NSBezierPath(roundedRect: box, xRadius: 1.6, yRadius: 1.6).fill()
            }
            return true
        }
    }

    static func promptGlyph() -> NSImage {
        NSImage(size: NSSize(width: 19, height: 18), flipped: false) { bounds in
            // Leave the text transparent so it follows the actual menu bar background.
            let bubble = NSBezierPath(roundedRect: NSRect(x: 0.5, y: 3, width: 18, height: 13),
                                      xRadius: 4, yRadius: 4)
            bubble.move(to: NSPoint(x: 5, y: 3))
            bubble.line(to: NSPoint(x: 5, y: 0.8))
            bubble.curve(to: NSPoint(x: 6.2, y: 0.2), controlPoint1: NSPoint(x: 5, y: 0.1),
                         controlPoint2: NSPoint(x: 5.6, y: -0.2))
            bubble.line(to: NSPoint(x: 10, y: 3))
            bubble.close()
            bubble.windingRule = .evenOdd
            for line in [NSRect(x: 4, y: 10.5, width: 11, height: 2),
                         NSRect(x: 4, y: 6.5, width: 7, height: 2)] {
                bubble.appendRoundedRect(line, xRadius: 1, yRadius: 1)
            }
            var transform = AffineTransform(translationByX: bounds.width, byY: 0.5)
            transform.scale(x: -1, y: 1)
            bubble.transform(using: transform)
            NSColor.labelColor.withAlphaComponent(1).setFill()
            bubble.fill()
            return true
        }
    }

    func updatePrompts(_ enabled: Bool) {
        guard !removed, enabled != (promptIcon != nil) else { return }
        promptIcon = enabled ? Self.promptGlyph() : nil
        updateIconLayout()
    }

    func updateDesktop(_ enabled: Bool) {
        guard !removed, enabled != (desktopIcon != nil) else { return }
        desktopIcon = enabled ? Self.desktopGlyph() : nil
        updateIconLayout()
    }

    private func updateIconLayout() {
        observeIconAppearance()
        item.length = totalWidth
        configureInput()
        onModulesChanged?()
        draw()
        updateAccessibility()
        layoutChanged()
    }

    func updateSystem(_ next: SystemStatusFace?) {
        guard !removed, systemFace != next else { return }
        let oldWidth = totalWidth
        let wasEnabled = systemFace != nil
        systemFace = next
        systemImage = next?.image()
        if oldWidth != totalWidth { item.length = totalWidth }
        if wasEnabled != (next != nil) { configureInput(); onModulesChanged?() }
        draw()
        updateAccessibility()
        if oldWidth != totalWidth { layoutChanged() }
    }
    var isOpeningMenu: Bool { pendingMenuOpen != nil || menuOpen }

    func installMenu(_ menu: NSMenu) {
        let panel = StatusCommandPanel(menu: menu)
        panel.dismiss = { [weak self] in self?.dismissMainMenu() }
        commandPanel = panel
        configureInput()
    }

    func removeForExit() {
        guard !removed else { return }
        removed = true
        pendingMenuOpen = nil
        finishFocusTransition()
        dismissMainMenu()
        NSStatusBar.system.removeStatusItem(item)
    }

    func updateNetwork(speed: Speed?, connectivity: ConnectivityState) {
        guard !removed else { return }
        let previousValue = face.accessibilityValue
        let imageChanged = face.update(speed: speed, connectivity: connectivity)
        let changed = networkEnabled != connectivity.enabled
        networkEnabled = connectivity.enabled
        if changed {
            item.length = totalWidth
            configureInput()
            onModulesChanged?()
            layoutChanged()
        }
        if imageChanged || changed { draw() }
        if changed || previousValue != face.accessibilityValue { updateAccessibility() }
    }

    func updateStopwatch(_ presentation: StopwatchPresentation?) {
        guard !removed else { return }
        let hadWatch = watch != nil
        let next = presentation.map(StopwatchStatusFace.init)
        let imageChanged = !(next?.hasSameLabels(as: watch) ?? (watch == nil))
        updateFocusTransition(to: next)
        watch = next
        if imageChanged { draw() }
        if hadWatch != (watch != nil) { configureInput(); onModulesChanged?() }
        updateAccessibility()
    }

    func updateHearing(_ next: HearingPresentation?) {
        guard !removed else { return }
        guard next != hearing else { return }
        let layoutChanged = (next == nil) != (hearing == nil)
        let iconChanged = next?.icon != hearing?.icon
        hearing = next
        if layoutChanged {
            onModulesChanged?()
            observeIconAppearance()
            item.length = totalWidth
            configureInput()
        }
        if iconChanged {
            hearingImage = next?.icon.image()
            draw()
        }
        updateAccessibility()
        if layoutChanged { self.layoutChanged() }
    }

    private func observeIconAppearance() {
        let center = NSWorkspace.shared.notificationCenter
        appearanceObservation = nil
        if let contrastObservation { center.removeObserver(contrastObservation); self.contrastObservation = nil }
        guard hearing != nil || desktopIcon != nil || promptIcon != nil else { return }
        iconAppearance = NSApp.effectiveAppearance.name
        increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.refreshIconAppearance() }
        }
        contrastObservation = center.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshIconAppearance() }
        }
    }

    private func refreshIconAppearance() {
        guard hearing != nil || desktopIcon != nil || promptIcon != nil else { return }
        let name = NSApp.effectiveAppearance.name
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        // Replica drawing can notify repeatedly without an actual appearance change.
        guard name != iconAppearance || contrast != increasedContrast else { return }
        iconAppearance = name
        increasedContrast = contrast
        hearingImage = hearing?.icon.image()
        if desktopIcon != nil { desktopIcon = Self.desktopGlyph() }
        if promptIcon != nil { promptIcon = Self.promptGlyph() }
        draw()
    }

    private func layoutChanged() {
        if let button = item.button {
            if let hearingTip { button.removeToolTip(hearingTip); self.hearingTip = nil }
            if let rect = region(.hearing, of: button.bounds) {
                hearingTip = button.addToolTip(rect, owner: self, userData: nil)
            }
        }
        onLayoutChange?()
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        hearing.map { "监听环境音 · " + $0.title } ?? ""
    }

    func networkRegion(of frame: NSRect) -> NSRect {
        region(.network, of: frame) ?? .zero
    }

    func region(_ part: Region, of frame: NSRect) -> NSRect? {
        layout.region(part, in: frame)
    }

    private func target(at point: NSPoint, in frame: NSRect) -> Region? {
        let layout = self.layout
        return layout.slots.first { layout.region($0.module, in: frame)?.contains(point) == true }?.module
    }

    // Only exempt an actual button from outside-click dismissal. A projection on
    // an inactive screen can cover a different application's menu bar item.
    func containsButton(at point: NSPoint) -> Bool {
        guard let (frame, _) = location(at: nil) else { return false }
        return frame.contains(point)
    }

    func region(_ part: Region, on screen: NSScreen) -> NSRect? {
        guard let (frame, _) = location(at: nil, preferred: screen) else { return nil }
        return region(part, of: frame)
    }

    private func draw() {
        let amounts = focusTransition?.amounts(at: ProcessInfo.processInfo.systemUptime)
        if focusTransition != nil, amounts == nil { finishFocusTransition() }
        let watchImage = watch?.image(focusAmounts: amounts)
        let widthChanged = watchWidth != watchImage?.size.width
        watchWidth = watchImage?.size.width
        let layout = self.layout
        if widthChanged { item.length = layout.width }
        var images: [Region: NSImage] = [:]
        images[.network] = face.renderedImage
        images[.system] = systemImage
        images[.prompts] = promptIcon
        images[.desktop] = desktopIcon
        images[.hearing] = hearingImage
        images[.stopwatch] = watchImage
        let native = usesNativeHighlight
        item.button?.image = NSImage(size: NSSize(width: layout.width, height: NSStatusBar.system.thickness), flipped: false) { bounds in
            if !native {
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowBlurRadius = 0.8
                shadow.shadowOffset = NSSize(width: 0, height: -0.5)
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.19)
                shadow.set()
                let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0), xRadius: 6, yRadius: 6)
                NSColor.labelColor.withAlphaComponent(0.16).setFill()
                shape.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            if layout.slots.isEmpty {
                let icon = NSImage(systemSymbolName: "menubar.rectangle", accessibilityDescription: nil)
                icon?.draw(in: NSRect(x: bounds.midX-7, y: bounds.midY-7, width: 14, height: 14))
            }
            for slot in layout.slots {
                guard let part = images[slot.module] else { continue }
                part.draw(at: NSPoint(x: slot.x, y: (bounds.height-part.size.height)/2),
                          from: .zero, operation: .sourceOver, fraction: 1)
            }
            return true
        }
        if widthChanged { layoutChanged() }
    }

    private func updateFocusTransition(to next: StopwatchStatusFace?) {
        guard let watch, let next, next.sharesTimerOrder(with: watch) else {
            finishFocusTransition()
            return
        }
        let target = next.focusAmounts
        guard target != watch.focusAmounts else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            finishFocusTransition()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        // A second shortcut press continues from the widths already on screen.
        let start = focusTransition?.amounts(at: now) ?? watch.focusAmounts
        focusTransition = .init(from: start, to: target, start: now)
        guard focusTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated { self.draw() }
        }
        focusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishFocusTransition() {
        focusTransition = nil
        focusTimer?.invalidate()
        focusTimer = nil
    }

    private func configureInput() {
        guard let button = item.button else { return }
        if #available(macOS 27.0, *) { item.expandedInterfaceDelegate = self }
        button.setAccessibilityCustomActions(enabledModules.map { part in
            let name = switch part {
            case .network: "打开网络状况"
            case .hearing: "打开环境音面板"
            case .stopwatch: "打开秒表面板"
            case .system: "打开系统状态"
            case .desktop: "打开桌面助手"
            case .prompts: "打开提示词助手"
            }
            return NSAccessibilityCustomAction(name: name) { [weak self] in
                guard let self, let (frame, screen) = location(at: nil) else { return false }
                if visiblePanel == part { WindowPresentation.shared.raiseOpenWindows() }
                else { showPanel(part, at: frame, on: screen) }
                return true
            }
        } + [NSAccessibilityCustomAction(name: "打开总菜单") { [weak self] in
            self?.openMainMenu()
            return true
        }])
        button.target = self
        button.action = #selector(pressed(_:))
        button.sendAction(on: [.leftMouseDown, .rightMouseUp])
        button.setAccessibilityLabel(enabledModules.isEmpty ? "状态栏扩展" : enabledModules.map { $0 == .stopwatch ? "StopWatch" : $0.title }.joined(separator: "、"))
        NSAccessibility.post(element: button, notification: .layoutChanged)
    }

    private func updateAccessibility() {
        guard let button = item.button else { return }
        let parts = enabledModules.compactMap { part -> String? in
            switch part {
            case .hearing: hearing.map { "监听环境音，" + $0.title }
            case .network: face.accessibilityValue
            case .stopwatch: watch.map { "StopWatch，" + $0.accessibilityValue }
            case .system: systemFace?.spoken
            case .desktop: "桌面助手"
            case .prompts: "提示词助手"
            }
        }
        button.setAccessibilityValue(parts.joined(separator: "。"))
        button.setAccessibilityHelp(enabledModules.isEmpty ? "点击打开状态栏扩展菜单。" : isSplit ? "悬停预览，左键打开对应面板。右键点击任意位置打开状态栏扩展菜单。" : face.accessibilityHelp)
    }

    @objc private func pressed(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseDown || event.type == .rightMouseUp else {
            openMainMenu()
            return
        }
        // AppKit can deliver a secondary action with an event centered on the
        // active button, even when the pointer clicked a different replica.
        let point = NSEvent.mouseLocation
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) else { return }
            let replica = location(at: point)?.0
            // System items can shift on a crowded display. Use the actual click
            // as the anchor if the projected button does not cover it.
            let frame = StatusPanelGeometry.menuAnchor(at: point, replica: replica, visibleFrame: screen.visibleFrame)
            if menuOpen { closeMenuFromStatusItem() }
            else { showMainMenu(at: frame, on: screen, afterTracking: true) }
        } else if let (frame, screen) = location(at: point) {
            primaryClick(at: point, in: frame, on: screen)
        }
    }

    private func openMainMenu() {
        guard let (frame, screen) = location(at: nil) else { return }
        showMainMenu(at: frame, on: screen)
    }

    func showMainMenu(at frame: NSRect, on screen: NSScreen, afterTracking: Bool = false) {
        WindowPresentation.shared.raiseOpenWindows()
        guard afterTracking else { presentMainMenu(at: frame, on: screen); return }
        let token = UUID()
        pendingMenuOpen = token
        // Let AppKit finish closing its previous menu session before reopening.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, pendingMenuOpen == token else { return }
            pendingMenuOpen = nil
            presentMainMenu(at: frame, on: screen)
        }
    }

    func panelVisibilityChanged(_ part: Region, visible: Bool) {
        if visible { visiblePanel = part }
        else if visiblePanel == part { visiblePanel = nil }
        if !switchingPanels { synchronizeHighlight() }
    }

    func handlePanelStatusClick(_ event: NSEvent) -> Bool {
        // WindowServer tracks primary clicks during a native expanded session.
        // Secondary clicks continue to arrive as regular status button actions.
        guard #available(macOS 27.0, *), item.expandedInterfaceSession != nil,
              event.type == .leftMouseDown, panelVisible, let point = Self.primaryClickPoint(of: event),
              containsButton(at: point), let (frame, screen) = location(at: point) else { return false }
        primaryClick(at: point, in: frame, on: screen)
        return true
    }

    private func synchronizeHighlight() {
        guard !removed else { return }
        let open = panelVisible || (menuOpen && !menuOnAnotherScreen)
        if open != usesNativeHighlight {
            usesNativeHighlight = open
            draw()
        }
        if #available(macOS 27.0, *), let session = item.expandedInterfaceSession {
            if !open { session.cancel() }
        } else {
            item.button?.highlight(open)
            // Momentary button tracking clears its pressed appearance on mouse-up.
            DispatchQueue.main.async { [weak self] in
                guard let self, !removed else { return }
                item.button?.highlight(panelVisible || (menuOpen && !menuOnAnotherScreen))
            }
        }
    }

    private func presentMainMenu(at frame: NSRect, on screen: NSScreen) {
        guard let commandPanel, !removed, !menuOpen, NSScreen.screens.contains(screen) else { return }
        pendingMenuOpen = nil
        menuOpen = true
        OperationFeedback.menuScreen = screen
        menuOnAnotherScreen = buttonLocation()?.screen != screen
        if let visiblePanel { onClosePanel?(visiblePanel) }
        // Leave the system status-item session before showing the independent window.
        if #available(macOS 27.0, *) { item.expandedInterfaceSession?.cancel() }
        onMainMenuVisibilityChanged?(true)
        synchronizeHighlight()
        commandPanel.present(under: frame, on: screen)
    }

    func dismissMainMenu() {
        pendingMenuOpen = nil
        guard menuOpen else { return }
        menuOpen = false
        menuOnAnotherScreen = false
        commandPanel?.hide()
        onMainMenuVisibilityChanged?(false)
        if !switchingPanels { synchronizeHighlight() }
    }

    private func closeMenuFromStatusItem() {
        WindowPresentation.shared.raiseOpenWindows()
        dismissMainMenu()
    }

    func handleMenuPointer(_ event: NSEvent) -> Bool {
        guard menuOpen, let commandPanel else { return false }
        // Sample the position carried by this event, which can differ from the live cursor.
        let point: NSPoint
        if let location = event.cgEvent?.location, let primary = NSScreen.screens.first {
            point = NSPoint(x: location.x, y: primary.frame.maxY - location.y)
        } else {
            point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
        }
        switch event.type {
        case .mouseMoved: commandPanel.trackPointer(at: point)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: commandPanel.dismissForClick(at: point)
        default: break
        }
        return true
    }

    private static func primaryClickPoint(of event: NSEvent) -> NSPoint? {
        guard event.type == .leftMouseDown || event.type == .leftMouseUp,
              !event.modifierFlags.contains(.control),
              let point = event.cgEvent?.location, let primary = NSScreen.screens.first else { return nil }
        return NSPoint(x: point.x, y: primary.frame.maxY - point.y)
    }

    func primaryClick(at point: NSPoint, in frame: NSRect, on screen: NSScreen) {
        guard let part = target(at: point, in: frame) else { showMainMenu(at: frame, on: screen, afterTracking: true); return }
        showPanel(part, at: frame, on: screen)
    }

    func openPanelFromShortcut(_ part: Region) {
        guard visiblePanel != part else { WindowPresentation.shared.raiseOpenWindows(); return }
        if let (frame, screen) = location(at: NSEvent.mouseLocation) ?? buttonLocation() {
            showPanel(part, at: frame, on: screen)
        }
    }

    private func showPanel(_ part: Region, at frame: NSRect, on screen: NSScreen) {
        guard let anchor = region(part, of: frame) else { return }
        WindowPresentation.shared.raiseOpenWindows()
        switchingPanels = true
        dismissMainMenu()
        if let visiblePanel, visiblePanel != part { onClosePanel?(visiblePanel) }
        onTogglePanel?(part, anchor, screen)
        switchingPanels = false
        synchronizeHighlight()
    }

    func hoverSample(at point: CGPoint) -> StatusHover.Sample {
        guard !removed, !isOpeningMenu, item.isVisible, NSEvent.pressedMouseButtons == 0,
              let screen = NSScreen.screens.first(where: { StatusHover.contains(point, on: $0.frame) }),
              point.y >= screen.frame.maxY - 48 else { return .outside }
        // During reveal the button's window can still be offscreen. Only retry
        // unknown geometry at the top edge where macOS actually reveals the bar.
        guard let (button, source) = buttonLocation() else {
            return point.y >= screen.frame.maxY - 4 ? .revealing : .outside
        }
        guard source == screen || NSScreen.screensHaveSeparateSpaces else { return .outside }
        guard let window = item.button?.window else { return .revealing }
        return hoverSample(at: point, on: screen, button: (button, source.frame, window.windowNumber)) { point, screen, number in
            window.isVisible && StatusHover.menuBarContains(point, on: screen, statusButtonWindowNumber: number)
        }
    }

    func hoverSample(at point: CGPoint, on screen: NSScreen,
                     button: (frame: CGRect, screen: CGRect, windowNumber: Int),
                     menuBarContains: (CGPoint, NSScreen, Int) -> Bool) -> StatusHover.Sample {
        let frame: CGRect
        if button.screen == screen.frame {
            frame = button.frame
        } else {
            guard let projected = StatusPanelShell.replicaFrame(of: button.frame, from: button.screen, to: screen.frame,
                                                               topRightArea: screen.auxiliaryTopRightArea) else { return .outside }
            frame = projected
        }
        // Extend only hover into the top padding. Clicks and panel anchors
        // continue to use the button's actual layout.
        let hitPoint = point.y >= frame.maxY ? CGPoint(x: point.x, y: frame.midY) : point
        guard let module = target(at: hitPoint, in: frame), let anchor = region(module, of: frame) else {
            return .outside
        }
        // Only the frame changes across displays. All replicas share the same AppKit proxy.
        guard menuBarContains(point, screen, button.windowNumber) else { return .revealing }
        return .visible(.init(module: module, anchor: anchor, screen: screen))
    }

    private func buttonLocation() -> (frame: NSRect, screen: NSScreen)? {
        guard !removed, let button = item.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(frame) }) else { return nil }
        return (frame, screen)
    }

    private func location(at point: NSPoint?, preferred: NSScreen? = nil) -> (NSRect, NSScreen)? {
        guard let (frame, source) = buttonLocation() else { return nil }
        let screens = NSScreen.screens
        let destination = preferred ?? point.flatMap { point in screens.first(where: { $0.frame.contains(point) }) }
        guard let destination, source != destination else { return (frame, source) }
        guard let projected = StatusPanelShell.replicaFrame(of: frame, from: source.frame, to: destination.frame,
                                                       topRightArea: destination.auxiliaryTopRightArea)
        else { return nil }
        return (projected, destination)
    }
}

@available(macOS 27.0, *)
extension StatusEntry: @preconcurrency NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        // Route the initiating click even when another panel is visible.
        guard let (frame, screen) = location(at: NSEvent.mouseLocation) else { return }
        let event = NSApp.currentEvent
        let openedBySecondaryClick = NSEvent.modifierFlags.contains(.control) ||
            event?.type == .rightMouseDown || event?.type == .rightMouseUp
        let part = target(at: NSEvent.mouseLocation, in: frame)
        if !openedBySecondaryClick, let part {
            showPanel(part, at: frame, on: screen)
        } else {
            // Allow AppKit to finish delivering the expanded-session callback.
            DispatchQueue.main.async { [weak self] in
                guard let self, item.expandedInterfaceSession === session else { return }
                if menuOpen { closeMenuFromStatusItem() }
                else { showMainMenu(at: frame, on: screen) }
            }
        }
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        // AppKit can end menu-bar tracking while a click-opened panel is still
        // in use. The panel shell owns dismissal and reports when to clear the highlight.
        if !switchingPanels { synchronizeHighlight() }
    }
}
