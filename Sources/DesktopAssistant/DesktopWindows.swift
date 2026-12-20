import AppKit
import OSLog
import QuickLookUI

enum DesktopDisplay {
    @MainActor static func number(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
    @MainActor static func id(_ screen: NSScreen) -> String {
        let n = number(screen)
        if CGDisplayIsBuiltin(n) != 0 { return "builtin" }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(n)?.takeRetainedValue() else { return "display-\(n)" }
        return CFUUIDCreateString(nil, uuid) as String
    }
    @MainActor static func target(_ id: String) -> NSScreen? {
        NSScreen.screens.first {
            let n = number($0)
            return n != 0 && CGDisplayIsInMirrorSet(n) == 0 && (id == "main" ? CGDisplayIsMain(n) != 0 : Self.id($0) == id)
        }
    }
}

@MainActor
private final class DesktopBackground {
    static let cache: NSCache<NSString, DesktopBackground> = {
        let cache = NSCache<NSString, DesktopBackground>()
        cache.countLimit = 3
        cache.totalCostLimit = 112 * 1024 * 1024
        return cache
    }()
    let original: CGImage
    let tones: DesktopTones?
    let glassTones: DesktopTones?
    var lastBlur: (radius: Double, image: NSImage, tones: DesktopTones?)?
    init(_ original: CGImage, tones: DesktopTones?, glassTones: DesktopTones?) {
        self.original = original
        self.tones = tones
        self.glassTones = glassTones
    }
}

@MainActor
final class DesktopWindow: NSWindow {
    /// LaunchServices is public, but Mission Control's "1" argument is undocumented.
    /// Leave the toggle state to macOS. Never retry a launch that might have succeeded.
    static func toggleSystemDesktop() {
        let url = URL(fileURLWithPath: "/System/Applications/Mission Control.app", isDirectory: true)
        guard let bundle = Bundle(url: url), bundle.bundleIdentifier == "com.apple.exposelauncher",
            let executable = bundle.executableURL, FileManager.default.isExecutableFile(atPath: executable.path)
        else { return }
        let options = NSWorkspace.OpenConfiguration()
        options.arguments = ["1"]
        options.activates = false
        options.addsToRecentItems = false
        options.promptsUserIfNeeded = false
        options.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.openApplication(at: url, configuration: options, completionHandler: nil)
    }

    let board: DesktopBoard
    private let backdrop = DesktopBackdrop()
    private var background: DesktopBackground?
    private var blurTask: Task<Void, Never>?
    private var requestedBlur: Double?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func orderOut(_ sender: Any?) {
        board.controller?.hoverPreview.cancel(on: board)
        board.wallpaper.reset()
        if board.marqueeSession != nil { board.resetPointer() }
        BackgroundCursor.end(in: self)
        super.orderOut(sender)
    }

    override func sendEvent(_ event: NSEvent) {
        // These may be gone by the time the board becomes first responder.
        if event.type == .leftMouseDown, board.endingInteraction {
            board.dismissingPress = event
        }
        if board.controller?.hoverPreview.consume(event) == true { return }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type), NSApp.modalWindow == nil {
            BackgroundCursor.end(in: self)
            focusDisplay()
            if !isMainWindow { makeMain() }
            if !isKeyWindow { makeKey() }
        }
        super.sendEvent(event)
    }
    private func focusDisplay() {
        // An accessory app has no own menu bar. AppKit can grant it the key window
        // while the menu bar still belongs to an app on another display.
        if NSScreen.screensHaveSeparateSpaces, let screen, NSScreen.main != screen,
            let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first,
            !finder.isHidden, Self.canFocusDesktop(of: finder.processIdentifier),
            finder.activate()
        {
            // Complete the handoff in the original click, before field editing starts.
            NSApp.activate(ignoringOtherApps: true)
        } else if !NSApp.isActive {
            NSApp.activate()
        }
    }

