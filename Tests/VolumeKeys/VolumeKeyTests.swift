@testable import StatusBarCore
import AppKit
import CoreAudio
import XCTest

final class VolumeKeyTests: XCTestCase {
    private func mediaEvent(key: Int, state: Int = 0x0a, repeatKey: Bool = false,
                    flags: CGEventFlags = [], subtype: Int16 = 8) -> CGEvent {
        NSEvent.otherEvent(with: .systemDefined, location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue)), timestamp: 42,
            windowNumber: 0, context: nil, subtype: subtype,
            data1: (key << 16) | (state << 8) | (repeatKey ? 1 : 0), data2: -1)!.cgEvent!
    }

    func testMediaEventFilter() {
        let modifiers: [CGEventFlags] = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        for key in [0, 1] {
            for state in [0x0a, 0x0b] {
                for repeated in [false, true] {
                    for incidental: CGEventFlags in [[], .maskAlphaShift, .maskSecondaryFn, [.maskAlphaShift, .maskSecondaryFn]] {
                        for combination in 0..<16 {
                            var flags = incidental
                            for i in 0..<4 where combination & (1 << i) != 0 { flags.formUnion(modifiers[i]) }
                            let event = mediaEvent(key: key, state: state, repeatKey: repeated, flags: flags)
                            let originalFlags = event.flags
                            let originalData = NSEvent(cgEvent: event)!.data1
                            let originalTimestamp = event.timestamp
                            let changed = VolumeEventFilter.transform(event)
                            XCTAssertTrue(changed == (combination == 0), "wrong modifier filtering")
                            let expected = combination == 0 ? originalFlags.union([.maskAlternate, .maskShift]) : originalFlags
                            XCTAssertTrue(event.flags == expected, "lost flags or changed a user shortcut")
                            XCTAssertTrue(NSEvent(cgEvent: event)!.data1 == originalData, "media state/repeat changed")
                            XCTAssertTrue(event.timestamp == originalTimestamp, "timestamp changed")
                            XCTAssertTrue(event.type == VolumeEventFilter.mediaEventType, "event type changed")
                            XCTAssertTrue(!VolumeEventFilter.transform(event), "transform must be idempotent")
                        }
                    }
                }
            }
        }
        for key in [2, 3, 7, 16, 17, 18, 19, 20, 21, 0xffff] {
            let event = mediaEvent(key: key)
            let before = event.data
            XCTAssertTrue(!VolumeEventFilter.transform(event), "unrelated media key intercepted")
            XCTAssertTrue(event.data == before, "unrelated media event changed")
        }
        for subtype: Int16 in [0, 1, 7, 9] {
            let event = mediaEvent(key: 0, subtype: subtype)
            XCTAssertTrue(!VolumeEventFilter.transform(event), "unrelated system subtype intercepted")
        }
        for state in [0, 1, 0x0c] {
            XCTAssertTrue(!VolumeEventFilter.transform(mediaEvent(key: 0, state: state)), "invalid media state intercepted")
        }
        for code: CGKeyCode in [0, 103, 111] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
            let before = event.data
            XCTAssertTrue(!VolumeEventFilter.transform(event), "ordinary key intercepted")
            XCTAssertTrue(event.data == before, "ordinary key changed")
        }
    }
}

@MainActor
private final class TestVolumeSession: VolumeKeyListening {
    var notify: ((VolumeKeySessionEvent) -> Void)?
    var starts = 0
    var stops = 0
    var checks = 0
    var failure: VolumeKeyFailure?

    func start(_ notify: @escaping @MainActor @Sendable (VolumeKeySessionEvent) -> Void) {
        starts += 1
        self.notify = notify
    }

    func stop() { stops += 1 }

    func checkHealth() -> VolumeKeyFailure? {
        checks += 1
        return failure
    }
}

@MainActor
private final class TestOutputMonitor: VolumeOutputMonitoring {
    var outputs = VolumeKeyOutputs()
    private var changed: ((VolumeKeyOutputs) -> Void)?
    func start(_ changed: @escaping (VolumeKeyOutputs) -> Void) {
        self.changed = changed
        refresh()
    }
    func refresh() { changed?(outputs) }
    func stop() { changed = nil }
    func publish(_ devices: [VolumeKeyOutput], current: VolumeKeyOutput?) {
        outputs = VolumeKeyOutputs(devices: devices, current: current?.key)
        refresh()
    }
}

