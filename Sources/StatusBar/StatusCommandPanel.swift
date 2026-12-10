import AppKit
import Carbon

/// Presents a branch of the command menu without entering AppKit's native menu tracking loop.
@MainActor
final class StatusCommandPanel: NSPanel, NSWindowDelegate {
    private let commands: NSMenu
    private let list = CommandList()
    private let scroll = CommandScrollView()
    private let margin: CGFloat = 5
    private static let submenuCrossingDelay: TimeInterval = 0.16
    private var rows: [CommandRow] = []
    private var displayedItems: [NSMenuItem] = []
    private weak var highlighted: CommandRow?
    private var submenuTimer: Timer?
    private weak var parentPanel: StatusCommandPanel?
    private var childPanel: StatusCommandPanel?
    private weak var submenuOwner: CommandRow?
    private weak var keyboardPanel: StatusCommandPanel?
    private weak var hoverPanel: StatusCommandPanel?
    private weak var hoverRow: CommandRow?
    private var lastPointer: NSPoint?
    private var root: StatusCommandPanel { parentPanel?.root ?? self }
    private var anchor = NSRect.zero
    private weak var destination: NSScreen?
    var dismiss: (() -> Void)?

    private init(menu: NSMenu, parent: StatusCommandPanel?) {
        commands = menu
        parentPanel = parent
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        delegate = self
        level = .statusBar
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        let label = parent == nil ? "状态栏扩展总菜单" : menu.title
        setAccessibilityLabel(label)

        let material = NSVisualEffectView()
        material.material = .menu
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 9
        material.layer?.masksToBounds = true
        contentView = material

        scroll.frame = material.bounds
        scroll.autoresizingMask = [.width, .height]
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .none
        material.addSubview(scroll)
        scroll.documentView = list
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateSubmenuAnchor),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.menu)
        list.setAccessibilityLabel(label)
        for name in [NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification, NSMenu.didChangeItemNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(menuChanged), name: name, object: menu)
        }
    }

    convenience init(menu: NSMenu) { self.init(menu: menu, parent: nil) }
    required init?(coder: NSCoder) { nil }
    override var canBecomeKey: Bool { parentPanel == nil }
    override var canBecomeMain: Bool { false }

    func present(under anchor: NSRect, on screen: NSScreen) {
        self.anchor = anchor
        destination = screen
        refresh()
        orderFrontRegardless()
        if parentPanel == nil {
            WindowPresentation.shared.track(self)
            makeKey()
            makeFirstResponder(nil)
            setAccessibilityFocused(true)
        }
    }

    func hide() {
        if parentPanel == nil {
            WindowPresentation.shared.untrack(self)
            cancelHover()
            lastPointer = nil
        }
        closeSubmenu()
        keyboardPanel = nil
        highlight(nil)
        destination = nil
        orderOut(nil)
    }

    override func cancelOperation(_ sender: Any?) {
        if let keyboardPanel, let parent = keyboardPanel.parentPanel { parent.closeSubmenu() }
        else { dismiss?() }
    }

    func windowDidResignKey(_ notification: Notification) {
        if parentPanel == nil, destination != nil, isVisible { dismiss?() }
    }

    func dismissForClick(at point: NSPoint) {
        if isVisible, panel(at: point) == nil { dismiss?() }
    }

    private func panel(at point: NSPoint) -> StatusCommandPanel? {
        childPanel?.panel(at: point) ?? (isVisible && frame.contains(point) ? self : nil)
    }

    private func row(at point: NSPoint) -> CommandRow? {
        let local = list.convert(convertPoint(fromScreen: point), from: nil)
        return list.visibleRect.contains(local) ? rows.first { $0.isEnabled && $0.frame.contains(local) } : nil
    }

    @objc private func menuChanged() {
        if destination != nil { refresh() }
    }

    private func refresh() {
        guard let destination else { return }
        let selected = highlighted?.item
        let items = commands.items.filter { !$0.isHidden }
        let existing = Dictionary(uniqueKeysWithValues: rows.map { (ObjectIdentifier($0.item), $0) })
        rows = items.filter { !$0.isSeparatorItem }.map { item in
            existing[ObjectIdentifier(item)] ?? CommandRow(item: item, panel: self)
        }
        if displayedItems != items {
            displayedItems = items
            list.subviews.forEach { $0.removeFromSuperview() }
            var next = rows.makeIterator()
            for item in items {
                if item.isSeparatorItem {
                    let rule = NSBox()
                    rule.boxType = .separator
                    list.addSubview(rule)
                } else if let row = next.next() {
                    list.addSubview(row)
                }
            }
        }
        for row in rows {
            row.refresh()
            (row.item as? StatusMenuToggleItem)?.dismissCommandPanel = { [weak self] in
                guard let self, isVisible, let dismiss = root.dismiss else { return false }
                dismiss()
                return true
            }
        }
        highlight(rows.first { $0.item === selected && $0.isEnabled })
        let preferredWidth = max(200, rows.map(\.preferredWidth).max() ?? 0) + margin * 2
        let width = rows.contains(where: \.showsFilePath) ? preferredWidth : min(400, preferredWidth)
        let height = CGFloat(rows.count) * 24 + CGFloat(items.count - rows.count) * 7 + 2 * margin
        let size = NSSize(width: width, height: height)
        let area = destination.visibleFrame
        let rect = if let parentPanel {
            StatusPanelGeometry.submenuFrame(size: size, beside: anchor, parent: parentPanel.frame, within: area)
        } else {
            StatusPanelGeometry.frame(size: size, under: anchor, within: area, trailing: true)
        }
        scroll.hasVerticalScroller = rect.height < height
        list.setFrameSize(NSSize(width: rect.width, height: height))
        var y = margin
        for view in list.subviews {
            let separator = view is NSBox
            view.frame = NSRect(x: margin, y: y + (separator ? 3 : 0),
                                width: max(0, rect.width - 2 * margin), height: separator ? 1 : 24)
            y += separator ? 7 : 24
        }
        if frame != rect { setFrame(rect, display: true) }
        updateSubmenuAnchor()
    }

    @objc private func updateSubmenuAnchor() {
        if let childPanel, let owner = submenuOwner,
           owner.visibleRect.intersects(owner.bounds),
           rows.contains(owner), owner.isEnabled, owner.item.submenu === childPanel.commands {
            childPanel.anchor = screenRect(for: owner)
            childPanel.refresh()
        } else {
            closeSubmenu()
        }
    }

    func trackPointer(at point: NSPoint) {
        let previous = lastPointer
        lastPointer = point
        guard isVisible, let panel = panel(at: point) else {
            cancelHover()
            highlight(submenuOwner)
            return
        }
        let row = panel.row(at: point)
        guard hoverPanel !== panel || hoverRow !== row else { return }
        cancelHover()
        hoverPanel = panel
        hoverRow = row

        panel.highlight(row)
        var branch = panel
        while let parent = branch.parentPanel {
            parent.highlight(parent.submenuOwner)
            branch = parent
        }
        if let row, panel.submenuOwner === row { return }

        let protectsSubmenu: Bool
        if let previous, let child = panel.childPanel {
            protectsSubmenu = StatusPanelGeometry.isHeadingIntoSubmenu(from: previous, to: point,
                                                                      parent: panel.frame, submenu: child.frame)
        } else {
            protectsSubmenu = false
        }
        guard protectsSubmenu else {
            panel.settleHover(on: row)
            return
        }
        // Only defer switching branches while the pointer heads into the current submenu.
        let timer = Timer(timeInterval: Self.submenuCrossingDelay, repeats: false) { [weak panel, weak row] _ in
            MainActor.assumeIsolated {
                guard let panel, panel.isVisible else { return }
                panel.settleHover(on: row)
            }
        }
        submenuTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func settleHover(on row: CommandRow?) {
        if let row, row.item.hasSubmenu { openSubmenu(for: row) }
        else { closeSubmenu() }
    }

    private func cancelHover() {
        submenuTimer?.invalidate()
        submenuTimer = nil
        hoverPanel = nil
        hoverRow = nil
    }

    private func highlight(_ row: CommandRow?) {
        guard highlighted !== row else { return }
        highlighted?.selected = false
        highlighted = row
        row?.selected = true
    }

    private func screenRect(for row: CommandRow) -> NSRect {
        convertToScreen(row.convert(row.bounds, to: nil))
    }

    private func openSubmenu(for row: CommandRow) {
        guard let menu = row.item.submenu, let destination, row.isEnabled, rows.contains(row) else { return }
        highlight(row)
        if let childPanel, submenuOwner === row, childPanel.commands === menu {
            root.keyboardPanel = childPanel
            return
        }
        closeSubmenu()
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.delegate?.menuWillOpen?(menu)
        let child = StatusCommandPanel(menu: menu, parent: self)
        childPanel = child
        submenuOwner = row
        row.setAccessibilityExpanded(true)
        child.present(under: screenRect(for: row), on: destination)
        addChildWindow(child, ordered: .above)
        root.keyboardPanel = child
    }

    private func closeSubmenu() {
        guard let childPanel else { return }
        self.childPanel = nil
        submenuOwner?.setAccessibilityExpanded(false)
        submenuOwner = nil
        childPanel.hide()
        removeChildWindow(childPanel)
        childPanel.commands.delegate?.menuDidClose?(childPanel.commands)
        if destination != nil { root.keyboardPanel = self }
    }

    fileprivate func perform(_ row: CommandRow) {
        let item = row.item
        guard isVisible, item.isEnabled, commands.index(of: item) >= 0 else { return }
        root.cancelHover()
        if item.hasSubmenu {
            openSubmenu(for: row)
        } else if let toggle = item as? StatusMenuToggleItem {
            highlight(row)
            toggle.activate()
        } else {
            root.dismiss?()
            let index = commands.index(of: item)
            if index >= 0 { commands.performActionForItem(at: index) }
        }
    }

    override func keyDown(with event: NSEvent) {
        root.cancelHover()
        (root.keyboardPanel ?? self).handleKey(event)
    }

    private func handleKey(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if !modifiers.isEmpty {
            if let row = rows.first(where: { !$0.item.keyEquivalent.isEmpty && $0.isEnabled &&
                $0.item.keyEquivalent == event.charactersIgnoringModifiers &&
                $0.item.keyEquivalentModifierMask == modifiers }) {
                perform(row)
            } else { super.keyDown(with: event) }
            return
        }
        switch Int(event.keyCode) {
        case kVK_Escape:
            if let parentPanel { parentPanel.closeSubmenu() }
            else { dismiss?() }
        case kVK_LeftArrow:
            parentPanel?.closeSubmenu()
        case kVK_UpArrow, kVK_DownArrow:
            let available = rows.filter(\.isEnabled)
            guard !available.isEmpty else { return }
            let direction = Int(event.keyCode) == kVK_UpArrow ? -1 : 1
            let index = highlighted.flatMap { available.firstIndex(of: $0) } ?? (direction > 0 ? -1 : 0)
            let row = available[(index + direction + available.count) % available.count]
            highlight(row)
            row.scrollToVisible(row.bounds)
        case kVK_RightArrow:
            if let highlighted, highlighted.item.hasSubmenu, !event.isARepeat { performFromKeyboard(highlighted) }
        case kVK_Return, kVK_Space, kVK_ANSI_KeypadEnter:
            if let highlighted, !event.isARepeat { performFromKeyboard(highlighted) }
        default:
            super.keyDown(with: event)
        }
    }

    private func performFromKeyboard(_ row: CommandRow) {
        perform(row)
        if row.item.hasSubmenu, let childPanel, childPanel.highlighted == nil {
            childPanel.highlight(childPanel.rows.first(where: \.isEnabled))
        }
    }
}

