import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
final class MenuInteractionTests: XCTestCase {
    func testSecondaryMenuAnchorUsesClickedDisplayEvenWhenItsReplicaIsDisplaced() {
        let visible = CGRect(x: -1920, y: 100, width: 1920, height: 1056)
        let point = CGPoint(x: -315, y: 1165)
        let replica = CGRect(x: -400, y: 1156, width: 200, height: 24)
        XCTAssertEqual(StatusPanelGeometry.menuAnchor(at: point, replica: replica, visibleFrame: visible), replica)
        for displaced in [nil, replica.offsetBy(dx: 1920, dy: -100)] {
            XCTAssertEqual(StatusPanelGeometry.menuAnchor(at: point, replica: displaced, visibleFrame: visible).origin,
                           CGPoint(x: point.x, y: visible.maxY))
        }
    }

    func testSubmenuCrossingProtectionRequiresMotionTowardItsEdge() {
        let parent = CGRect(x: 200, y: 100, width: 200, height: 300)
        let child = CGRect(x: 398, y: 240, width: 180, height: 70)
        let previous = CGPoint(x: 295, y: 300)
        XCTAssertTrue(StatusPanelGeometry.isHeadingIntoSubmenu(from: previous, to: CGPoint(x: 370, y: 265),
                                                              parent: parent, submenu: child))
        for point in [CGPoint(x: 278, y: 290), CGPoint(x: 295, y: 270), CGPoint(x: 377, y: 324)] {
            XCTAssertFalse(StatusPanelGeometry.isHeadingIntoSubmenu(from: previous, to: point,
                                                                   parent: parent, submenu: child))
        }
        let left = CGRect(x: 22, y: 240, width: 180, height: 70)
        XCTAssertTrue(StatusPanelGeometry.isHeadingIntoSubmenu(from: CGPoint(x: 310, y: 300),
                                                              to: CGPoint(x: 225, y: 265), parent: parent, submenu: left))
    }