extension VolumeKeyTests {
    private func temporaryVolumeStore() throws -> VolumeKeyStore {
        VolumeKeyStore(url: AppDataFile.volumeKeys.url(in: try temporaryDirectory()), defaults: try isolatedDefaults())
    }

    @MainActor
    private func press(_ menu: NSMenu, _ title: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let row = try XCTUnwrap(menu.item(withTitle: title), file: file, line: line)
        if let view = row.view {
            XCTAssertTrue(view.accessibilityPerformPress(), file: file, line: line)
        } else {
            menu.performActionForItem(at: menu.index(of: row))
        }
    }

    private var phones: VolumeKeyOutput { .init(key: .init(uid: "jack", source: nil), name: "外置耳机") }
    private var speakers: VolumeKeyOutput { .init(key: .init(uid: "built-in", source: nil), name: "扬声器") }

    @MainActor
    func testDeviceMenuFollowsRouteAndRemembersHiddenDevices() throws {
        let store = try temporaryVolumeStore(), monitor = TestOutputMonitor()
        let first = TestVolumeSession(), second = TestVolumeSession(), restored = TestVolumeSession()
        var sessions = [first, second]
        let control = VolumeKeyMenu(store: store, monitor: monitor, trusted: { true },
                                    makeSession: { sessions.removeFirst() })
        monitor.publish([speakers, phones], current: phones)
        control.restore()
        defer { control.stop() }
        let menu = try XCTUnwrap(control.item.submenu)
        XCTAssertNil(control.item.view)
        XCTAssertEqual(control.item.state, .off)
        XCTAssertEqual(menu.items.map(\.title), ["扬声器", "外置耳机（当前输出）"])
        let speakerRow = menu.items[0]
        try press(menu, "扬声器")
        XCTAssertTrue(menu.items[0] === speakerRow)
        XCTAssertEqual(speakerRow.state, .on)
        XCTAssertEqual(first.starts, 0)
        monitor.publish([speakers, phones], current: speakers)
        first.notify?(.ready)
        XCTAssertEqual(first.starts, 1)
        XCTAssertEqual(menu.items.map(\.title), ["扬声器（当前输出）", "外置耳机"])
        try press(menu, "外置耳机")
        XCTAssertEqual(first.stops, 0)
        monitor.publish([speakers, phones], current: phones)
        XCTAssertEqual(first.stops, 0)
        XCTAssertEqual(second.starts, 0)
        monitor.publish([], current: nil)
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(menu.items.map(\.title), ["暂无可微调的输出设备"])
        XCTAssertFalse(menu.items[0].isEnabled)
        XCTAssertEqual(try store.load().devices, [speakers.key, phones.key])
        monitor.publish([phones], current: phones)
        XCTAssertEqual(menu.items.first?.state, .on)
        second.notify?(.ready)
        first.notify?(.unavailable)
        XCTAssertEqual(second.starts, 1)
        XCTAssertEqual(second.stops, 0)
        XCTAssertEqual(menu.items.count, 1)
        control.stop()

        let next = VolumeKeyMenu(store: store, monitor: monitor, trusted: { true }, makeSession: { restored })
        next.restore()
        defer { next.stop() }
        XCTAssertEqual(restored.starts, 1)
        let newMenu = try XCTUnwrap(next.item.submenu)
        try press(newMenu, "外置耳机（当前输出）")
        XCTAssertEqual(restored.stops, 1)
        XCTAssertEqual(try store.load().devices, [speakers.key])
    }