    private static func canFocusDesktop(of pid: pid_t) -> Bool {
        // Don't raise a Finder window or switch to its Space.
        guard let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else { return false }
        return !windows.contains { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                window[kCGWindowLayer as String] as? Int == 0
            else { return false }
            // Finder keeps 30–33 pt menu replicas and a 64 pt icon window even with no folder open.
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: bounds)
            else { return true }
            return rect.height > 64 && rect.width > 64
        }
    }

    private(set) var displayID = ""
    private var displayFrame = CGRect.zero
    private var usable = CGRect.zero
    private var scale: CGFloat = 0
    private var backing: CGFloat = 0
    private var render: Task<Void, Never>?
    static var builtIn: NSScreen? { DesktopDisplay.target("builtin") }

    init(owner: DesktopAssistantController, screen: NSScreen) {
        board = DesktopBoard(owner: owner, quick: false)
        super.init(
            contentRect: screen.frame, styleMask: [.borderless],
            backing: .buffered, defer: false)
        level = .init(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        isMovable = false
        isReleasedWhenClosed = false
        hasShadow = false
        animationBehavior = .none
        backgroundColor = NSColor(srgbRed: 0.2, green: 0.22, blue: 0.25, alpha: 1)
        title = "桌面助手"
        appearance = NSAppearance(named: .darkAqua)
        backdrop.frame = CGRect(origin: .zero, size: screen.frame.size)
        contentView = backdrop
        board.frame = backdrop.bounds
        board.autoresizingMask = [.width, .height]
        backdrop.addSubview(board)
        board.backdrop = backdrop
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        initialFirstResponder = board
        configure(screen)
    }

    func sameDisplayGeometry(_ screen: NSScreen) -> Bool {
        displayID == DesktopDisplay.id(screen) && displayFrame == screen.frame && frame == screen.frame
            && backing == screen.backingScaleFactor
    }

    func configure(_ screen: NSScreen) {
        let key = DesktopDisplay.id(screen)
        let visible = screen.visibleFrame
        let moved = displayID != key
        let resized = frame.size != screen.frame.size || backing != screen.backingScaleFactor
        guard !sameDisplayGeometry(screen) || usable != visible else { return }
        DesktopAssistantController.log.notice("Desktop window repositioned, screenChanged=\(moved), resized=\(resized)")
        if moved || resized { board.cancelTransient() }
        displayFrame = screen.frame
        displayID = key
        backing = screen.backingScaleFactor
        usable = visible
        if frame != screen.frame { setFrame(screen.frame, display: false) }
        updateScale(force: true)
        if moved || resized { loadWallpaper(reset: moved) }
        board.reload()
    }

    func updateScale(force: Bool = false) {
        let zoom = CGFloat(board.controller?.settings.style.zoom ?? 100) / 100
        guard force || zoom != scale else { return }
        if zoom != scale, board.marqueeSession != nil { board.resetPointer() }
        scale = zoom
        board.setBoundsSize(NSSize(width: frame.width / zoom, height: frame.height / zoom))
        board.area = NSRect(
            x: (usable.minX - frame.minX) / zoom, y: (frame.maxY - usable.maxY) / zoom,
            width: usable.width / zoom, height: usable.height / zoom)
    }

    @objc private func accessibilityChanged() {
        updateMaterial()
    }

    func updateMaterial() {
        board.needsDisplay = true
        defer { board.syncGlass() }
        let style = board.controller?.displayStyle ?? .init()
        let radius: Double? = style.material == .adjustable && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            ? style.blur : nil
        guard radius != requestedBlur else { return }
        blurTask?.cancel()
        requestedBlur = radius
        guard let background, let radius else {
            board.blurredWallpaper = nil
            board.blurredTones = nil
            return
        }
        if let last = background.lastBlur, last.radius == radius {
            board.blurredWallpaper = last.image
            board.blurredTones = last.tones
            return
        }
        let original = background.original
        let size = frame.size
        blurTask = Task { [weak self] in
            // Combine successive slider events, and never decode the wallpaper again for a blur change.
            try? await Task.sleep(for: .milliseconds(55))
            guard !Task.isCancelled else { return }
            let (result, tones) = await Task.detached(priority: .userInitiated) {
                let image = DesktopWallpaperStore.blur(original, points: radius, width: size.width)
                return (image, radius > 0 ? image.flatMap(DesktopTones.init) : nil)
            }.value
            guard !Task.isCancelled, let self, self.background === background, let result else { return }
            let image = NSImage(cgImage: result, size: size)
            background.lastBlur = (radius, image, tones)
            board.blurredTones = tones
            board.syncGlass()
            board.blurredWallpaper = image
            board.needsDisplay = true
        }
    }

    private func displayBackground(_ source: DesktopBackground?) {
        background = source
        backdrop.wallpaper = source.map { NSImage(cgImage: $0.original, size: frame.size) }
        backdrop.tones = source?.tones
        backdrop.glassTones = source?.glassTones
        board.blurredTones = nil
        board.localInks.removeAll()
        board.darkLabels.removeAll()
        board.blurredWallpaper = nil
        requestedBlur = nil
        updateMaterial()
    }

    func loadWallpaper(reset: Bool = false) {
        render?.cancel()
        if reset { displayBackground(nil) }
        let size = frame.size
        guard let url = board.controller?.wallpapers.current(displayID) else {
            displayBackground(nil)
            return
        }
        let factor = backing
        let token = "\(url.path)@\(size.width)x\(size.height)x\(factor)" as NSString
        if let cached = DesktopBackground.cache.object(forKey: token) {
            displayBackground(cached)
            return
        }
        render = Task { [weak self] in
            let (original, tones, glassTones) = await Task.detached(priority: .utility) {
                let original = DesktopWallpaperStore.render(url, size: size, scale: factor)
                // Estimate the diffusion of clear glass without sampling the screen.
                let soft = original.flatMap { DesktopWallpaperStore.blur($0, points: 14, width: size.width) }
                return (original, original.flatMap(DesktopTones.init), soft.flatMap(DesktopTones.init))
            }.value
            guard !Task.isCancelled, let self, let original else { return }
            let cached = DesktopBackground(original, tones: tones, glassTones: glassTones)
            DesktopBackground.cache.setObject(cached, forKey: token, cost: original.bytesPerRow * original.height)
            displayBackground(cached)
        }
    }
}

