import AppKit
import SwiftUI

/// AppKit may deliver the click that closes a native menu after tracking returns.
@MainActor
final class PanelMenuTracking {
    private var interval: ClosedRange<TimeInterval>?
    private var menu: NSMenu?
    var isActive: Bool { menu != nil }

    func cancel() { menu?.cancelTrackingWithoutAnimation() }

    func track(_ menu: NSMenu, present: () -> Void) {
        guard !isActive else { return }
        let start = ProcessInfo.processInfo.systemUptime
        self.menu = menu
        defer {
            interval = start...ProcessInfo.processInfo.systemUptime
            self.menu = nil
        }
        present()
    }

    func owns(_ event: NSEvent) -> Bool { isActive || interval?.contains(event.timestamp) == true }
}

/// Each status region owns one copy of its content. StatusPanelShell owns its presentation lifetime.
@MainActor
struct PanelContent {
    var show: (NSRect, NSScreen, Bool) -> StatusPanelWindow?
    var close: () -> Void
    var follow: (NSRect, NSScreen) -> Void
    var isEditing: () -> Bool = { false }
}

@MainActor
class StatusPanelWindow: NSPanel {
    var togglePinned: (() -> Void)?
    var beginPinning: (() -> Void)?
    var keepPreviewOpen: (() -> Void)?
    var dismissPanel: (() -> Void)?
    var pinChanged: ((Bool) -> Void)?
    var protectsInteraction: () -> Bool = { false }
    var willResizePanel: (() -> Void)?
    var pinsOnFill = false
    // A reused panel can next open on a different display. Keep the restore
    // frame local to this presentation, independent of AppKit's zoom history.
    private(set) var frameBeforeFill: NSRect?
    private var animatingFill = false
    var hasActiveTextInput: Bool {
        // AppKit keeps the first responder across orderOut. A reused hover
        // preview can still reference the previous editor without receiving input.
        isKeyWindow && (firstResponder as? NSTextView)?.isEditable == true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { dismissPanel?() }

    override func orderOut(_ sender: Any?) {
        frameBeforeFill = nil
        BackgroundCursor.end(in: self)
        super.orderOut(sender)
    }

    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval {
        animatingFill ? 0.16 : super.animationResizeTime(newFrame)
    }

    func toggleFill() {
        guard let screen, !animatingFill, !inLiveResize, attachedSheet == nil, !protectsInteraction() else { return }
        keepPreviewOpen?()
        willResizePanel?()
        let previous = frameBeforeFill
        if previous == nil && pinsOnFill { beginPinning?() }
        frameBeforeFill = previous == nil ? frame : nil
        // AppKit sends both live-resize delegate callbacks inside animated setFrame.
        // Neither callback should pin the panel or persist the temporary size.
        animatingFill = isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        defer { animatingFill = false }
        setFrame(previous ?? screen.visibleFrame, display: true, animate: animatingFill)
    }

    func resumeFill(restoring previous: NSRect, on screen: NSScreen) {
        let area = screen.visibleFrame
        frameBeforeFill = StatusPanelGeometry.pinnedFrame(size: previous.size, previous: previous, within: area)
        if frame != area {
            willResizePanel?()
            setFrame(area, display: true)
        }
    }

    func beginUserResize() {
        guard !animatingFill else { return }
        willResizePanel?()
        frameBeforeFill = nil
        beginPinning?()
    }

    var userResizedSize: NSSize? { animatingFill || frameBeforeFill != nil ? nil : frame.size }

    fileprivate func restoreForDrag(from start: NSPoint, to point: NSPoint) {
        guard let previous = frameBeforeFill else { return }
        willResizePanel?()
        frameBeforeFill = nil
        let rect = StatusPanelGeometry.draggedFrame(size: previous.size, filled: frame, from: start, to: point)
        setFrame(rect, display: true)
    }

    func place(size: NSSize, under anchor: NSRect, on screen: NSScreen, trailing: Bool = false) {
        guard frameBeforeFill == nil else { return }
        let bounds = (isMovable ? self.screen ?? screen : screen).visibleFrame.insetBy(dx: 8, dy: 0)
        let rect = isMovable ? StatusPanelGeometry.pinnedFrame(size: size, previous: frame, within: bounds)
            : StatusPanelGeometry.frame(size: size, under: anchor, within: bounds, trailing: trailing)
        if frame != rect { setFrame(rect, display: true) }
    }
}

@MainActor
final class PanelPinButton: NSButton {
    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        imagePosition = .imageOnly
        target = self
        action = #selector(pin)
        update(false)
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func pin() { (window as? StatusPanelWindow)?.togglePinned?() }
    func update(_ pinned: Bool) {
        state = pinned ? .on : .off
        isBordered = pinned
        image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: nil)
        contentTintColor = pinned ? .controlAccentColor : .secondaryLabelColor
        toolTip = pinned ? "取消固定" : "固定在最前"
        setAccessibilityLabel(toolTip)
    }
}