    @MainActor
    func testPermissionsAreSeparateFromSavedChoicesAndRecoverAutomatically() throws {
        let store = try temporaryVolumeStore(), monitor = TestOutputMonitor(), workspace = NotificationCenter()
        var trusted = false, prompts = 0
        let first = TestVolumeSession(), second = TestVolumeSession()
        var sessions = [first, second]
        monitor.publish([phones], current: phones)
        let control = VolumeKeyMenu(store: store, monitor: monitor, trusted: { trusted }, authorize: { prompts += 1 },
                                    makeSession: { sessions.removeFirst() }, workspace: workspace)
        control.restore()
        defer { control.stop() }
        let menu = try XCTUnwrap(control.item.submenu)
        XCTAssertEqual(control.feedbackState(for: phones.key), .standard)
        XCTAssertEqual(control.feedbackState(for: speakers.key), .unavailable)
        try press(menu, "外置耳机（当前输出）")
        XCTAssertEqual(menu.items.first?.state, .on)
        XCTAssertEqual(control.feedbackState(for: phones.key), .permission)
        XCTAssertEqual(first.starts, 0)
        XCTAssertEqual(prompts, 0)
        try press(menu, "前往授权辅助功能")
        XCTAssertEqual(prompts, 1)
        trusted = true
        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        XCTAssertEqual(first.starts, 1)
        XCTAssertEqual(control.feedbackState(for: phones.key), .starting)
        first.notify?(.ready)
        XCTAssertEqual(control.feedbackState(for: phones.key), .enabled)
        XCTAssertEqual(menu.items.count, 1)
        trusted = false
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(menu.items.first?.state, .on)
        XCTAssertEqual(try store.load().devices, [phones.key])
        trusted = true
        control.menuNeedsUpdate(menu)
        second.notify?(.ready)
        XCTAssertEqual(second.starts, 1)
        XCTAssertEqual(prompts, 1)
        XCTAssertNil(menu.item(withTitle: "前往授权辅助功能"))
    }

    @MainActor
    func testFailedListenerRetryAndStaleCallbacksDuringNewStartup() throws {
        let store = try temporaryVolumeStore(), monitor = TestOutputMonitor(), workspace = NotificationCenter()
        let first = TestVolumeSession(), second = TestVolumeSession()
        var sessions = [first, second]
        monitor.publish([phones], current: phones)
        let control = VolumeKeyMenu(store: store, monitor: monitor, trusted: { true },
                                    makeSession: { sessions.removeFirst() }, workspace: workspace)
        control.restore()
        defer { control.stop() }
        let menu = try XCTUnwrap(control.item.submenu)
        try press(menu, "外置耳机（当前输出）")
        first.notify?(.unavailable)
        XCTAssertEqual(menu.items.first?.state, .on)
        XCTAssertEqual(control.feedbackState(for: phones.key), .unavailable)
        XCTAssertEqual(first.stops, 1)
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(second.starts, 0)
        try press(menu, "监听异常，重试")
        first.notify?(.ready)
        first.notify?(.unavailable)
        XCTAssertEqual(second.checks, 0)
        second.notify?(.ready)
        XCTAssertEqual(second.checks, 1)
        second.failure = .recovery
        second.notify?(.disabled)
        XCTAssertEqual(second.stops, 1)
        XCTAssertNotNil(menu.item(withTitle: "监听异常，重试"))
        XCTAssertEqual(try store.load().devices, [phones.key])
    }

    @MainActor
    func testIdentitySurvivesRenameAndDistinguishesSourcesAndDuplicateNames() throws {
        let store = try temporaryVolumeStore(), monitor = TestOutputMonitor()
        let a = VolumeKeyOutput(key: .init(uid: "usb-a", source: 1), name: "USB")
        let b = VolumeKeyOutput(key: .init(uid: "usb-b", source: 1), name: "USB")
        let otherSource = VolumeKeyOutput(key: .init(uid: "usb-a", source: 2), name: "USB")
        monitor.publish([a,b], current: nil)
        let control = VolumeKeyMenu(store: store, monitor: monitor, trusted: { true })
        control.restore()
        defer { control.stop() }
        let menu = try XCTUnwrap(control.item.submenu)
        try press(menu, "USB")
        XCTAssertEqual(menu.items.map(\.state), [.on, .off])
        monitor.publish([otherSource, b], current: nil)
        XCTAssertEqual(menu.items.map(\.state), [.off, .off])
        let renamed = VolumeKeyOutput(key: a.key, name: "工作耳机")
        monitor.publish([b, renamed], current: nil)
        XCTAssertEqual(menu.items.map(\.title), ["USB", "工作耳机"])
        XCTAssertEqual(menu.items.map(\.state), [.off, .on])
    }