    func testPrimaryClickSwitchesDirectlyToEachPanel() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let entry = StatusEntry()
        defer { entry.removeForExit() }
        var state = StopwatchState()
        state.setEnabled(true, at: 0)
        entry.updateStopwatch(state.presentation(at: 0))
        entry.updateHearing(.init(icon: .init(enabled: false, passing: false, level: 0), title: "已关闭"))
        entry.updateSystem(SystemStatusFace(reading: SystemReading(), metrics: [.battery]))
        var opened: [StatusEntry.Region] = [], closed: [StatusEntry.Region] = []
        entry.onTogglePanel = { part, _, _ in opened.append(part); entry.panelVisibilityChanged(part, visible: true) }
        entry.onClosePanel = { part in closed.append(part); entry.panelVisibilityChanged(part, visible: false) }
        let frame = CGRect(x: 100, y: 800, width: entry.item.length, height: 24)
        for part in [StatusEntry.Region.stopwatch, .system, .hearing, .network] {
            let region = try XCTUnwrap(entry.region(part, of: frame))
            entry.primaryClick(at: CGPoint(x: region.midX, y: region.midY), in: frame, on: screen)
            if #available(macOS 27.0, *) {
                entry.statusItemDidEndExpandedInterfaceSession(entry.item, animated: true)
            }
        }
        XCTAssertEqual(opened, [.stopwatch, .system, .hearing, .network])
        XCTAssertEqual(closed, [.stopwatch, .system, .hearing])
        XCTAssertFalse(entry.isOpeningMenu)
        let network = entry.networkRegion(of: frame)
        entry.primaryClick(at: CGPoint(x: network.midX, y: network.midY), in: frame, on: screen)
        XCTAssertFalse(entry.isOpeningMenu)
        XCTAssertEqual(opened.last, .network)
        entry.removeForExit()
        XCTAssertFalse(entry.isOpeningMenu)
    }

    func testModuleToggleResizesOpenCommandPanelAndSupportsKeyboard() throws {
        let app = NSApplication.shared
        let menu = NSMenu()
        let entry = StatusEntry()
        defer { entry.removeForExit() }
        let target = CommandTarget(entry: entry)
        let toggle = StatusMenuToggleItem.make(title: "系统状态", action: #selector(CommandTarget.toggle(_:)))
        toggle.target = target
        menu.addItem(toggle)
        menu.addItem(.separator())
        let command = menu.addItem(withTitle: "偏好设置", action: #selector(CommandTarget.open), keyEquivalent: ",")
        command.target = target
        entry.installMenu(menu)
        let screen = try XCTUnwrap(NSScreen.main)
        let area = screen.visibleFrame
        entry.showMainMenu(at: NSRect(x: area.midX, y: area.maxY, width: 40, height: 20), on: screen)
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? StatusCommandPanel }.first(where: \.isVisible))
        defer { entry.dismissMainMenu() }
        let root = try XCTUnwrap(panel.contentView)
        let button = try XCTUnwrap(view(root) { (row: NSButton) in row.title == toggle.title })
        let originalWidth = entry.item.length
        let frame = panel.frame
        XCTAssertEqual(panel.screen, screen)
        XCTAssertTrue(entry.isOpeningMenu)
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertEqual(entry.enabledModules, [.network, .system])
        XCTAssertGreaterThan(entry.item.length, originalWidth)
        XCTAssertEqual(button.accessibilityValue() as? Int, 1)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame, frame)
        XCTAssertNil(entry.item.menu)

        func key(_ code: UInt16, _ characters: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            panel.keyDown(with: event)
        }
        try key(49, " ") // Space
        XCTAssertEqual(entry.enabledModules, [.network])
        XCTAssertEqual(entry.item.length, originalWidth)
        XCTAssertEqual(button.accessibilityValue() as? Int, 0)
        XCTAssertTrue(panel.isVisible)
        try key(125, "\u{f701}") // Down
        try key(36, "\r") // Return
        XCTAssertTrue(target.opened)
        XCTAssertFalse(target.wasMenuOpenWhenCommandRan)
        XCTAssertFalse(entry.isOpeningMenu)
        XCTAssertFalse(panel.isVisible)
    }

    func testHoverOpensSubmenuAndKeepsItOpenAcrossTheWindowBoundary() async throws {
        let app = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let entry = StatusEntry()
        defer { entry.removeForExit() }
        let target = CommandTarget(entry: entry)
        let menu = NSMenu()
        let devices = NSMenu(title: "音量键微调")
        let switchItem = StatusMenuToggleItem.make(title: "内置扬声器", action: #selector(CommandTarget.toggle(_:)))
        switchItem.target = target
        devices.addItem(switchItem)
        devices.addItem(withTitle: "耳机", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: devices.title, action: nil, keyEquivalent: "").submenu = devices
        let files = NSMenu(title: "统计文本行数")
        files.addItem(withTitle: "选择统计位置", action: #selector(CommandTarget.open), keyEquivalent: "").target = target
        menu.addItem(withTitle: files.title, action: nil, keyEquivalent: "").submenu = files
        entry.installMenu(menu)
        let area = screen.visibleFrame
        let rect = NSRect(x: area.midX, y: area.midY, width: 120, height: 60)
        let result = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let cover = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        for window in [result, cover] { window.isReleasedWhenClosed = false; window.orderFrontRegardless() }
        WindowPresentation.shared.track(result)
        defer { result.close(); cover.close() }
        func frontOfPair() -> Int? {
            NSWindow.windowNumbers(options: [])?.map(\.intValue).first { $0 == cover.windowNumber || $0 == result.windowNumber }
        }
        XCTAssertEqual(frontOfPair(), cover.windowNumber)
        entry.showMainMenu(at: NSRect(x: area.maxX - 40, y: area.maxY, width: 40, height: 20), on: screen)
        XCTAssertEqual(frontOfPair(), result.windowNumber)
        cover.orderFrontRegardless()
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? StatusCommandPanel }.first(where: \.isVisible))

        func button(_ title: String, in window: NSWindow) throws -> NSButton {
            try XCTUnwrap(view(try XCTUnwrap(window.contentView)) { (row: NSButton) in row.title == title })
        }
        func hover(_ button: NSButton) throws {
            let window = try XCTUnwrap(button.window)
            let point = window.convertPoint(toScreen: button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil))
            panel.trackPointer(at: point)
        }
        func visibleChild() -> NSWindow? { panel.childWindows?.first(where: \.isVisible) }

        let volumeRow = try button(devices.title, in: panel)
        let countRow = try button(files.title, in: panel)
        try hover(volumeRow)
        XCTAssertEqual(frontOfPair(), cover.windowNumber)
        XCTAssertNotNil(visibleChild(), "A submenu should open on the first hover event")
        let child = try XCTUnwrap(visibleChild())
        XCTAssertLessThan(child.frame.minX, panel.frame.minX)
        XCTAssertTrue(area.contains(child.frame))
        XCTAssertTrue(panel.isKeyWindow)
        XCTAssertTrue(volumeRow.isAccessibilityExpanded())

        // Crossing another parent row briefly must leave the current submenu reachable.
        let towardChild = countRow.convert(CGPoint(x: countRow.bounds.minX + 8, y: countRow.bounds.midY), to: nil)
        panel.trackPointer(at: panel.convertPoint(toScreen: towardChild))
        XCTAssertTrue(visibleChild() === child)
        let device = try button(switchItem.title, in: child)
        try hover(device)
        try await Task.sleep(for: .milliseconds(275))
        XCTAssertTrue(visibleChild() === child)
        XCTAssertTrue(device.accessibilityPerformPress())
        XCTAssertEqual(frontOfPair(), result.windowNumber)
        XCTAssertEqual(switchItem.state, .on)
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(child.isVisible)

        let left = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\u{f702}",
            charactersIgnoringModifiers: "\u{f702}", isARepeat: false, keyCode: 123))
        panel.keyDown(with: left)
        XCTAssertNil(visibleChild())
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(volumeRow.isAccessibilityExpanded())

        try hover(countRow)
        let count = try XCTUnwrap(visibleChild())
        XCTAssertTrue(try button("选择统计位置", in: count).accessibilityPerformPress())
        XCTAssertTrue(target.opened)
        XCTAssertFalse(target.wasMenuOpenWhenCommandRan)
        XCTAssertFalse(entry.isOpeningMenu)
        XCTAssertFalse(count.isVisible)
    }

    func testRenderingSubmenuDoesNotInspectTheNativeAccessibilityMenu() throws {
        _ = NSApplication.shared
        let menu = NSMenu()
        let submenu = NSMenu()
        let command = InspectionCountingItem(title: "选择安装包…", action: nil, keyEquivalent: "")
        submenu.addItem(command)
        menu.addItem(withTitle: "从本地安装包升级", action: nil, keyEquivalent: "").submenu = submenu
        let panel = StatusCommandPanel(menu: menu)
        defer { panel.hide() }
        let screen = try XCTUnwrap(NSScreen.main)
        let area = screen.visibleFrame
        panel.present(under: NSRect(x: area.midX, y: area.maxY, width: 40, height: 20), on: screen)
        let parent = try XCTUnwrap(view(try XCTUnwrap(panel.contentView)) { (button: NSButton) in
            button.title == "从本地安装包升级"
        })
        let previous = command.inspections
        XCTAssertTrue(parent.accessibilityPerformPress())
        let child = try XCTUnwrap(panel.childWindows?.first(where: \.isVisible)?.contentView)
        let row = try XCTUnwrap(view(child) { (button: NSButton) in button.title == command.title })
        XCTAssertEqual(row.accessibilityLabel(), command.title)
        XCTAssertEqual(command.inspections, previous)
    }

    func testWheelKeepsFittingMenusStillAndReachesOverflowingItems() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let menu = NSMenu()
        let short = NSMenu(title: "短菜单")
        short.addItem(withTitle: "选择统计位置", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: short.title, action: nil, keyEquivalent: "").submenu = short
        let long = NSMenu(title: "长菜单")
        for index in 1...Int(screen.visibleFrame.height / 24) + 10 {
            long.addItem(withTitle: "收藏 \(index)", action: nil, keyEquivalent: "")
        }
        menu.addItem(withTitle: long.title, action: nil, keyEquivalent: "").submenu = long
        let panel = StatusCommandPanel(menu: menu)
        defer { panel.hide() }
        let area = screen.visibleFrame
        panel.present(under: NSRect(x: area.midX, y: area.maxY, width: 30, height: 18), on: screen)

        func scrollView(in window: NSWindow) throws -> NSScrollView {
            try XCTUnwrap(view(try XCTUnwrap(window.contentView)) { (_: NSScrollView) in true })
        }
        func open(_ title: String) throws -> NSWindow {
            let row = try XCTUnwrap(view(try XCTUnwrap(panel.contentView)) { (button: NSButton) in button.title == title })
            XCTAssertTrue(row.accessibilityPerformPress())
            return try XCTUnwrap(panel.childWindows?.first(where: \.isVisible))
        }
        func wheel(_ delta: Int32) throws -> NSEvent {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                             wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
            return try XCTUnwrap(NSEvent(cgEvent: event))
        }
        let down = try wheel(-100)
        let up = try wheel(100)
        for window in [panel, try open(short.title)] {
            let scroll = try scrollView(in: window)
            let origin = scroll.contentView.bounds.origin
            XCTAssertFalse(scroll.hasVerticalScroller)
            XCTAssertEqual(scroll.verticalScrollElasticity, .none)
            XCTAssertEqual(scroll.horizontalScrollElasticity, .none)
            scroll.scrollWheel(with: down)
            scroll.scrollWheel(with: up)
            XCTAssertEqual(scroll.contentView.bounds.origin, origin)
        }

        let overflowing = try scrollView(in: open(long.title))
        XCTAssertTrue(overflowing.hasVerticalScroller)
        let origin = overflowing.contentView.bounds.origin
        overflowing.scrollWheel(with: down)
        try await waitUntil { overflowing.contentView.bounds.minY > origin.y }
    }

    func testStatelessMenuCanOmitTheStateColumn() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let area = screen.visibleFrame
        let anchor = NSRect(x: area.midX, y: area.maxY, width: 30, height: 18)
        let title = String(repeating: "W", count: 19)
        let actions = NSMenu()
        actions.showsStateColumn = false
        actions.addItem(withTitle: title, action: nil, keyEquivalent: "")
        let actionPanel = StatusCommandPanel(menu: actions)
        actionPanel.present(under: anchor, on: screen)
        let actionWidth = actionPanel.frame.width
        actionPanel.hide()

        let toggles = NSMenu()
        let toggle = StatusMenuToggleItem.make(title: title, action: nil)
        toggles.addItem(toggle)
        let togglePanel = StatusCommandPanel(menu: toggles)
        defer { togglePanel.hide() }
        togglePanel.present(under: anchor, on: screen)
        let toggleWidth = togglePanel.frame.width
        XCTAssertGreaterThan(toggleWidth, actionWidth)
        toggle.state = .on
        XCTAssertEqual(togglePanel.frame.width, toggleWidth)
    }

    func testSubmenuToggleUpdatesTheExistingRowsAndSavedState() throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        let store = ProbeConfigurationStore(url: AppDataFile.probes.url(in: directory), defaults: try isolatedDefaults())
        let config = ProbeConfiguration(probingEnabled: false, sites: ProbeSite.builtIns)
        try AppDataFile.write(config, to: store.url)
        let controller = ProbeController(store: store)
        controller.load()
        var presented = false
        controller.withSiteMenu(id: config.sites[0].id) { submenu in
            presented = true
            guard let toggle = submenu.items.first?.view else { return XCTFail("Missing site switch") }
            for enabled in [!config.sites[0].enabled, config.sites[0].enabled] {
                XCTAssertTrue(toggle.accessibilityPerformPress())
                XCTAssertTrue(submenu.items.first?.view === toggle)
                XCTAssertEqual(toggle.accessibilityValue() as? Int, enabled ? 1 : 0)
                XCTAssertEqual((try? store.read())?.configuration.sites[0].enabled, enabled)
            }
            let strengths = submenu.items.compactMap { $0 as? StatusMenuToggleItem }.filter { item in
                guard let command = item.representedObject as? SiteProbeCommand,
                      case .select(.fresh, _) = command.operation else { return false }
                return true
            }
            XCTAssertGreaterThanOrEqual(strengths.count, 2)
            for chosen in strengths.prefix(2) {
                XCTAssertTrue(chosen.view?.accessibilityPerformPress() == true)
                XCTAssertEqual(strengths.filter { $0.state == .on }, [chosen])
                let settings = try? store.read().configuration.sites[0][strength: .fresh]
                guard let command = chosen.representedObject as? SiteProbeCommand,
                      case let .select(.fresh, id) = command.operation else { return XCTFail("Missing probe strength") }
                XCTAssertEqual(settings?.selectedID, id)
            }
        }
        XCTAssertTrue(presented)
        XCTAssertEqual(controller.menuItem.title, "网络状况")
    }

    func testMenuHighlightMovesSeparatelyFromCheckedState() {
        let checked = StatusMenuToggleItem.make(title: "低频", action: nil)
        let other = StatusMenuToggleItem.make(title: "均衡", action: nil)
        let menu = NSMenu()
        checked.state = .on
        menu.addItem(checked)
        menu.addItem(other)
        let separator = NSMenuItem.separator()
        menu.addItem(separator)
        StatusMenuToggleItem.setHighlight(in: menu, to: checked)
        XCTAssertTrue(checked.menuHighlighted)
        StatusMenuToggleItem.setHighlight(in: menu, to: other)
        XCTAssertFalse(checked.menuHighlighted)
        XCTAssertTrue(other.menuHighlighted)
        XCTAssertEqual(checked.state, .on)
        XCTAssertEqual(other.state, .off)
        StatusMenuToggleItem.setHighlight(in: menu, to: separator)
        XCTAssertFalse(other.menuHighlighted)
        StatusMenuToggleItem.setHighlight(in: menu, to: other)
        StatusMenuToggleItem.setHighlight(in: menu, to: nil)
        XCTAssertFalse(other.menuHighlighted)
    }
}

@MainActor
private final class InspectionCountingItem: NSMenuItem {
    private(set) var inspections = 0

    override func accessibilityLabel() -> String? {
        inspections += 1
        return super.accessibilityLabel()
    }
}

@MainActor
private final class CommandTarget: NSObject {
    let entry: StatusEntry
    var opened = false
    var wasMenuOpenWhenCommandRan = false

    init(entry: StatusEntry) { self.entry = entry }

    @objc func toggle(_ item: NSMenuItem) {
        let enabled = item.state == .off
        item.state = enabled ? .on : .off
        entry.updateSystem(enabled ? SystemStatusFace(reading: SystemReading(), metrics: [.battery]) : nil)
    }

    @objc func open() {
        opened = true
        wasMenuOpenWhenCommandRan = entry.isOpeningMenu
    }
}
