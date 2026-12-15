import AppKit
import Carbon
import Combine

extension ShortcutBinding {
    static let ordinaryKeys: Set<UInt16> = Set(Array(UInt16(0)...51) + [53,65,67,69,71,75,76,78,81,82,83,84,85,86,87,88,89,91,92,93,94,95,102,104,114,115,116,117,119,121,123,124,125,126])
    var hearingValidationError: String? {
        guard modifiers & ~Self.allowedModifiers == 0,
              Self.ordinaryKeys.contains(keyCode) || Self.functionKeys[keyCode] != nil else {
            return "请选择普通按键或 F1–F20。"
        }
        guard Self.functionKeys[keyCode] != nil || modifiers & UInt32(cmdKey | controlKey | optionKey) != 0 else {
            return "请搭配 ⌘、⌃ 或 ⌥ 使用。"
        }
        if keyCode == 12 && modifiers == UInt32(cmdKey) { return "⌘Q 用于退出状态栏扩展。" }
        return nil
    }
    @MainActor var display: String {
        let prefix = Self.modifierSymbols(modifiers)
        let named: [UInt16: String] = [36:"↩",48:"⇥",49:"Space",53:"⎋",76:"⌤",114:"Help",
            115:"↖",116:"⇞",117:"⌦",119:"↘",121:"⇟",123:"←",124:"→",125:"↓",126:"↑"]
        if let name = Self.functionKeys[keyCode] ?? named[keyCode] { return prefix + name }
        return prefix + (translatedKey(using: TISCopyCurrentKeyboardLayoutInputSource()) ?? "Key \(keyCode)")
    }
}

@MainActor
protocol HotKeyRegistering: AnyObject {
    var onPress: (() -> Void)? { get set }
    var onRelease: (() -> Void)? { get set }
    func register(_ binding: ShortcutBinding) -> String?
    func unregister()
}

/// Carbon supplies registered hotkeys, rather than observing all global typing.
/// All lifecycle operations and callbacks run on the main event loop.
@MainActor
final class SystemHotKey: HotKeyRegistering {
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private static var nextID: UInt32 = 0
    private var serial: UInt32 = 0
    private var pressed = false
    private let signature: OSType = 0x48454152

    func register(_ binding: ShortcutBinding) -> String? {
        unregister()
        if let error = binding.hearingValidationError { return error }
        guard let reserved = binding.systemReservation(mask: ShortcutBinding.allowedModifiers) else {
            return "无法检查系统快捷键，请重试。"
        }
        if reserved { return "此组合键已被系统使用，请换一组。" }
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                Unmanaged<SystemHotKey>.fromOpaque(context).takeUnretainedValue().receive(event)
            }
        }, types.count, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { return "快捷键服务暂不可用（\(installed)）。" }
        Self.nextID &+= 1
        serial = Self.nextID
        let result = RegisterEventHotKey(UInt32(binding.keyCode), binding.modifiers,
                                         EventHotKeyID(signature: signature, id: serial),
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey)
        guard result == noErr else {
            unregister()
            return result == eventHotKeyExistsErr ? "此组合键已被占用，请换一组。" : "无法注册快捷键（\(result)）。"
        }
        return nil
    }
    private func receive(_ event: EventRef) -> OSStatus {
        var id = EventHotKeyID()
        guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
              hotKey != nil, id.signature == signature, id.id == serial else { return OSStatus(eventNotHandledErr) }
        if GetEventKind(event) == UInt32(kEventHotKeyPressed) {
            if !pressed { pressed = true; onPress?() }
        } else if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
            let shouldFire = pressed; pressed = false
            if shouldFire { onRelease?() }
        }
        return noErr
    }
    func unregister() {
        pressed = false
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}

enum HearingShortcutAction: CaseIterable {
    case toggle, hold

    var title: String {
        switch self {
        case .toggle: "切换自动监听"
        case .hold: "按住透传"
        }
    }
}

@MainActor
final class HearingShortcutController: ObservableObject {
    @Published private(set) var recording: HearingShortcutAction?
    @Published private(set) var registered: Set<HearingShortcutAction> = []
    @Published private(set) var messages: [HearingShortcutAction: String] = [:]
    @Published private(set) var recordingModifiers: UInt32 = 0
    var isRecording: Bool { recording != nil }
    var onToggle: (() -> Void)?
    var onHold: ((Bool) -> Void)?
    var interceptShortcut: ((ShortcutBinding) -> Bool)?
    private let store: HearingStore
    private let conflict: (ShortcutBinding) -> String?
    private let toggleKey: any HotKeyRegistering
    private let holdKey: any HotKeyRegistering
    private var holding = false
    private var sleeping = false, stopped = false
    private var layoutObserver: NSObjectProtocol?