    @MainActor
    func testPhysicalTransportsAndNativeOutputSnapshot() {
        for allowed in [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeUSB] {
            XCTAssertTrue(VolumeKeyOutputMonitor.isPhysical(allowed))
        }
        for excluded in [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate,
                         kAudioDeviceTransportTypeAirPlay, kAudioDeviceTransportTypeUnknown] {
            XCTAssertFalse(VolumeKeyOutputMonitor.isPhysical(excluded))
        }
        let monitor = VolumeKeyOutputMonitor()
        var snapshots: [VolumeKeyOutputs] = []
        monitor.start { snapshots.append($0) }
        defer { monitor.stop() }
        XCTAssertEqual(snapshots.count, 1)
        if let current = snapshots.first?.current {
            XCTAssertTrue(snapshots[0].devices.contains { $0.key == current })
        }
        let devices = snapshots.first?.devices ?? []
        XCTAssertTrue(devices.allSatisfy { !$0.key.uid.isEmpty && !$0.name.isEmpty })
        print("Live volume-key outputs:", devices.map { $0.name + ($0.key == snapshots.first?.current ? "（当前输出）" : "") })
    }

    func testGlobalSettingsMigrateToNoDevicesOnlyOnce() throws {
        let store = try temporaryVolumeStore()
        for old in [#"{"version":1,"enabled":true}"#, #"{"version":1,"enabled":false}"#,
                    #"{"version":1,"enabled":false,"failure":"recovery"}"#] {
            try Data(old.utf8).write(to: store.url)
            XCTAssertEqual(try store.load(), VolumeKeySettings())
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
            XCTAssertEqual(json["version"] as? Int, 2)
        }
        let saved = VolumeKeySettings(devices: [phones.key])
        try store.save(saved)
        store.defaults.set("enabled", forKey: "volumeKeyAdjustment")
        XCTAssertEqual(try store.load(), saved)
        let invalid = Data(#"{"version":3,"devices":[]}"#.utf8)
        try invalid.write(to: store.url)
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(try Data(contentsOf: store.url), invalid)
    }

    @MainActor
    func testWriteFailureKeepsLastSavedSelectionAndCanBeRetried() throws {
        let store = try temporaryVolumeStore(), monitor = TestOutputMonitor(), session = TestVolumeSession()
        monitor.publish([phones], current: phones)
        let control = VolumeKeyMenu(store: store, monitor: monitor, trusted: { true }, makeSession: { session })
        control.restore()
        defer { control.stop() }
        let menu = try XCTUnwrap(control.item.submenu)
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: false)
        try press(menu, "外置耳机（当前输出）")
        XCTAssertEqual(menu.items[0].state, .off)
        XCTAssertFalse(menu.items[0].isEnabled)
        XCTAssertEqual(session.starts, 0)
        try FileManager.default.removeItem(at: store.url)
        try press(menu, "配置不可用，重新读取")
        XCTAssertTrue(menu.items[0].isEnabled)
        try press(menu, "外置耳机（当前输出）")
        XCTAssertEqual(try store.load().devices, [phones.key])
        XCTAssertEqual(session.starts, 1)
    }

    func testLegacyDefaultsMigrationIsRetryable() throws {
        let defaults = try isolatedDefaults()
        let parent = try temporaryDirectory().appending(path: "blocked")
        let store = VolumeKeyStore(url: AppDataFile.volumeKeys.url(in: parent), defaults: defaults)
        XCTAssertEqual(try store.load(), VolumeKeySettings())
        try Data().write(to: parent)
        defaults.set("enabled", forKey: "volumeKeyAdjustment")
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(defaults.string(forKey: "volumeKeyAdjustment"), "enabled")
        try FileManager.default.removeItem(at: parent)
        XCTAssertEqual(try store.load(), VolumeKeySettings())
        XCTAssertNil(defaults.string(forKey: "volumeKeyAdjustment"))
    }
}