private final class CommandScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        // Hiding the scroller alone still leaves a short menu responsive to wheel events.
        if hasVerticalScroller { super.scrollWheel(with: event) }
    }
}

private final class CommandList: NSView {
    private var pointerTracking: NSTrackingArea?
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        // Submenus do not become key. Still request motion for the app's local event monitor.
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseMoved, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
        super.updateTrackingAreas()
    }
}

@MainActor
private final class CommandRow: NSButton {
    let item: NSMenuItem
    private weak var panel: StatusCommandPanel?
    private let menuFont = NSFont.menuFont(ofSize: 0)
    private var showsStateColumn: Bool { item.menu?.showsStateColumn ?? true }
    private var titleInset: CGFloat { showsStateColumn ? 27 : 9 }
    var showsFilePath: Bool {
        guard let url = item.representedObject as? URL else { return false }
        return url.isFileURL && title == url.path
    }
    var selected = false { didSet { needsDisplay = true } }
    private var shortcut: String {
        guard !item.keyEquivalent.isEmpty else { return "" }
        let modifiers = item.keyEquivalentModifierMask
        return (modifiers.contains(.control) ? "⌃" : "") + (modifiers.contains(.option) ? "⌥" : "")
            + (modifiers.contains(.shift) ? "⇧" : "") + (modifiers.contains(.command) ? "⌘" : "")
            + item.keyEquivalent.uppercased()
    }
    var preferredWidth: CGFloat {
        ceil((title as NSString).size(withAttributes: [.font: menuFont]).width)
            + max(18, ceil((shortcut as NSString).size(withAttributes: [.font: menuFont]).width) + 12) + titleInset + 7
    }

