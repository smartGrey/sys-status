import AppKit
import ApplicationServices
import Carbon

@MainActor
final class PromptInputFocus {
    let pid: pid_t
    let app: AXUIElement
    let window: AXUIElement
    let field: AXUIElement
    let start: CFRange
    private var watch: AXObserver?
    private(set) var changed = false

    static func value(_ el: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, key as CFString, &result) == .success else {
            return nil
        }
        return result
    }
    static func child(_ el: AXUIElement, _ key: String) -> AXUIElement? {
        guard let v = value(el, key), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func range(_ field: AXUIElement) -> CFRange? {
        var r = CFRange()
        guard let v = value(field, kAXSelectedTextRangeAttribute), CFGetTypeID(v) == AXValueGetTypeID(),
            AXValueGetValue(v as! AXValue, .cfRange, &r), r.location >= 0, r.length >= 0,
            r.location < Int.max - PaletteLink.maximum
        else { return nil }
        return r
    }
    static func secure(_ field: AXUIElement) -> Bool {
        IsSecureEventInputEnabled()
            || value(field, "AXProtectedContent") as? Bool == true
            || value(field, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
    }
    static func editable(_ field: AXUIElement) -> Bool {
        if let editable = value(field, "AXEditable") as? Bool { return editable }
        return [kAXValueAttribute, kAXSelectedTextAttribute].contains { name in
            var writable = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(field, name as CFString, &writable) == .success
                && writable.boolValue
        }
    }
    static func read(_ pid: pid_t) -> (focus: PromptInputFocus?, protected: Bool) {
        guard !IsSecureEventInputEnabled() else { return (nil, true) }
        guard AXIsProcessTrusted() else { return (nil, false) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard let field = child(app, kAXFocusedUIElementAttribute) else { return (nil, false) }
        AXUIElementSetMessagingTimeout(field, 0.12)
        guard !secure(field) else { return (nil, true) }
        guard let win = child(app, kAXFocusedWindowAttribute) else { return (nil, false) }
        let role = value(field, kAXRoleAttribute) as? String ?? "missing"
        guard [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role),
            editable(field), value(field, kAXEnabledAttribute) as? Bool != false
        else { return (nil, false) }
        guard let r = range(field) else { return (nil, false) }
        let focus = PromptInputFocus(pid, app, win, field, r)
        focus.observe()
        return (focus, false)
    }
    init(_ pid: pid_t, _ app: AXUIElement, _ win: AXUIElement, _ field: AXUIElement, _ start: CFRange) {
        self.pid = pid
        self.app = app
        self.window = win
        self.field = field
        self.start = start
    }
    func observe() {
        var result: AXObserver?
        guard
            AXObserverCreate(
                pid,
                { _, _, _, info in
                    guard let info else { return }
                    MainActor.assumeIsolated {
                        let target = Unmanaged<PromptInputFocus>.fromOpaque(info).takeUnretainedValue()
                        if let el = PromptInputFocus.child(target.app, kAXFocusedUIElementAttribute),
                            !CFEqual(el, target.field)
                        {
                            target.changed = true
                        }
                        if let win = PromptInputFocus.child(target.app, kAXFocusedWindowAttribute),
                            !CFEqual(win, target.window)
                        {
                            target.changed = true
                        }
                    }
                }, &result) == .success, let result
        else { return }
        watch = result
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(
            result, app, kAXFocusedUIElementChangedNotification as CFString, ctx)
        AXObserverAddNotification(result, app, kAXFocusedWindowChangedNotification as CFString, ctx)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(result), .commonModes)
    }
    func stop() {
        guard let watch else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(watch), .commonModes)
        AXObserverRemoveNotification(watch, app, kAXFocusedUIElementChangedNotification as CFString)
        AXObserverRemoveNotification(watch, app, kAXFocusedWindowChangedNotification as CFString)
        self.watch = nil
    }
    func same(_ checkSelection: Bool = true) -> Bool {
        guard AXIsProcessTrusted(), !changed, !IsSecureEventInputEnabled(),
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
            let w = Self.child(app, kAXFocusedWindowAttribute), CFEqual(w, window),
            let f = Self.child(app, kAXFocusedUIElementAttribute), CFEqual(f, field), !Self.secure(f),
            Self.editable(f), Self.value(f, kAXEnabledAttribute) as? Bool != false
        else { return false }
        if !checkSelection { return true }
        guard let r = Self.range(f) else { return false }
        return r.location == start.location && r.length == start.length
    }
    // This is the only text read. No full value, surrounding text or selected string.
    func confirms(_ expected: String) -> Bool {
        guard same(false) else { return false }
        var span = CFRange(location: start.location, length: expected.utf16.count)
        guard let cursor = Self.range(field), cursor.length == 0,
            cursor.location == span.location + span.length
        else { return false }
        guard let parameter = AXValueCreate(.cfRange, &span) else { return false }
        var result: CFTypeRef?
        guard
            AXUIElementCopyParameterizedAttributeValue(
                field, kAXStringForRangeParameterizedAttribute as CFString,
                parameter, &result) == .success, let value = result as? String
        else { return false }
        return value.utf16.elementsEqual(expected.utf16) && same(false)
    }
}
