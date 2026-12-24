import SwiftUI

/// Use one opaque path over a clear window. No rectangular backdrop blur or window shadow.
private final class QuickSurface: NSView {
    private let radius: CGFloat
    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isOpaque: Bool { false }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        let rect = bounds.insetBy(dx: pixel / 2, dy: pixel / 2)
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor(
            srgbRed: dark ? 0.145 : 0.985, green: dark ? 0.15 : 0.985,
            blue: dark ? 0.165 : 0.992, alpha: 1
        ).setFill()
        shape.fill()
        NSColor.labelColor.withAlphaComponent(dark ? 0.26 : 0.28).setStroke()
        shape.lineWidth = pixel
        shape.stroke()
    }

    static func configure(_ panel: NSPanel) {
        panel.hidesOnDeactivate = false
        panel.worksWhenModal = true
        panel.level = .init(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
    }
}

private final class Query: NSTextView {
    weak var owner: PromptQuickPanel?
    private var composing = false
    override var needsPanelToBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        guard !hasMarkedText() else { super.keyDown(with: event); return }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == .shift, event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { owner?.choose(copyOnly: true) }
            return
        }
        if flags.isEmpty {
            switch event.keyCode {
            case 125, 126:
                owner?.moveSelection(event.keyCode == 125 ? 1 : -1)
                return
            case 36, 48, 76:
                if !event.isARepeat { owner?.choose() }
                return
            case 53:
                owner?.finish?(nil, false)
                return
            default: break
            }
        }
        super.keyDown(with: event)
    }
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composing = true
        owner?.beginComposition()
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        composing = false
    }
    override func didChangeText() {
        super.didChangeText()
        if !composing && !hasMarkedText() { owner?.queryChanged() }
    }
    override func unmarkText() {
        super.unmarkText()
        if !composing { owner?.queryChanged() }
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            ("搜索提示词" as NSString).draw(
                at: NSPoint(x: 5, y: 4),
                withAttributes: [
                    .foregroundColor: NSColor.labelColor.withAlphaComponent(0.62),
                    .font: NSFont.systemFont(ofSize: 17),
                ])
        }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "a": selectAll(nil)
            case "x": cut(nil)
            case "c": copy(nil)
            case "v": pasteAsPlainText(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class PromptQuickPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    let search: PromptReferenceSearch
    let preview: PromptQuickPreview
    var finish: ((UUID?, Bool) -> Void)?
    private let anchors = NSMapTable<NSUUID, NSView>.strongToWeakObjects()
    private let resultsFrame = NSRect(x: 9, y: 43, width: 452, height: 215)
    private var lastPointer: CGPoint?
    private var hovered: UUID?
    private var dwell: Task<Void, Never>?
    private let query = Query()
    private let hint = NSTextField(labelWithString: "")
    private let info = NSImageView(frame: NSRect(x: 20, y: 12, width: 14, height: 14))
    private let tips = NSTextField(labelWithString: "")
    private var clicks: Any?
    private var localClicks: Any?
    private var showing = false

    init(owner: PromptController) {
        search = PromptReferenceSearch(owner: owner)
        preview = PromptQuickPreview(owner: owner)
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 322),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        acceptsMouseMovedEvents = true
        allowsToolTipsWhenApplicationIsInactive = true
        title = "快速取用提示词"
        QuickSurface.configure(self)
        let surface = QuickSurface(radius: 17)
        contentView = surface
        let icon = NSImageView(frame: NSRect(x: 19, y: 284, width: 20, height: 20))
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        surface.addSubview(icon)
        query.owner = self
        query.isRichText = false
        query.drawsBackground = false
        query.font = .systemFont(ofSize: 17)
        query.isAutomaticQuoteSubstitutionEnabled = false
        query.isAutomaticTextReplacementEnabled = false
        query.isAutomaticSpellingCorrectionEnabled = false
        query.textContainerInset = NSSize(width: 0, height: 4)
        query.maxSize = NSSize(width: 64000, height: 32)
        query.textContainer?.widthTracksTextView = false
        query.textContainer?.containerSize = .init(width: 64000, height: 32)
        query.isHorizontallyResizable = true
        query.isVerticallyResizable = false
        query.frame = NSRect(x: 0, y: 0, width: 402, height: 32)
        query.setAccessibilityLabel("搜索提示词")
        let scroll = NSScrollView(frame: NSRect(x: 46, y: 277, width: 402, height: 32))
        scroll.drawsBackground = false
        scroll.documentView = query
        surface.addSubview(scroll)
        for y in [266, 34] {
            let line = NSBox(frame: NSRect(x: 0, y: y, width: 470, height: 1))
            line.boxType = .separator
            surface.addSubview(line)
        }
        let results = NSHostingView(
            rootView: PromptReferenceRows(search: search, quickAnchors: anchors) { [weak self] id in
                guard let self, !self.query.hasMarkedText() else { return }
                self.search.select(id)
                self.choose()
            })
        results.sizingOptions = []
        results.frame = resultsFrame
        results.addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        surface.addSubview(results)
        info.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        info.contentTintColor = .secondaryLabelColor
        info.setAccessibilityElement(false)
        info.isHidden = true
        surface.addSubview(info)
        hint.frame = NSRect(x: 20, y: 8, width: 134, height: 18)
        tips.frame = NSRect(x: 154, y: 8, width: 296, height: 18)
        tips.alignment = .right
        for label in [hint, tips] {
            label.font = .systemFont(ofSize: 11.5)
            label.textColor = .secondaryLabelColor
            surface.addSubview(label)
        }
    }

    fileprivate func beginComposition() {
        cancelHover()
        if preview.shown == search.current { preview.cancelPending() }
        else { preview.dismiss() }
    }

    fileprivate func queryChanged() {
        guard showing else { return }
        cancelHover()
        search.search(query.string)
        if query.string.promptTrimmed.isEmpty { preview.dismiss() }
        else { preview.update(in: self, afterSearch: true) }
    }

    fileprivate func moveSelection(_ delta: Int) {
        cancelHover()
        search.move(delta)
        preview.update(in: self)
    }

    private func row(at point: CGPoint) -> UUID? {
        guard resultsFrame.contains(point), let views = anchors.objectEnumerator() else { return nil }
        for case let view as PromptRowAnchor.Anchor in views where view.window === self {
            let local = view.convert(point, from: nil)
            if view.bounds.contains(local), view.visibleRect.contains(local) { return view.key as UUID? }
        }
        return nil
    }

    private func hover(at point: CGPoint) {
        guard point != lastPointer else { return }
        lastPointer = point
        guard showing, !query.hasMarkedText() else { return }
        let target = row(at: point)
        guard hovered != target else { return }
        cancelHover()
        guard let id = target, preview.shown != id || search.current != id else { return }
        hovered = id
        let delay = DesktopHoverSettings().milliseconds(continuing: preview.shown != nil)
        dwell = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled, let self, showing, !query.hasMarkedText(), row(at: point) == id else { return }
            search.select(id)
            if search.current == id { preview.update(in: self) }
        }
    }

    private func cancelHover() {
        dwell?.cancel()
        dwell = nil
        hovered = nil
    }

    override func mouseExited(with event: NSEvent) {
        lastPointer = nil
        cancelHover()
    }

    // Only a real move can start a dwell. Opening the window, ranking results
    // and scrolling with the keyboard can all move a new row under a still cursor.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .mouseMoved { hover(at: event.locationInWindow) }
        if event.type == .scrollWheel { cancelHover() }
        super.sendEvent(event)
    }

    func updateStatus(_ status: PromptPasteStatus) {
        let help = status.panelHelp
        info.isHidden = help == nil
        info.toolTip = help
        hint.toolTip = help
        hint.setAccessibilityHelp(help)
        hint.stringValue = status == .ready ? "⇧↩  只复制" : status.title
        let x: CGFloat = help == nil ? 20 : info.frame.maxX + 4
        hint.frame = NSRect(x: x, y: 8, width: tips.frame.minX - x, height: 18)
        tips.stringValue = "↑ ↓  选择      ↩  " + (status == .ready ? "粘贴" : "复制") + "      Esc  取消"
    }

    func showCopyFailure() {
        tips.stringValue = "复制失败 · ↩ 重试      Esc  取消"
    }

    func present(on screen: NSScreen) {
        let area = screen.visibleFrame
        setFrameOrigin(
            .init(x: (area.midX - frame.width / 2).rounded(), y: (area.midY - frame.height / 2).rounded())
        )
        showing = true
        lastPointer = mouseLocationOutsideOfEventStream
        makeFirstResponder(query)
        makeKeyAndOrderFront(nil)
        orderFrontRegardless()
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        clicks = NSEvent.addGlobalMonitorForEvents(matching: buttons) { [weak self] _ in
            self?.finish?(nil, false)
        }
        localClicks = NSEvent.addLocalMonitorForEvents(matching: buttons) { [weak self] event in
            if event.window !== self { self?.finish?(nil, false) }
            return event
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(deactivated),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc private func deactivated() {
        if showing { finish?(nil, false) }
    }

    override func resignKey() {
        super.resignKey()
        if showing { finish?(nil, false) }
    }

    func choose(copyOnly: Bool = false) {
        guard !query.hasMarkedText(), let current = search.current else { return }
        finish?(current, copyOnly)
    }

    func dismiss() {
        showing = false
        cancelHover()
        preview.dismiss()
        if let clicks {
            NSEvent.removeMonitor(clicks)
            self.clicks = nil
        }
        if let localClicks {
            NSEvent.removeMonitor(localClicks)
            self.localClicks = nil
        }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        orderOut(nil)
    }
}