@MainActor
class PanelDragView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    fileprivate var doubleClick: ((NSPoint) -> Void)?
    private var start: (point: NSPoint, origin: NSPoint)?
    private var dragging = false
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragging = false
        start = (Self.screenPoint(event, in: window), window.frame.origin)
    }
    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        guard start != nil, !dragging, event.clickCount == 2, !event.modifierFlags.contains(.control) else { return }
        doubleClick?(event.locationInWindow)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start, let panel = window as? StatusPanelWindow else { return }
        let point = Self.screenPoint(event, in: panel)
        let dx = point.x - start.point.x
        let dy = point.y - start.point.y
        if !dragging {
            guard abs(dx) + abs(dy) >= 3 || (panel.isMovable && doubleClick == nil) else { return }
            dragging = true
            panel.beginPinning?()
            if panel.frameBeforeFill != nil {
                panel.restoreForDrag(from: start.point, to: point)
                self.start = (point, panel.frame.origin)
                return
            }
        }
        panel.setFrameOrigin(NSPoint(x: start.origin.x + dx, y: start.origin.y + dy))
    }
    static func screenPoint(_ event: NSEvent, in window: NSWindow) -> NSPoint {
        guard let point = event.cgEvent?.location, let primary = NSScreen.screens.first else {
            return window.convertPoint(toScreen: event.locationInWindow)
        }
        return NSPoint(x: point.x, y: primary.frame.maxY - point.y)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
}

class TrackedPanelDragView: PanelDragView, BackgroundCursorSource {
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    func backgroundCursor(at point: CGPoint) -> NSCursor? {
        // The header spans the pin and accessory controls, which own their own cursor.
        guard let root = window?.contentView, root.hitTest(convert(point, to: root.superview)) === self else { return nil }
        return .openHand
    }