extension DesktopAssistantController {
    @objc func switchDesktop(_ sender: NSSegmentedControl) {
        keepPanelOpen?()
        if (sender.selectedSegment == 1) != revealed { toggleReveal() }
    }

    var panelContent: PanelContent {
        PanelContent(
            show: { [weak self] anchor, screen, _ in
                guard let self, settings.enabled else { return nil }
                let panel = DesktopQuickPanel(
                    contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered,
                    defer: false)
                panel.isReleasedWhenClosed = false
                panel.isMovable = false
                panel.isOpaque = false
                panel.hasShadow = true
                panel.backgroundColor = .clear
                panel.hidesOnDeactivate = false
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
                panel.animationBehavior = .none
                panel.title = "桌面助手"
                panelGroup = nil
                let board = DesktopBoard(owner: self, quick: true)
                let settingsButton = NSButton(
                    image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "桌面助手设置")!,
                    target: self, action: #selector(showSettings))
                settingsButton.isBordered = false
                settingsButton.toolTip = "桌面助手设置"
                let reveal = DesktopModeControl(
                    labels: ["助手", "原生"], trackingMode: .selectOne, target: self, action: #selector(switchDesktop(_:)))
                reveal.segmentStyle = .rounded
                reveal.selectedSegment = revealed ? 1 : 0
                reveal.setAccessibilityLabel("切换桌面")
                for i in 0...1 { reveal.setWidth(50, forSegment: i) }
                board.revealButton = reveal
                let controls = NSStackView(views: [reveal, settingsButton])
                controls.spacing = 9
                let chrome = PanelChrome(title: "桌面助手", body: board, window: panel, accessory: controls)
                panel.contentView = chrome
                panel.appearance = NSAppearance(named: .darkAqua)
                panel.initialFirstResponder = board
                panel.protectsInteraction = { [weak self, weak board] in
                    board?.interacting == true || self?.menuTracking.isActive == true
                }
                quick = panel
                quickBoard = board
                panel.owner = self
                panel.delegate = panel
                panel.position(anchor, screen)
                chrome.layoutSubtreeIfNeeded()
                board.reload()
                return panel
            },
            close: { [weak self] in
                self?.hoverPreview.cancel()
                self?.quickBoard?.cancelTransient()
                self?.quick?.orderOut(nil)
                self?.quick = nil
                self?.quickBoard = nil
                self?.flush()
            },
            follow: { [weak self] rect, screen in
                (self?.quick as? DesktopQuickPanel)?.position(rect, screen)
            }, isEditing: { [weak self] in self?.quickBoard?.interacting == true })
    }

    func showQuickLook(_ item: DesktopItem) {
        hoverPreview.cancel()
        guard validated(item) != nil else { return }
        if let preview, preview.isVisible {
            preview.closePreview()
            return
        }
        let panel = DesktopPreview()
        preview = panel
        panel.present(item.url)
    }
}

private final class DesktopModeControl: NSSegmentedControl {
    override var intrinsicContentSize: NSSize { NSSize(width: 106, height: 28) }
    override func draw(_ dirtyRect: NSRect) {
        DesktopPalette.color(0x121419, 0.62).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14).fill()
        let w = bounds.width / 2
        for i in 0...1 {
            let selected = i == selectedSegment
            let r = CGRect(x: CGFloat(i) * w + 2, y: 2, width: w - 4, height: bounds.height - 4)
            if selected {
                DesktopPalette.color(0xC4E1FF).setFill()
                NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
            }
            let title = NSAttributedString(
                string: label(forSegment: i) ?? "",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: selected ? DesktopPalette.color(0x102737) : NSColor.white.withAlphaComponent(0.82),
                ])
            title.draw(at: CGPoint(x: r.midX - title.size().width / 2, y: r.midY - title.size().height / 2))
        }
    }
}

