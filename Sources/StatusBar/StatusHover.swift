import AppKit

/// One live hit test per pointer sample for the entire status strip.
@MainActor
final class StatusHover {
    struct Hit: Equatable {
        let module: StatusModule
        let anchor: CGRect
        let screen: NSScreen
    }

    enum Sample {
        case outside
        case revealing
        case visible(Hit)
    }

    private let resolve: (CGPoint) -> Sample
    private let present: (Hit) -> Void
    private let pointerLocation: () -> CGPoint
    private var timer: Timer?
    private var pending: Hit?
    private var since: TimeInterval = 0
    private var retryUntil: TimeInterval = 0

    init(pointerLocation: @escaping () -> CGPoint = { NSEvent.mouseLocation },
         resolve: @escaping (CGPoint) -> Sample, present: @escaping (Hit) -> Void) {
        self.pointerLocation = pointerLocation
        self.resolve = resolve
        self.present = present
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        pending = nil
        retryUntil = 0
    }

    @discardableResult
    func sample(at point: CGPoint, moved: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Hit? {
        guard moved || timer != nil else { return nil }
        switch resolve(point) {
        case .outside:
            cancel()
            return nil
        case .revealing:
            // The pointer can stop moving before an auto-hidden menu bar slides into place.
            if moved || pending != nil { retryUntil = now + 1.2 }
            pending = nil
            if now < retryUntil { startTimer() } else { cancel() }
            return nil
        case .visible(let hit):
            if pending != hit {
                pending = hit
                since = now
                startTimer()
            } else if now - since >= 0.16 {
                cancel()
                present(hit)
            }
            return hit
        }
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.04, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { _ = self.sample(at: self.pointerLocation(), moved: false) }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // Screen ownership follows the top-left origin used by the pointing device.
    static func contains(_ point: CGPoint, on screen: CGRect) -> Bool {
        point.x >= screen.minX && point.x < screen.maxX && point.y > screen.minY && point.y <= screen.maxY
    }

    static func frontWindow(statusButtonWindowNumber: Int, numberBelow: (Int) -> Int) -> Int {
        let front = numberBelow(0)
        // AppKit's remote status button can have a non-Quartz window number.
        // Only step past our own proxy, never through a known covering window.
        guard front == 0, statusButtonWindowNumber > 0, CGWindowID(exactly: statusButtonWindowNumber) == nil else {
            return front
        }
        return numberBelow(statusButtonWindowNumber)
    }

    static func menuBarContains(_ point: CGPoint, on screen: NSScreen, statusButtonWindowNumber: Int) -> Bool {
        guard let primary = NSScreen.screens.first else { return false }
        func numberBelow(_ other: Int) -> Int {
            NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: other)
        }
        func info(_ number: Int) -> [String: Any]? {
            guard number > 0, let id = CGWindowID(exactly: number),
                  let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
            else { return nil }
            return windows.first
        }
        let front = frontWindow(statusButtonWindowNumber: statusButtonWindowNumber, numberBelow: numberBelow)
        guard let window = info(front) else { return false }
        return matchesMenuBar(window, at: point, screen: screen.frame, primaryTop: primary.frame.maxY,
                              owner: { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
                              below: { info(numberBelow(front)) })
    }

    static func matchesMenuBar(_ info: [String: Any], at point: CGPoint, screen: CGRect, primaryTop: CGFloat,
                               owner: (pid_t) -> String? = { _ in nil },
                               below: () -> [String: Any]? = { nil }) -> Bool {
        // Quartz measures down from the primary display, including for screens above it.
        let location = CGPoint(x: point.x, y: primaryTop - point.y)
        func aligned(_ window: [String: Any]) -> Bool {
            guard window[kCGWindowIsOnscreen as String] as? Bool == true,
                  let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let dict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { return false }
            return abs(bounds.minX - screen.minX) < 1 && abs(bounds.maxX - screen.maxX) < 1 &&
                abs(bounds.minY - (primaryTop - screen.maxY)) < 1 && bounds.contains(location)
        }
        let menu = Int(CGWindowLevelForKey(.mainMenuWindow))
        guard aligned(info), let layer = info[kCGWindowLayer as String] as? Int else { return false }
        if layer == menu { return true }
        // macOS can put MenuBarAgent's input surface over the system bar.
        // Never look through another app's overlay or trust the agent alone.
        guard layer == Int(CGWindowLevelForKey(.statusWindow)),
              let pid = info[kCGWindowOwnerPID as String] as? pid_t, owner(pid) == "com.apple.MenuBarAgent",
              let bar = below(), bar[kCGWindowLayer as String] as? Int == menu else { return false }
        return aligned(bar)
    }
}
