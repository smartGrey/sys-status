import AppKit

@MainActor
protocol BackgroundCursorSource: NSView {
    func backgroundCursor(at point: CGPoint) -> NSCursor?
}

/// Cursor rectangles remain in charge in the key window. For inactive windows,
/// WindowServer's override is connection-wide, so only one view may hold it.
@MainActor
enum BackgroundCursor {
    private static weak var owner: (any BackgroundCursorSource)?

    static func update(_ view: any BackgroundCursorSource, at location: CGPoint) {
        guard let window = view.window, window.isVisible, !view.isHiddenOrHasHiddenAncestor,
            !NSApp.isActive || !window.isKeyWindow, NSEvent.pressedMouseButtons == 0,
            let cursor = view.backgroundCursor(at: view.convert(location, from: nil)),
            NSWindow.windowNumber(at: window.convertPoint(toScreen: location), belowWindowWithWindowNumber: 0) == window.windowNumber
        else {
            end(view)
            return
        }
        if owner !== view {
            // Without the optional SPI an inactive app keeps its normal AppKit behavior.
            guard owner != nil || setEnabled?(true) == true else { return }
            owner = view
            // WindowServer can reinstall the foreground cursor on entry. Recheck
            // the live position once, never a captured cursor or a stale window.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak view] in
                guard let view else { return }
                refresh(view)
            }
        }
        cursor.set()
    }

    static func refresh(_ view: any BackgroundCursorSource) {
        guard owner === view else { return }
        guard let window = view.window else {
            end(view)
            return
        }
        update(view, at: window.mouseLocationOutsideOfEventStream)
    }

    static func end(_ view: NSView) {
        guard owner === view else { return }
        owner = nil
        _ = setEnabled?(false)
        NSCursor.arrow.set()
    }

    static func end(in window: NSWindow) {
        if let owner, owner.window === window { end(owner) }
    }

    private static let setEnabled: ((Bool) -> Bool)? = {
        guard let symbols = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(symbols) }
        guard let connectionSymbol = dlsym(symbols, "CGSMainConnectionID"),
              let propertySymbol = dlsym(symbols, "SLSSetConnectionProperty") else { return nil }
        typealias MainConnection = @convention(c) () -> UInt32
        typealias SetProperty = @convention(c) (UInt32, UInt32, CFString, CFTypeRef) -> Int32
        let connection = unsafeBitCast(connectionSymbol, to: MainConnection.self)
        let setProperty = unsafeBitCast(propertySymbol, to: SetProperty.self)
        return { enabled in
            let id = connection()
            return setProperty(id, id, "SetsCursorInBackground" as CFString, enabled ? kCFBooleanTrue : kCFBooleanFalse) == 0
        }
    }()
}
