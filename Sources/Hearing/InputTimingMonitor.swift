import AppKit
import NetRateNative

/// Installed on the main run loop only while audio is passing through the listening route.
@MainActor
final class InputTimingMonitor {
    enum Status { case off, standby, active, permissionRequired, unavailable }

    struct Session {
        let isEnabled: () -> Bool
        let close: () -> Void
    }

    private let handle: AudioHandle
    private let permission: () -> Bool
    private let open: @MainActor (AudioHandle) -> Session?
    private var session: Session?
    private var nextCheck: TimeInterval = 0
    private var status: Status = .off

    init(handle: AudioHandle, permission: @escaping () -> Bool = CGPreflightListenEventAccess,
         open: @escaping @MainActor (AudioHandle) -> Session? = InputTimingMonitor.openSession) {
        self.handle = handle
        self.permission = permission
        self.open = open
    }

    isolated deinit { stop() }

    private func closeSession() {
        guard let session else { return }
        session.close()
        HearingSetInputAssistance(handle.pointer, 0)
        self.session = nil
    }

    func stop() {
        closeSession()
        status = .off
        nextCheck = 0
    }

    func update(enabled: Bool, listening: Bool, force: Bool = false) -> Status {
        guard enabled else { stop(); return .off }
        if !listening && session != nil { stop() }
        let now = ProcessInfo.processInfo.systemUptime
        if !force && now < nextCheck && !(listening && status == .standby) { return status }
        nextCheck = now + 2
        if !permission() {
            closeSession()
            status = .permissionRequired
        } else if !listening {
            status = .standby
        } else if session?.isEnabled() != true {
            closeSession()
            session = open(handle)
            status = session == nil ? .unavailable : .active
            HearingSetInputAssistance(handle.pointer, session == nil ? 0 : 1)
        }
        return status
    }

    private static func openSession(_ handle: AudioHandle) -> Session? {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        // The callback reads only host time and the autorepeat flag. Core Audio
        // consumes these times independently on its capture thread.
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
            options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, info in
                switch type {
                case .keyDown where event.getIntegerValueField(.keyboardEventAutorepeat) != 0: break
                case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown:
                    if let info { HearingRecordInputTime(OpaquePointer(info), event.timestamp) }
                default: break
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: UnsafeMutableRawPointer(handle.pointer)) else { return nil }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return Session(isEnabled: { CGEvent.tapIsEnabled(tap: port) }, close: {
            CGEvent.tapEnable(tap: port, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(port)
        })
    }
}