    init(item: NSMenuItem, panel: StatusCommandPanel) {
        self.item = item
        self.panel = panel
        super.init(frame: .zero)
        setButtonType(.momentaryChange)
        isBordered = false
        target = self
        action = #selector(choose)
        refresh()
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func refresh() {
        title = item.title
        isEnabled = item.isEnabled
        toolTip = item.toolTip
        // Querying NSMenuItem's accessibility attributes can open its native menu during layout.
        setAccessibilityLabel((item as? StatusMenuToggleItem)?.rowLabel ?? item.title)
        setAccessibilityHelp(item.toolTip)
        if item is StatusMenuToggleItem || item.state != .off {
            setAccessibilityRole(.checkBox)
            let value = item.state == .mixed ? 2 : item.state.rawValue
            if accessibilityValue() as? Int != value {
                setAccessibilityValue(value)
                if window != nil { NSAccessibility.post(element: self, notification: .valueChanged) }
            }
        } else {
            setAccessibilityRole(.menuItem)
        }
        needsDisplay = true
    }

    @objc private func choose() { panel?.perform(self) }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, let panel, panel.isVisible else { return false }
        WindowPresentation.shared.raiseOpenWindows(from: panel)
        panel.perform(self)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        if selected && isEnabled {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 0), xRadius: 5, yRadius: 5).fill()
        }
        let color: NSColor = !isEnabled ? .disabledControlTextColor : selected ? .alternateSelectedControlTextColor : .labelColor
        let attributes: [NSAttributedString.Key: Any] = [.font: menuFont, .foregroundColor: color]
        let suffix = item.hasSubmenu ? "›" : shortcut
        let suffixSize = (suffix as NSString).size(withAttributes: attributes)
        let y = floor((bounds.height - (menuFont.ascender - menuFont.descender)) / 2)
        (suffix as NSString).draw(at: NSPoint(x: bounds.maxX - 9 - suffixSize.width, y: y), withAttributes: attributes)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = showsFilePath ? .byTruncatingMiddle : .byTruncatingTail
        (title as NSString).draw(in: NSRect(x: titleInset, y: y, width: max(0, bounds.width - titleInset - 17 - suffixSize.width), height: bounds.height - y),
                                 withAttributes: attributes.merging([.paragraphStyle: paragraph]) { _, next in next })
        if showsStateColumn, item.state != .off {
            let mark = item.state == .on ? "✓" : "−"
            (mark as NSString).draw(at: NSPoint(x: 9, y: y), withAttributes: attributes)
        }
    }
}
