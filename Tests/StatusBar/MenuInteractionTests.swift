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

    func testPrimaryDismissalClickSwitchesDirectlyToEachPanel() throws {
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
            entry.handOffMenuClick(at: CGPoint(x: region.midX, y: region.midY), in: frame, on: screen)
            if #available(macOS 27.0, *) {
                entry.statusItemDidEndExpandedInterfaceSession(entry.item, animated: true)
            }
        }
        XCTAssertEqual(opened, [.stopwatch, .system, .hearing, .network])
        XCTAssertEqual(closed, [.stopwatch, .system, .hearing])
        XCTAssertFalse(entry.isOpeningMenu)
        let network = entry.networkRegion(of: frame)
        entry.handOffMenuClick(at: CGPoint(x: network.midX, y: network.midY), in: frame, on: screen)
        XCTAssertFalse(entry.isOpeningMenu)
        XCTAssertEqual(opened.last, .network)
        entry.removeForExit()
        XCTAssertFalse(entry.isOpeningMenu)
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

    func testMenuHighlightMovesSeparatelyFromCheckedState() throws {
        let checked = StatusMenuToggleItem.make(title: "低频", action: nil)
        let other = StatusMenuToggleItem.make(title: "均衡", action: nil)
        let menu = NSMenu()
        checked.state = .on
        menu.addItem(checked)
        menu.addItem(other)
        let separator = NSMenuItem.separator()
        menu.addItem(separator)
        let coordinator = ApplicationCoordinator(dataDirectory: try temporaryDirectory(), defaults: try isolatedDefaults())
        coordinator.menu(menu, willHighlight: checked)
        XCTAssertTrue(checked.menuHighlighted)
        coordinator.menu(menu, willHighlight: other)
        XCTAssertFalse(checked.menuHighlighted)
        XCTAssertTrue(other.menuHighlighted)
        XCTAssertEqual(checked.state, .on)
        XCTAssertEqual(other.state, .off)
        coordinator.menu(menu, willHighlight: separator)
        XCTAssertFalse(other.menuHighlighted)
        coordinator.menu(menu, willHighlight: other)
        coordinator.menuDidClose(menu)
        XCTAssertFalse(other.menuHighlighted)
    }
}
