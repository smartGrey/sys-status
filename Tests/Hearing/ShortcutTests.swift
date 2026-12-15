@testable import StatusBarCore
import XCTest
import AppKit
import Carbon

@MainActor
private final class FakeHotKey: HotKeyRegistering {
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    var current: ShortcutBinding?
    var blocked: ShortcutBinding?
    func register(_ binding: ShortcutBinding) -> String? {
        current = nil
        if binding == blocked { return "已占用" }
        current = binding; return nil
    }
    func unregister() { current = nil }
}

final class ShortcutTests: XCTestCase {
    @MainActor private func fixture() -> (HearingShortcutController, FakeHotKey, HearingStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store = HearingStore(url: directory.appending(path: "hearing.json"))
        let service = FakeHotKey()
        return (HearingShortcutController(store: store, registration: service), service, store, directory)
    }
    private var first: ShortcutBinding { .init(keyCode: 4, modifiers: UInt32(controlKey | optionKey)) }
    private var second: ShortcutBinding { .init(keyCode: 40, modifiers: UInt32(controlKey | optionKey)) }
    func testValidationAndEncoding() throws {
        XCTAssertNil(first.hearingValidationError)
        XCTAssertNil(ShortcutBinding(keyCode: 90, modifiers: 0).hearingValidationError)
        XCTAssertNotNil(ShortcutBinding(keyCode: 4, modifiers: 0).hearingValidationError)
        XCTAssertNotNil(ShortcutBinding(keyCode: 4, modifiers: UInt32(shiftKey)).hearingValidationError)
        XCTAssertNotNil(ShortcutBinding(keyCode: 63, modifiers: UInt32(cmdKey)).hearingValidationError)
        XCTAssertNotNil(ShortcutBinding(keyCode: 12, modifiers: UInt32(cmdKey)).hearingValidationError)
        XCTAssertNotNil(ShortcutBinding(keyCode: 4, modifiers: UInt32(alphaLock)).hearingValidationError)
        XCTAssertEqual(try JSONDecoder().decode(ShortcutBinding.self, from: JSONEncoder().encode(first)), first)
    }
    @MainActor func testRecordingConflictCancelAndClear() async {
        let (controller, service, store, directory) = fixture()
        defer { controller.shutdown(); try? FileManager.default.removeItem(at: directory) }
        XCTAssertNil(controller.binding(.toggle))
        controller.beginRecording(.toggle); controller.accept(first)
        XCTAssertEqual(service.current, first)
        controller.beginRecording(.toggle)
        XCTAssertNil(service.current)
        service.blocked = second; controller.accept(second)
        XCTAssertTrue(controller.isRecording)
        XCTAssertEqual(controller.binding(.toggle), first)
        XCTAssertNotNil(controller.messages[.toggle])
        controller.cancelRecording()
        XCTAssertEqual(service.current, first)
        XCTAssertTrue(controller.registered.contains(.toggle))
        controller.clear(.toggle)
        XCTAssertNil(service.current); XCTAssertNil(controller.binding(.toggle))
        let restored = HearingShortcutController(store: store, registration: FakeHotKey())
        XCTAssertNil(restored.binding(.toggle)); restored.shutdown()
    }
    @MainActor func testRestoreFailureRetainsSettingAndRetryWorks() async {
        let (controller, service, store, directory) = fixture()
        defer { controller.shutdown(); try? FileManager.default.removeItem(at: directory) }
        controller.beginRecording(.toggle); controller.accept(first); controller.beginRecording(.toggle)
        service.blocked = first; controller.cancelRecording()
        XCTAssertEqual(controller.binding(.toggle), first); XCTAssertFalse(controller.registered.contains(.toggle))
        XCTAssertNotNil(controller.messages[.toggle])
        service.blocked = nil; controller.retryIfNeeded()
        XCTAssertTrue(controller.registered.contains(.toggle))
        controller.shutdown()
        let other = FakeHotKey(); other.blocked = first
        let restored = HearingShortcutController(store: store, registration: other)
        XCTAssertEqual(restored.binding(.toggle), first); XCTAssertFalse(restored.registered.contains(.toggle))
        restored.shutdown()
    }
    @MainActor func testRecordingSleepAndShutdownSuppressActions() async {
        let (controller, service, _, directory) = fixture()
        defer { controller.shutdown(); try? FileManager.default.removeItem(at: directory) }
        var toggles = 0; controller.onToggle = { toggles += 1 }
        controller.beginRecording(.toggle); controller.accept(first)
        service.onRelease?(); XCTAssertEqual(toggles, 1)
        controller.beginRecording(.toggle); service.onRelease?(); XCTAssertEqual(toggles, 1)
        controller.setSleeping(true); service.onRelease?(); XCTAssertEqual(toggles, 1)
        XCTAssertFalse(controller.isRecording); XCTAssertNil(service.current)
        controller.setSleeping(false); service.onRelease?(); XCTAssertEqual(toggles, 2)
        controller.shutdown(); service.onRelease?(); XCTAssertEqual(toggles, 2)
    }
    @MainActor func testEscapeTabDeleteAndInvalidKeys() async {
        let (controller, _, _, directory) = fixture()
        defer { controller.shutdown(); try? FileManager.default.removeItem(at: directory) }
        func key(_ code: UInt16, repeatKey: Bool = false) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                            isARepeat: repeatKey, keyCode: code)!
        }
        controller.beginRecording(.toggle); controller.accept(first); controller.beginRecording(.toggle)
        XCTAssertTrue(controller.handleRecordingKey(key(4)))
        XCTAssertTrue(controller.isRecording); XCTAssertEqual(controller.binding(.toggle), first)
        XCTAssertTrue(controller.handleRecordingKey(key(53)))
        XCTAssertFalse(controller.isRecording); XCTAssertEqual(controller.binding(.toggle), first)
        controller.beginRecording(.toggle); XCTAssertFalse(controller.handleRecordingKey(key(48)))
        XCTAssertFalse(controller.isRecording)
        controller.beginRecording(.toggle); XCTAssertTrue(controller.handleRecordingKey(key(51, repeatKey: true)))
        XCTAssertEqual(controller.binding(.toggle), first)
        XCTAssertTrue(controller.handleRecordingKey(key(51))); XCTAssertNil(controller.binding(.toggle))
    }
    @MainActor func testConflictWithStopwatchNamesOwnerAndRetainsPreviousKey() throws {
        let (_, service, store, directory) = fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let occupied = second
        let controller = HearingShortcutController(store: store, registration: service) {
            $0 == occupied ? "已用于秒表启停" : nil
        }
        defer { controller.shutdown() }
        controller.beginRecording(.toggle); controller.accept(first)
        controller.beginRecording(.toggle); controller.accept(second)
        XCTAssertEqual(controller.messages[.toggle], "已用于秒表启停")
        XCTAssertEqual(store.settings.shortcut, first)
        XCTAssertTrue(controller.isRecording)
        controller.cancelRecording()
        XCTAssertEqual(service.current, first)
    }
    @MainActor func testHoldEdgesRecordingConflictsAndOldSettings() throws {
        let (_, toggle, store, directory) = fixture()
        let hold = FakeHotKey()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.update { $0.shortcut = first }
        let loaded = HearingStore(url: store.url)
        try loaded.load()
        let keys = HearingShortcutController(store: loaded, registration: toggle, holdRegistration: hold)
        defer { keys.shutdown() }
        XCTAssertEqual(toggle.current, first)
        XCTAssertNil(hold.current)
        keys.beginRecording(.hold)
        keys.accept(first)
        XCTAssertEqual(keys.messages[.hold], "已用于切换自动监听")
        keys.accept(second)
        XCTAssertEqual(hold.current, second)
        XCTAssertEqual(toggle.current, first)

        var events: [Bool] = []
        keys.onHold = { events.append($0) }
        hold.onPress?(); hold.onPress?(); hold.onRelease?(); hold.onRelease?()
        XCTAssertEqual(events, [true, false])
        hold.onPress?()
        keys.beginRecording(.toggle)
        XCTAssertEqual(events, [true, false, true, false])
        keys.accept(second)
        XCTAssertEqual(keys.messages[.toggle], "已用于按住透传")
        keys.cancelRecording()
        keys.interceptShortcut = { _ in true }
        hold.onPress?(); hold.onRelease?()
        XCTAssertEqual(events.count, 4)
        keys.interceptShortcut = nil
        hold.onPress?()
        keys.setSleeping(true)
        hold.onRelease?()
        XCTAssertEqual(events, [true, false, true, false, true, false])
        keys.setSleeping(false)
        hold.onPress?()
        keys.clear(.hold)
        XCTAssertEqual(events.suffix(2), [true, false])
        XCTAssertNil(hold.current)
        XCTAssertEqual(toggle.current, first)
        try store.load()
        XCTAssertEqual(store.settings.shortcut, first)
        XCTAssertNil(store.settings.holdShortcut)
    }

    @MainActor func testSystemRegistrationIsExclusiveAndCanBeReacquired() async throws {
        let first = SystemHotKey(), second = SystemHotKey()
        defer { first.unregister(); second.unregister() }
        let binding = ShortcutBinding(keyCode: 90, modifiers: UInt32(cmdKey | controlKey | optionKey | shiftKey))
        if let error = first.register(binding) { throw XCTSkip("Test combination unavailable: \(error)") }
        XCTAssertNotNil(second.register(binding))
        first.unregister()
        XCTAssertNil(second.register(binding))
    }
    @MainActor func testRemappedModifierFlagsAndPeriodRecording() async {
        let (controller, _, _, directory) = fixture()
        defer { controller.shutdown(); try? FileManager.default.removeItem(at: directory) }
        controller.beginRecording(.toggle)
        // macOS has already applied the user's Command -> Control remapping.
        // The right-side device bit, Caps Lock and Fn must not enter the binding.
        let flags = NSEvent.ModifierFlags.control.union([.capsLock, .function])
            .union(NSEvent.ModifierFlags(rawValue: 0x2000))
        controller.updateRecordingModifiers(flags)
        XCTAssertEqual(controller.title(.toggle), "⌃ …")
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                    windowNumber: 0, context: nil, characters: ".", charactersIgnoringModifiers: ".",
                                    isARepeat: false, keyCode: 47)!
        XCTAssertTrue(controller.handleRecordingKey(event))
        XCTAssertEqual(controller.binding(.toggle), ShortcutBinding(keyCode: 47, modifiers: UInt32(controlKey)))
        XCTAssertTrue(controller.registered.contains(.toggle))
        XCTAssertEqual(controller.title(.toggle), "⌃.")
    }
}
