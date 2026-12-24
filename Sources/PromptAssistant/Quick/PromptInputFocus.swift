import AppKit
import ApplicationServices
import Carbon

/// Track identity and selection only. Never read text from the receiving application.
@MainActor
final class PromptInputFocus {
    enum Check {
        case current, unavailable, moved, unauthorized, protected

        // The search panel can temporarily hide another app's AX focus.
        // Only confirmed changes should latch while the panel is open.
        var shouldNotify: Bool {
            switch self {
            case .current, .unavailable: false
            case .moved, .unauthorized, .protected: true
            }
        }
    }
    enum Selection: Equatable {
        case unsupported, range(NSRange)

        func matches(_ current: Selection?) -> Bool {
            self == .unsupported || self == current
        }
    }

    let pid: pid_t
    private let app: AXUIElement
    private let window: AXUIElement
    private let field: AXUIElement
    private let start: Selection
    private let terminal: Bool
    private var watch: AXObserver?
    var onChange: ((Check) -> Void)?

    private static func value(_ el: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, key as CFString, &result) == .success else { return nil }
        return result
    }

    private static func child(_ el: AXUIElement, _ key: String) -> AXUIElement? {
        guard let v = value(el, key), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    // A timed-out or malformed response is not evidence that an editor lacks selection support.
    private static func selection(_ field: AXUIElement) -> Selection? {
        var result: CFTypeRef?
        switch AXUIElementCopyAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, &result) {
        case .attributeUnsupported, .noValue: return .unsupported
        case .success: break
        default: return nil
        }
        var r = CFRange()
        guard let result, CFGetTypeID(result) == AXValueGetTypeID(),
              AXValueGetValue(result as! AXValue, .cfRange, &r),
              r.location >= 0, r.location != kCFNotFound, r.location != NSNotFound,
              r.length >= 0, r.length <= Int.max - r.location else { return nil }
        return .range(NSRange(location: r.location, length: r.length))
    }

    private static func secure(_ field: AXUIElement) -> Bool {
        IsSecureEventInputEnabled()
            || value(field, "AXProtectedContent") as? Bool == true
            || value(field, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
    }

    private static func editable(_ field: AXUIElement) -> Bool {
        if let editable = value(field, "AXEditable") as? Bool { return editable }
        return [kAXValueAttribute, kAXSelectedTextAttribute].contains { name in
            var writable = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(field, name as CFString, &writable) == .success
                && writable.boolValue
        }
    }

    static func accepts(role: String, editable: Bool, terminal: Bool, selection: Selection) -> Bool {
        guard [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) else { return false }
        // Standalone terminals can expose their surface as a read-only AX text area.
        return editable || (terminal && role == kAXTextAreaRole && selection != .unsupported)
    }

    private static func accepts(_ field: AXUIElement, terminal: Bool, selection: Selection) -> Bool {
        guard let role = value(field, kAXRoleAttribute) as? String,
              value(field, kAXEnabledAttribute) as? Bool != false else { return false }
        return accepts(role: role, editable: editable(field), terminal: terminal, selection: selection)
    }

    static func capture(_ target: NSRunningApplication) -> (focus: PromptInputFocus?, protected: Bool) {
        guard !IsSecureEventInputEnabled() else { return (nil, true) }
        guard AXIsProcessTrusted() else { return (nil, false) }
        let pid = target.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard let field = child(app, kAXFocusedUIElementAttribute) else { return (nil, false) }
        AXUIElementSetMessagingTimeout(field, 0.12)
        guard !secure(field) else { return (nil, true) }
        let terminal = ["com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2",
                        "org.alacritty", "net.kovidgoyal.kitty", "dev.warp.Warp-Stable",
                        "com.github.wez.wezterm"].contains(target.bundleIdentifier ?? "")
        guard let win = child(app, kAXFocusedWindowAttribute), let start = selection(field),
              accepts(field, terminal: terminal, selection: start) else { return (nil, false) }
        return (PromptInputFocus(pid, app, win, field, start, terminal), false)
    }

    private init(_ pid: pid_t, _ app: AXUIElement, _ win: AXUIElement, _ field: AXUIElement,
                 _ start: Selection, _ terminal: Bool) {
        self.pid = pid
        self.app = app
        self.window = win
        self.field = field
        self.start = start
        self.terminal = terminal
    }

    // Our own quick panel temporarily becomes the key window for in-app selections.
    func observe() {
        guard pid != getpid() else { return }
        var result: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, info in
            guard let info else { return }
            MainActor.assumeIsolated {
                let focus = Unmanaged<PromptInputFocus>.fromOpaque(info).takeUnretainedValue()
                let check = focus.check()
                if check.shouldNotify { focus.onChange?(check) }
            }
        }, &result) == .success, let result else { return }
        watch = result
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(result, app, kAXFocusedUIElementChangedNotification as CFString, ctx)
        AXObserverAddNotification(result, app, kAXFocusedWindowChangedNotification as CFString, ctx)
        AXObserverAddNotification(result, field, kAXSelectedTextChangedNotification as CFString, ctx)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(result), .commonModes)
    }

    func stop() {
        guard let watch else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(watch), .commonModes)
        AXObserverRemoveNotification(watch, app, kAXFocusedUIElementChangedNotification as CFString)
        AXObserverRemoveNotification(watch, app, kAXFocusedWindowChangedNotification as CFString)
        AXObserverRemoveNotification(watch, field, kAXSelectedTextChangedNotification as CFString)
        self.watch = nil
    }

    // nil means AX couldn't identify that part of the target. A known mismatch
    // still wins even when another attribute is temporarily missing.
    static func compare(sameWindow: Bool?, sameField: Bool?, start: Selection, current: Selection?) -> Check {
        if sameWindow == false || sameField == false { return .moved }
        guard sameField == true, let current else { return .unavailable }
        if !start.matches(current) { return current == .unsupported ? .unavailable : .moved }
        return sameWindow == true ? .current : .unavailable
    }

    func check() -> Check {
        guard !IsSecureEventInputEnabled() else { return .protected }
        guard AXIsProcessTrusted() else { return .unauthorized }
        let focused = Self.child(app, kAXFocusedUIElementAttribute)
        if let focused, Self.secure(focused) { return .protected }
        let sameField = focused.map { CFEqual($0, field) }
        let sameWindow = Self.child(app, kAXFocusedWindowAttribute).map { CFEqual($0, window) }
        let result = Self.compare(sameWindow: sameWindow, sameField: sameField, start: start,
                                  current: sameField == true ? Self.selection(field) : nil)
        guard result == .current else { return result }
        return Self.accepts(field, terminal: terminal, selection: start) ? .current : .unavailable
    }

    // Retry reads only, before claiming the clipboard. A slow AX call can use
    // up the whole allowance on its own.
    static func afterDismissal(_ read: () -> Check) async -> Check {
        let deadline = ContinuousClock.now + .milliseconds(120)
        var result = read()
        for delay in [Duration.milliseconds(30), .milliseconds(60)] {
            guard result == .unavailable, ContinuousClock.now + delay < deadline else { break }
            do { try await Task.sleep(for: delay) } catch { break }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            result = read()
        }
        return result
    }
}