private final class DesktopQuickPanel: StatusPanelWindow, NSWindowDelegate {
    override func sendEvent(_ event: NSEvent) {
        if owner?.hoverPreview.consume(event) == true { return }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) { BackgroundCursor.end(in: self) }
        super.sendEvent(event)
    }
    weak var owner: DesktopAssistantController?
    func position(_ anchor: CGRect, _ screen: NSScreen) {
        guard !inLiveResize, let owner else { return }
        let area = (isMovable ? self.screen ?? screen : screen).visibleFrame
        let maxSize = CGSize(width: min(720, area.width - 16), height: min(960, area.height - 8))
        contentMinSize = CGSize(width: min(340, maxSize.width), height: min(360, maxSize.height))
        contentMaxSize = maxSize
        let size = owner.settings.panelSize
        place(
            size: CGSize(
                width: min(maxSize.width, max(contentMinSize.width, size.width)),
                height: min(maxSize.height, max(contentMinSize.height, size.height))), under: anchor, on: screen)
    }
    func windowWillStartLiveResize(_ notification: Notification) { beginPinning?() }
    func windowDidChangeScreen(_ notification: Notification) {
        if let owner, let board = owner.quickBoard { owner.hoverPreview.revalidate(board) }
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        guard let owner else { return }
        var settings = owner.settings
        settings.panelSize = frame.size
        owner.persist(settings)
    }
}

final class DesktopPreview: NSPanel {
    private let display = QLPreviewView(frame: NSRect(x: 0, y: 0, width: 740, height: 520), style: .normal)!
    override var canBecomeKey: Bool { true }

    init() {
        super.init(
            contentRect: display.bounds, styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        contentView = display
        level = .floating
        center()
    }
    func present(_ url: URL) {
        title = url.lastPathComponent
        display.autostarts = true
        display.previewItem = url as NSURL
        WindowPresentation.shared.show(self, centeredOn: OperationFeedback.menu.screen)
    }
    func closePreview() {
        display.previewItem = nil
        orderOut(nil)
    }
    override func close() {
        closePreview()
        super.close()
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, [49, 53].contains(event.keyCode) {
            closePreview()
            return
        }
        super.sendEvent(event)
    }
}
