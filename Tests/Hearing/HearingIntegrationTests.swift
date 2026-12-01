@testable import StatusBarCore
import AppKit
import SwiftUI
import XCTest

@MainActor
final class HearingIntegrationTests: XCTestCase {
    private func fixture() -> HearingStore {
        HearingStore(url: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/hearing.json"))
    }

    func testInputTimingOnlyRunsOnAnAuthorizedListeningRoute() {
        var authorized = false
        var opens = 0, closes = 0
        let monitor = InputTimingMonitor(handle: AudioHandle(), permission: { authorized }, open: { _ in
            opens += 1
            return .init(isEnabled: { true }, close: { closes += 1 })
        })
        func update(_ enabled: Bool, _ listening: Bool) -> InputTimingMonitor.Status {
            monitor.update(enabled: enabled, listening: listening, force: true)
        }
        XCTAssertEqual(update(true,true), .permissionRequired)
        authorized = true
        XCTAssertEqual(update(false,true), .off)
        XCTAssertEqual(update(true,false), .standby)
        XCTAssertEqual(opens, 0)
        XCTAssertEqual(update(true,true), .active)
        XCTAssertEqual(update(true,true), .active)
        authorized = false
        XCTAssertEqual(update(true,true), .permissionRequired)
        XCTAssertEqual(closes, 1)
        authorized = true
        XCTAssertEqual(update(true,true), .active)
        XCTAssertEqual(update(true,false), .standby)
        XCTAssertEqual(update(true,true), .active)
        XCTAssertEqual(update(false,true), .off)
        XCTAssertEqual(opens, 3)
        XCTAssertEqual(closes, opens)
    }

    func testMasterSwitchStopsRuntimeAndRetainsPreferencesThroughRapidChanges() async throws {
        let store = fixture()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        try store.update { $0.audio.thresholdDB = 14; $0.audio.noiseReductionDB = 26 }
        let tool = HearingController(store: store)
        tool.restore()
        XCTAssertNil(tool.model)
        try tool.setEnabled(true)
        let first = try XCTUnwrap(tool.model)
        XCTAssertEqual(first.preferences.thresholdDB, 14)
        XCTAssertEqual(first.preferences.mediaVolumePosition, 100)
        first.setMediaVolumePosition(20)
        try tool.setEnabled(false)
        try tool.setEnabled(true)
        try tool.setEnabled(false)
        try tool.setEnabled(true)
        for _ in 0..<100 where tool.model == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(tool.model)
        XCTAssertFalse(tool.model === first)
        XCTAssertEqual(tool.model?.preferences.noiseReductionDB, 26)
        XCTAssertEqual(tool.model?.preferences.mediaVolumePosition, 20)
        XCTAssertNil(tool.model?.shortcuts.binding)
        try tool.setEnabled(false)
        await tool.stop()?.value
        XCTAssertNil(tool.model)
        let restored = HearingStore(url: store.url)
        try restored.load()
        XCTAssertFalse(restored.settings.enabled)
        XCTAssertEqual(restored.settings.audio, store.settings.audio)
    }

    func testPermissionCompletingAfterShutdownCannotStartCalibration() async throws {
        let store = fixture()
        let shortcuts = HearingShortcutController(store: store)
        var granted = false
        var request: CheckedContinuation<Bool, Never>?
        let model = HearingModel(store: store, shortcuts: shortcuts, authorization: { granted ? .authorized : .notDetermined },
                                 requestAccess: { await withCheckedContinuation { request = $0 } })
        model.measureBackground()
        await Task.yield()
        let completion = try XCTUnwrap(request)
        let stop = model.shutdown()
        granted = true
        completion.resume(returning: true)
        await stop.value
        await Task.yield()
        XCTAssertFalse(model.calibrating)
        XCTAssertFalse(model.isListening)
        XCTAssertEqual(model.handle.snapshot().running, 0)
    }

    func testCorruptSettingsAreNotOverwrittenByMenu() throws {
        let store = fixture()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        try store.update { $0.enabled = true }
        let invalid = Data("damaged".utf8)
        try invalid.write(to: store.url)
        let tool = HearingController(store: store)
        tool.restore()
        XCTAssertThrowsError(try tool.setEnabled(true))
        XCTAssertNil(tool.model)
        XCTAssertEqual(try Data(contentsOf: store.url), invalid)
    }

    func testOptionalRegionsShareOneButtonAndIconUpdatesKeepWidth() throws {
        _ = NSApplication.shared
        let entry = StatusEntry()
        defer { NSStatusBar.system.removeStatusItem(entry.item) }
        entry.installMenu(NSMenu())
        entry.updateNetwork(speed: nil, connectivity: ConnectivityState())
        let base = entry.item.length
        entry.updateHearing(.init(icon: .init(enabled: false, passing: false, level: 0), title: "已关闭"))
        XCTAssertEqual(entry.item.length, base + 25)
        entry.updateHearing(.init(icon: .init(enabled: true, passing: true, level: 20), title: "透传中"))
        XCTAssertEqual(entry.item.length, base + 25)
        var state = StopwatchState()
        state.setEnabled(true, at: 0)
        entry.updateStopwatch(state.presentation(at: 0))
        let frame = CGRect(x: -400, y: 600, width: entry.item.length + 8, height: 24)
        let audio = try XCTUnwrap(entry.region(.hearing, of: frame))
        let network = entry.networkRegion(of: frame)
        let watch = try XCTUnwrap(entry.region(.stopwatch, of: frame))
        XCTAssertEqual(audio.minX, frame.minX)
        XCTAssertEqual(audio.maxX, network.minX)
        XCTAssertEqual(network.maxX, watch.minX)
        XCTAssertEqual(watch.maxX, frame.maxX)
        XCTAssertEqual(entry.item.button?.accessibilityCustomActions()?.count, 4)
        entry.updateStopwatch(nil)
        XCTAssertTrue(entry.isSplit)
        entry.updateHearing(nil)
        XCTAssertFalse(entry.isSplit)
        XCTAssertEqual(entry.item.length, base)
    }
}

extension HearingIntegrationTests {
    func testHearingSliderMarksAndFineAdjustmentsReachPreferences() throws {
        let store = HearingStore(url: AppDataFile.hearing.url(in: try temporaryDirectory()))
        try store.update { $0.audio.holdSeconds = 2 }
        let model = HearingModel(store: store, shortcuts: HearingShortcutController(store: store), authorization: { .denied })
        let host = NSHostingView(rootView: HearingPanelView(model: model, contentWidth: 360) { _ in })
        let size = NSSize(width: 360, height: host.fittingSize.height + PanelChrome.headerHeight)
        let window = StatusPanelWindow(contentRect: NSRect(origin: .zero, size: size),
                                       styleMask: .borderless, backing: .buffered, defer: false)
        let chrome = PanelChrome(title: "监听环境音", body: host, window: window)
        chrome.layoutSubtreeIfNeeded()

        for (name, titles) in [("关闭等待", ["1 秒"]), ("低噪抑制", ["18 dB"]),
                               ("透传音量", ["0 dB"]), ("返听媒体音量", ["静音", "原音量"])] {
            let row = try XCTUnwrap(view(host) { (row: HearingSliderControl) in row.slider.cell?.accessibilityLabel() == name })
            let accessibleSlider = try XCTUnwrap(NSAccessibility.unignoredDescendant(of: row.slider) as? NSAccessibilityProtocol)
            XCTAssertEqual(accessibleSlider.accessibilityRole(), .slider)
            XCTAssertEqual(row.slider.numberOfTickMarks, 0)
            let center = NSPoint(x: row.slider.bounds.midX, y: row.slider.bounds.midY)
            let hit = try XCTUnwrap(chrome.hitTest(chrome.convert(center, from: row.slider), primaryClick: true))
            XCTAssertTrue(hit === row.slider || hit.isDescendant(of: row.slider))
            let buttons = row.subviews.compactMap { $0 as? NSButton }
            XCTAssertEqual(buttons.map(\.title), titles)
            for button in buttons {
                XCTAssertTrue(row.bounds.contains(button.frame))
                let accessibleButton = try XCTUnwrap(NSAccessibility.unignoredDescendant(of: button) as? NSAccessibilityProtocol)
                XCTAssertEqual(accessibleButton.accessibilityRole(), .button)
                _ = accessibleButton.accessibilityPerformPress()
                switch button.title {
                case "1 秒":
                    XCTAssertEqual(model.preferences.holdSeconds, 1)
                    XCTAssertTrue(accessibleSlider.accessibilityPerformIncrement())
                    XCTAssertEqual(model.preferences.holdSeconds, 1.1)
                case "18 dB": XCTAssertEqual(model.preferences.noiseReductionDB, 18)
                case "0 dB": XCTAssertEqual(model.preferences.gainDB, 0)
                case "静音": XCTAssertEqual(model.preferences.mediaVolumePosition, 0)
                case "原音量":
                    XCTAssertEqual(model.preferences.mediaVolumePosition, 100)
                    let slider = row.slider
                    let cell = try XCTUnwrap(slider.cell as? NSSliderCell)
                    let knob = cell.knobRect(flipped: slider.isFlipped)
                    let start = NSPoint(x: knob.midX, y: knob.midY)
                    let middle = NSPoint(x: slider.bounds.midX, y: knob.midY)
                    XCTAssertTrue(cell.startTracking(at: start, in: slider))
                    XCTAssertTrue(cell.continueTracking(last: start, current: middle, in: slider))
                    cell.stopTracking(last: start, current: middle, in: slider, mouseIsUp: true)
                    XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
                    XCTAssertEqual(model.preferences.mediaVolumePosition, 50)
                    XCTAssertTrue(accessibleSlider.accessibilityPerformDecrement())
                    XCTAssertEqual(model.preferences.mediaVolumePosition, 49)
                    let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "",
                        charactersIgnoringModifiers: "", isARepeat: false, keyCode: 123))
                    row.slider.keyDown(with: key)
                    XCTAssertEqual(model.preferences.mediaVolumePosition, 48)
                default: XCTFail("Unexpected slider mark")
                }
            }
        }
    }

    func testDropdownAnchoringAndClosingCancelsShortcutRecording() async throws {
        let app = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.last)
        let store = HearingStore(url: AppDataFile.hearing.url(in: try temporaryDirectory()))
        let shortcuts = HearingShortcutController(store: store)
        let model = HearingModel(store: store, shortcuts: shortcuts, authorization: { .denied })
        let controller = HearingPanelController(model: model)
        defer { controller.close() }
        let visible = screen.visibleFrame
        let anchor = CGRect(x: visible.midX, y: visible.maxY, width: 30, height: 22)
        var visibility: [Bool] = []
        controller.onVisibilityChange = { visibility.append($0) }
        controller.show(under: anchor, on: screen)
        let panel = try XCTUnwrap(app.windows.first { $0.isVisible && $0.title == "监听环境音" })
        XCTAssertEqual(panel.frame.maxY, StatusPanelGeometry.top(under: anchor, within: visible), accuracy: 1)
        let moved = anchor.offsetBy(dx: 40, dy: 0)
        controller.follow(moved, on: screen)
        XCTAssertEqual(panel.frame.maxX, moved.maxX, accuracy: 1)
        shortcuts.beginRecording()
        controller.close()
        XCTAssertFalse(shortcuts.isRecording)
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(visibility, [true, false])
        await model.shutdown().value
    }
}
