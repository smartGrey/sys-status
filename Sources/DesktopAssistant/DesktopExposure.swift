import AppKit

/// A snapshot of the assistant's display in Quartz coordinates. No window titles,
/// screen contents, Accessibility permissions or global mouse monitors are needed.
enum DesktopExposure: Equatable {
    case clear
    case covered(Set<CGWindowID>)
    case revealed(Set<CGWindowID>)
    case unknown

    @MainActor static func read(_ screen: NSScreen) -> Self {
        let display = CGDisplayBounds(DesktopDisplay.number(screen))
        guard !display.isEmpty,
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
            !windows.isEmpty
        else { return .unknown }
        let manager = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager")
            .first?.processIdentifier
        return classify(windows, display: display, ownPID: ProcessInfo.processInfo.processIdentifier, manager: manager)
    }

    static func classify(_ windows: [[String: Any]], display: CGRect, ownPID: pid_t, manager: pid_t?) -> Self {
        var covering = Set<CGWindowID>()
        var edges = Set<CGWindowID>()
        var indicator = false
        let normal = Int(CGWindowLevelForKey(.normalWindow))
        for info in windows {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                let layer = info[kCGWindowLayer as String] as? Int,
                layer == normal || pid == manager,
                info[kCGWindowIsOnscreen as String] as? Bool == true,
                let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0,
                let raw = info[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: raw)
            else { continue }

            // The full-display reveal border is an observed WindowManager implementation
            // detail. Require independent evidence of a displaced application window.
            if pid == manager {
                if layer == 18 && frame == display { indicator = true }
                continue
            }
            // Finder keeps small icon and menu replicas at normal window level.
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                frame.width > 64, frame.height > 64
            else { continue }
            let overlap = frame.intersection(display)
            guard !overlap.isEmpty else { continue }
            // Show Desktop leaves a narrow strip (12 pt on macOS 27) on screen.
            if min(overlap.width, overlap.height) <= 16 {
                edges.insert(id)
            } else {
                covering.insert(id)
            }
        }
        if !covering.isEmpty { return indicator ? .unknown : .covered(covering) }
        if indicator && !edges.isEmpty { return .revealed(edges) }
        return .clear
    }
}

/// One gesture can either dismiss a transient interaction, change selection, or
/// request one system toggle. Never infer that a launch actually moved windows.
@MainActor
struct DesktopWallpaperClick {
    enum Action { case ignore, deselect, toggle }

    var read = DesktopExposure.read
    var press: DesktopExposure?
    private var lastRequest: (source: DesktopExposure, time: TimeInterval)?

    mutating func reset() {
        press = nil
        lastRequest = nil
    }

    mutating func finish(on screen: NSScreen, at time: TimeInterval, single: Bool) -> Action {
        guard let press, press != .unknown, press == read(screen) else { return .ignore }
        if press == .clear {
            lastRequest = nil
            return .deselect
        }
        guard single else { return .ignore }
        if let lastRequest {
            let elapsed = time - lastRequest.time
            // The observed transition takes about 450 ms. Allow a little longer
            // if the requested windows have not reached the opposite edge state.
            guard elapsed >= 0.5 else { return .ignore }
            if elapsed < 1 {
                switch (lastRequest.source, press) {
                case (.covered(let before), .revealed(let after)), (.revealed(let before), .covered(let after)):
                    guard !before.isDisjoint(with: after) else { return .ignore }
                default: return .ignore
                }
            }
        }
        lastRequest = (press, time)
        return .toggle
    }
}
