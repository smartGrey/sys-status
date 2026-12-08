import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
final class WindowPresentationTests: XCTestCase {
    func testRaisePreservesOrderAndChildWindowsAndSkipsHiddenWindows() async throws {
        let presentation = WindowPresentation()
        let rect = NSRect(x: 120, y: 120, width: 150, height: 80)
        let windows = (0..<6).map { _ in
            NSWindow(contentRect: rect, styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        }
        for window in windows { window.isReleasedWhenClosed = false }
        let (back, front, child) = (windows[0], windows[1], windows[2])
        let (hidden, minimized, cover) = (windows[3], windows[4], windows[5])
        defer {
            front.removeChildWindow(child)
            for window in windows { window.close() }
        }
        for window in [back, front, hidden, minimized] { presentation.track(window) }
        if let screen = NSScreen.screens.dropFirst().first {
            back.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY))
        }
        let backFrame = back.frame
        minimized.orderFront(nil)
        minimized.miniaturize(nil)
        try await waitUntil { minimized.isMiniaturized }
        back.orderFrontRegardless()
        front.orderFrontRegardless()
        front.addChildWindow(child, ordered: .above)
        cover.makeKeyAndOrderFront(nil)
        let key = NSApp.keyWindow
        func order() -> [Int] {
            (NSWindow.windowNumbers(options: []) ?? []).map(\.intValue).filter { id in
                [back, front, child, cover].contains { $0.windowNumber == id }
            }
        }
        presentation.raiseOpenWindows(from: child)
        XCTAssertEqual(order(), [child, front, back, cover].map(\.windowNumber))
        XCTAssertTrue(NSApp.keyWindow === key)
        XCTAssertEqual(back.frame, backFrame)
        XCTAssertFalse(hidden.isVisible)
        XCTAssertTrue(minimized.isMiniaturized)
        presentation.raiseOpenWindows(from: back)
        XCTAssertEqual(order(), [back, child, front, cover].map(\.windowNumber))
    }
}