    init(store: HearingStore, registration: any HotKeyRegistering = SystemHotKey(),
         holdRegistration: any HotKeyRegistering = SystemHotKey(),
         conflict: @escaping (ShortcutBinding) -> String? = { _ in nil }) {
        self.store = store
        self.conflict = conflict
        toggleKey = registration
        holdKey = holdRegistration
        toggleKey.onRelease = { [weak self] in
            guard let self, self.canPerform(.toggle) else { return }
            self.onToggle?()
        }
        holdKey.onPress = { [weak self] in
            guard let self, !self.holding, self.canPerform(.hold) else { return }
            self.holding = true
            self.onHold?(true)
        }
        holdKey.onRelease = { [weak self] in self?.releaseHold() }
        retryIfNeeded()
        layoutObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.objectWillChange.send() } }
    }

    private func service(_ action: HearingShortcutAction) -> any HotKeyRegistering {
        action == .toggle ? toggleKey : holdKey
    }

    func binding(_ action: HearingShortcutAction) -> ShortcutBinding? { store.settings[action] }

    private func canPerform(_ action: HearingShortcutAction) -> Bool {
        guard !isRecording, !sleeping, !stopped, registered.contains(action), let key = binding(action)
        else { return false }
        return interceptShortcut?(key) != true
    }

    private func releaseHold() {
        guard holding else { return }
        holding = false
        onHold?(false)
    }

    func title(_ action: HearingShortcutAction) -> String {
        if recording == action {
            return recordingModifiers == 0 ? "按下快捷键…" : ShortcutBinding.modifierSymbols(recordingModifiers) + " …"
        }
        return binding(action)?.display ?? "设置快捷键"
    }

    func beginRecording(_ action: HearingShortcutAction) {
        guard !sleeping, !stopped, recording != action else { return }
        suspendRegistrations()
        recording = action
        messages.removeAll()
        recordingModifiers = ShortcutBinding.carbonModifiers(NSEvent.modifierFlags)
    }

    func updateRecordingModifiers(_ flags: NSEvent.ModifierFlags) {
        guard isRecording else { return }
        recordingModifiers = ShortcutBinding.carbonModifiers(flags)
    }

    func accept(_ candidate: ShortcutBinding) {
        guard let action = recording else { return }
        if let error = candidate.hearingValidationError { messages[action] = error; return }
        if let other = HearingShortcutAction.allCases.first(where: { $0 != action && binding($0) == candidate }) {
            messages[action] = "已用于" + other.title
            return
        }
        if let error = conflict(candidate) ?? service(action).register(candidate) { messages[action] = error; return }
        do {
            try store.update { $0[action] = candidate }
            registered.insert(action)
            messages[action] = nil
            recording = nil
            retryIfNeeded()
        } catch {
            service(action).unregister()
            messages[action] = "快捷键未能保存，请重试。"
        }
    }

    func cancelRecording() {
        guard let action = recording else { return }
        recording = nil
        messages[action] = nil
        retryIfNeeded()
    }

    func clear(_ action: HearingShortcutAction) {
        suspendRegistrations()
        recording = nil
        do {
            try store.update { $0[action] = nil }
            messages[action] = nil
        } catch {
            retryIfNeeded()
            messages[action] = "快捷键未能清除，请重试。"
            return
        }
        retryIfNeeded()
    }

    private func suspendRegistrations() {
        releaseHold()
        toggleKey.unregister()
        holdKey.unregister()
        registered.removeAll()
    }

    func retryIfNeeded() {
        guard !sleeping, !stopped, !isRecording else { return }
        for action in HearingShortcutAction.allCases where !registered.contains(action) {
            guard let key = binding(action) else { continue }
            messages[action] = conflict(key) ?? service(action).register(key)
            if messages[action] == nil { registered.insert(action) }
        }
    }

    func setSleeping(_ value: Bool) {
        sleeping = value
        recording = nil
        suspendRegistrations()
        if !value { retryIfNeeded() }
    }

    // Return false only for Tab, which must continue through the responder chain.
    func handleRecordingKey(_ event: NSEvent) -> Bool {
        guard let action = recording else { return false }
        if event.isARepeat { return true }
        let candidate = ShortcutBinding(event: event)
        if candidate.modifiers == 0 {
            if event.keyCode == 53 { cancelRecording(); return true }
            if event.keyCode == 51 || event.keyCode == 117 { clear(action); return true }
        }
        if event.keyCode == 48 && (candidate.modifiers == 0 || candidate.modifiers == UInt32(shiftKey)) {
            cancelRecording(); return false
        }
        accept(candidate); return true
    }

    func shutdown() {
        stopped = true
        recording = nil
        suspendRegistrations()
        holdKey.onPress = nil
        holdKey.onRelease = nil
        toggleKey.onRelease = nil
        if let layoutObserver { DistributedNotificationCenter.default().removeObserver(layoutObserver); self.layoutObserver = nil }
    }
}
