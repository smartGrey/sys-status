import AppKit

@MainActor
final class NetworkPanel {
    private let wirelessReader = WirelessReader()
    private var wireless = WirelessLink()
    private var wirelessSampling: Task<Void, Never>?
    private var association: WirelessAssociationObserver?
    private let bandwidth: BandwidthTest
    private let popUpSiteMenu: (NSMenu, NSView) -> Void
    private var activeSiteMenu: NSMenu?
    private var lastSiteMenuEvents: ClosedRange<TimeInterval>?
    var displaySettings = NetworkDisplaySettings() {
        didSet { if anchor != nil { card.setDisplaySettings(displaySettings) } }
    }
    var saveDisplaySettings: ((NetworkDisplaySettings) -> Bool)?
    private var displayPopover: NSPopover?
    var keepOpen: (() -> Void)?
    var bandwidthBusyChanged: ((Bool) -> Void)?

    init(bandwidth: BandwidthTest = BandwidthTest(),
         popUpSiteMenu: @escaping (NSMenu, NSView) -> Void = { menu, button in
             let point = NSPoint(x: button.bounds.minX, y: button.isFlipped ? button.bounds.maxY : button.bounds.minY)
             menu.popUp(positioning: nil, at: point, in: button)
         }) {
        self.bandwidth = bandwidth
        self.popUpSiteMenu = popUpSiteMenu
        bandwidth.changed = { [weak self] in self?.bandwidthChanged() }
    }

    isolated deinit { wirelessSampling?.cancel() }

    private func bandwidthChanged() {
        if bandwidth.state == .idle { association = nil }
        bandwidthBusyChanged?(bandwidth.busy)
        if anchor != nil { card.showDiagnostics(wireless, bandwidth.state) }
    }

    func networkChanged() {
        wireless = WirelessLink()
        bandwidth.invalidate()
        if anchor != nil {
            card.showDiagnostics(wireless, bandwidth.state)
            observeWireless()
        }
    }

    private func observeWireless() {
        wirelessSampling?.cancel()
        wirelessSampling = Task { [weak self, wirelessReader] in
            while !Task.isCancelled {
                let reading = await wirelessReader.read(previousBars: self?.wireless.bars)
                guard !Task.isCancelled, let self else { return }
                if reading != wireless {
                    wireless = reading
                    card.showDiagnostics(reading, bandwidth.state)
                }
                do { try await Task.sleep(for: .seconds(3), tolerance: .milliseconds(300)) } catch { return }
            }
        }
    }

    private func toggleBandwidthTest() {
        if bandwidth.busy { bandwidth.cancel(); return }
        keepOpen?()
        association = association ?? WirelessAssociationObserver { [weak self] in self?.networkChanged() }
        bandwidth.start()
    }

    private var connectivity = ConnectivityState()
    private var anchor: NSRect?
    private weak var screen: NSScreen?
    private var window: StatusPanelWindow?
    private lazy var card: HoverCard = {
        let card = HoverCard()
        card.measureBandwidth = { [weak self] in self?.toggleBandwidthTest() }
        card.probeNow = { [weak self] in self?.probeNow?() }
        card.togglePin = { [weak self] in self?.window?.togglePinned?() }
        card.openDisplaySettings = { [weak self] in self?.showDisplaySettings(from: $0) }
        card.openSettings = { [weak self] in self?.configure?(self?.window?.screen) }
        card.toggleSites = { [weak self] value in
            guard let self else { return }
            if setShowAllSites?(value) == true { showAllSites = value }
            layout()
        }
        card.openSite = { [weak self] id, view in self?.presentSite(id, from: view) }
        return card
    }()
    var configure: ((NSScreen?) -> Void)?
    var showAllSites = false
    var setShowAllSites: ((Bool) -> Bool)?
    var withSiteMenu: ((String, (NSMenu) -> Void) -> Void)?
    var readTimeline: () -> ProbeTimeline = { ProbeTimeline() }
    var probeNow: (() -> Void)?
    var setTooltip: ((String?) -> Void)?