    override func mouseEntered(with event: NSEvent) { BackgroundCursor.update(self, at: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { BackgroundCursor.update(self, at: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { BackgroundCursor.end(self) }
}

struct PanelDragBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> PanelDragView { PanelDragView() }
    func updateNSView(_ nsView: PanelDragView, context: Context) {}
}

/// A purely SwiftUI gesture (for example the custom threshold slider) has no NSControl.
struct PanelControlRegion: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ nsView: Marker, context: Context) {}
}

/// A shared draggable header leaves controls, text editors and scroll views in their native responder chains.
@MainActor
final class PanelChrome: NSView {
    nonisolated static let headerHeight: CGFloat = 40
    let body: NSView
    private let header = TrackedPanelDragView()
    let pin = PanelPinButton()
    private let title: NSTextField
    private let accessory: NSView?
    private let leadingControl: NSView?
    private let afterTitle: NSView?
    init(title: String, body: NSView, window: StatusPanelWindow, accessory: NSView? = nil, leadingControl: NSView? = nil,
         afterTitle: NSView? = nil, allowsTitlebarFill: Bool = false) {
        self.afterTitle = afterTitle
        self.leadingControl = leadingControl
        self.accessory = accessory
        self.body = body
        self.title = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        let material = NSVisualEffectView()
        material.material = .popover
        material.state = .active
        material.frame = bounds
        material.autoresizingMask = [.width, .height]
        addSubview(material)
        self.title.font = .systemFont(ofSize: 14, weight: .semibold)
        for view in [body, self.title, header, pin] { addSubview(view) }
        if let accessory { addSubview(accessory) }
        if let leadingControl { addSubview(leadingControl) }
        if let afterTitle { addSubview(afterTitle) }
        self.title.isHidden = title.isEmpty
        if allowsTitlebarFill {
            header.doubleClick = { [weak self, weak window] point in
                guard let self, let parent = superview, !self.title.frame.contains(convert(point, from: nil)),
                      hitTest(parent.convert(point, from: nil)) === header else { return }
                window?.toggleFill()
            }
        }
        window.pinChanged = { [weak pin] in pin?.update($0) }
        window.contentView = self
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? {
        hitTest(point, primaryClick: NSApp.currentEvent?.type == .leftMouseDown)
    }

    func hitTest(_ point: NSPoint, primaryClick: Bool) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard primaryClick, hit.isDescendant(of: body),
              !(hit is PanelDragView), !(hit is NSControl), !(hit is NSTextView) else { return hit }
        // Hosting/scroll views can return their container for a click on an embedded
        // background. Resolve only explicitly marked surfaces. Keep native controls,
        // custom gestures, scroll events and tooltip tracking on their original path.
        let local = body.convert(point, from: superview)
        var background: PanelDragView?
        func locate(in view: NSView) -> Bool {
            let point = view.convert(local, from: body)
            guard !view.isHidden, view.visibleRect.contains(point) else { return false }
            // Hosting views can report a visible rect larger than their bounds.
            // Only the actual control or drag surface should claim this point.
            if !view.bounds.contains(point), view is PanelControlRegion.Marker || view is PanelDragView {
                return false
            }
            if view is PanelControlRegion.Marker { return true }
            if let drag = view as? PanelDragView { background = drag; return false }
            return view.subviews.reversed().contains(where: locate)
        }
        return locate(in: body) ? hit : background ?? hit
    }

    override func layout() {
        super.layout()
        let h = Self.headerHeight
        header.frame = NSRect(x: 0, y: bounds.height-h, width: bounds.width, height: h)
        pin.frame = NSRect(x: bounds.width-44, y: bounds.height-h+4, width: 30, height: 28)
        var titleRight = pin.frame.minX
        if let accessory {
            let size = accessory.fittingSize
            let right = pin.frame.minX - 8
            let width = min(size.width, max(0, right - 22 - title.intrinsicContentSize.width))
            accessory.frame = NSRect(x: right - width, y: header.frame.midY - 2 - size.height / 2,
                                     width: width, height: size.height)
            titleRight = accessory.frame.minX
        }
        title.frame = NSRect(x: 16, y: header.frame.midY - 12, width: max(0, titleRight - 22), height: 20)
        if afterTitle != nil || header.doubleClick != nil {
            title.frame.size.width = min(title.frame.width, title.intrinsicContentSize.width)
        }
        if let afterTitle {
            let start = title.frame.maxX + 20
            let width = min(afterTitle.intrinsicContentSize.width, max(0, titleRight - start - 22))
            afterTitle.frame = NSRect(x: start, y: header.frame.midY - 16, width: width, height: 30)
        }
        if let leadingControl {
            let size = leadingControl.intrinsicContentSize
            leadingControl.frame = NSRect(x: 16, y: header.frame.midY - 2 - size.height/2, width: size.width, height: size.height)
        }
        body.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0,bounds.height-h))
    }
}