    var panelContent: PanelContent {
        PanelContent(show: { [weak self] anchor, screen, _ in self?.show(under: anchor, on: screen) },
                     close: { [weak self] in self?.close() }, follow: { [weak self] rect, screen in
            self?.anchor = rect
            self?.screen = screen
            self?.layout()
        })
    }
    private func showDisplaySettings(from button: NSButton) {
        if let displayPopover, displayPopover.isShown {
            displayPopover.performClose(nil)
            return
        }
        keepOpen?()
        let editor = NetworkDisplayEditor(settings: displaySettings) { [weak self] in
            self?.saveDisplaySettings?($0) ?? false
        }
        let popover = NSPopover()
        popover.animates = false
        popover.behavior = .transient
        popover.contentViewController = editor
        popover.delegate = editor
        displayPopover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func presentSite(_ id: String, from view: NSView) {
        guard activeSiteMenu == nil else { return }
        withSiteMenu?(id) { menu in
            let started = ProcessInfo.processInfo.systemUptime
            activeSiteMenu = menu
            card.trackingSiteID = id
            defer {
                lastSiteMenuEvents = started...ProcessInfo.processInfo.systemUptime
                activeSiteMenu = nil
                card.trackingSiteID = nil
                layout()
            }
            keepOpen?()
            OperationFeedback.menuScreen = view.window?.screen
            popUpSiteMenu(menu, view)
        }
    }

    func ownsSiteMenuEvent(_ event: NSEvent) -> Bool {
        // Pointer monitors can receive a menu click after AppKit has stopped tracking.
        activeSiteMenu != nil || lastSiteMenuEvents?.contains(event.timestamp) == true
    }

    func refreshTiming() {
        if anchor != nil { card.setTimeline(readTimeline()) }
    }
    func update(_ state: ConnectivityState) {
        guard connectivity != state else { return }
        connectivity = state
        if anchor != nil { layout() } else { setTooltip?(state.hoverTooltip) }
    }
    private func show(under rect: NSRect, on screen: NSScreen) -> StatusPanelWindow {
        self.screen = screen
        anchor = rect
        let window = window ?? makePanel()
        self.window = window
        card.setDisplaySettings(displaySettings)
        layout()
        card.setTimeline(readTimeline())
        card.showDiagnostics(wireless, bandwidth.state)
        observeWireless()
        card.setVisible(true)
        setTooltip?(nil)
        return window
    }
    private func close() {
        activeSiteMenu?.cancelTrackingWithoutAnimation()
        displayPopover?.close()
        displayPopover = nil
        wirelessSampling?.cancel()
        wirelessSampling = nil
        wireless = WirelessLink()
        card.setVisible(false)
        window?.orderOut(nil)
        anchor = nil
        setTooltip?(connectivity.hoverTooltip)
    }
    private func layout() {
        guard let window, let anchor, let screen = (window.isMovable ? window.screen : nil) ?? screen else { return }
        let bounds = screen.visibleFrame
        let height = window.isMovable ? bounds.height : StatusPanelGeometry.top(under: anchor, within: bounds) - bounds.minY
        card.showAllSites = showAllSites
        let size = card.update(connectivity, availableHeight: height, availableWidth: bounds.width)
        let frame = window.isMovable ? StatusPanelGeometry.pinnedFrame(size: size, previous: window.frame, within: bounds)
            : StatusPanelGeometry.frame(size: size, under: anchor, within: bounds)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }
    private func makePanel() -> StatusPanelWindow {
        let window = StatusPanelWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
        window.title = "网络状况"
        window.isMovable = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        window.acceptsMouseMovedEvents = true
        window.becomesKeyOnlyIfNeeded = true
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.protectsInteraction = { [weak self] in
            self?.card.trackingSiteID != nil || self?.displayPopover?.isShown == true
        }
        window.contentView = card
        window.pinChanged = { [weak card] in card?.setPinned($0) }
        return window
    }
}
