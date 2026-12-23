import AppKit
import SwiftUI
import XCTest
@testable import StatusBarCore

@MainActor
final class PromptQuickTests: XCTestCase {
    final class Key: HotKeyRegistering {
        var onPress: (() -> Void)?
        var onRelease: (() -> Void)?
        var binding: ShortcutBinding?
        var conflict: String?
        func register(_ value: ShortcutBinding) -> String? {
            if conflict == nil { binding = value }
            return conflict
        }
        func unregister() { binding = nil }
    }

    private let shortcut = ShortcutBinding(keyCode: 35, modifiers: ShortcutBinding.carbonModifiers([.control, .option]))

    func testOldDocumentsStartDisabledAndConflictPreservesRegistration() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        var keys = [Key]()
        var reject = false
        owner.quick = PromptQuickController(owner: owner, makeKey: {
            let key = Key()
            if reject { key.conflict = "已占用" }
            keys.append(key)
            return key
        }, permission: { false }, stopPalette: { _ in })
        owner.restore()
        defer { owner.stop() }
        XCTAssertNil(owner.document.quickShortcut)
        let data = try JSONEncoder().encode(owner.document)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("quickShortcut"))
        XCTAssertNil(try JSONDecoder().decode(PromptDocument.self, from: data).quickShortcut)
        owner.document.enabled = true
        XCTAssertTrue(keys.isEmpty)
        let first = try XCTUnwrap(owner.quick.prepare(shortcut))
        owner.document.quickShortcut = shortcut
        owner.quick.adopt(first)
        first.discard()
        XCTAssertEqual(keys.first?.binding, shortcut)
        XCTAssertNil(try owner.quick.prepare(shortcut))
        let other = ShortcutBinding(keyCode: 34, modifiers: shortcut.modifiers)
        reject = true
        XCTAssertThrowsError(try owner.quick.prepare(other))
        XCTAssertEqual(keys.first?.binding, shortcut)
        reject = false
        let aborted = try XCTUnwrap(owner.quick.prepare(other))
        aborted.discard()
        XCTAssertNil(keys.last?.binding)
        XCTAssertEqual(keys.first?.binding, shortcut)
        owner.toggle()
        XCTAssertNil(keys.first?.binding)
        XCTAssertEqual(try owner.store.load().quickShortcut, shortcut)
        owner.toggle()
        XCTAssertEqual(keys.last?.binding, shortcut)
        let clear = try owner.quick.prepare(nil)
        owner.document.quickShortcut = nil
        owner.quick.adopt(clear)
        XCTAssertNil(keys.last?.binding)
    }

    func testPermissionAndShortcutControlThePaletteIndependently() async throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        var allowed = true
        var starts = 0
        var stops: [Bool] = []
        let quick = PromptQuickController(owner: owner, makeKey: { Key() }, permission: { allowed },
            paletteEnabled: { false }, startPalette: { mode in
                XCTAssertEqual(mode, .request)
                starts += 1
                if starts == 1 { throw PromptPaletteService.Issue.notEnabled }
                return getpid()
            }, stopPalette: { stops.append($0) })
        owner.quick = quick
        owner.restore()
        defer { owner.stop() }
        owner.document.enabled = true
        quick.refreshTrust()
        XCTAssertTrue(quick.trusted)
        XCTAssertEqual(starts, 0)
        let key = try quick.prepare(shortcut)
        owner.document.quickShortcut = shortcut
        quick.adopt(key)
        try await waitUntil { quick.componentIssue != nil }
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(quick.componentIssue, PromptPaletteService.Issue.notEnabled.message)
        quick.retry()
        try await waitUntil { starts == 2 }
        XCTAssertNil(quick.componentIssue)
        allowed = false
        quick.refreshTrust()
        XCTAssertFalse(quick.trusted)
        XCTAssertEqual(stops.last, false)
        allowed = true
        quick.refreshTrust()
        try await waitUntil { starts == 3 }
        let cleared = try quick.prepare(nil)
        owner.document.quickShortcut = nil
        quick.adopt(cleared)
        XCTAssertEqual(stops.last, true)
        XCTAssertTrue(quick.trusted)
    }

    @MainActor private final class DelayedPalette {
        var enabled = false
    }

    func testDelayedSystemApprovalResumesWithoutAnotherEnableRequest() async throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let palette = DelayedPalette()
        var starts: [PromptPaletteService.Startup] = []
        var stops: [Bool] = []
        let quick = PromptQuickController(owner: owner, makeKey: { Key() }, permission: { true },
            paletteEnabled: { palette.enabled }, startPalette: { mode in
                starts.append(mode)
                if !palette.enabled { throw PromptPaletteService.Issue.notEnabled }
                return getpid()
            }, stopPalette: { stops.append($0) })
        owner.quick = quick
        owner.document = PromptDocument(enabled: true)
        owner.document.quickShortcut = shortcut
        quick.restore()
        defer { quick.stop() }
        try await waitUntil { quick.componentIssue != nil }
        quick.refreshTrust()
        XCTAssertEqual(starts, [.request])
        XCTAssertTrue(stops.isEmpty)
        palette.enabled = true
        // No settings window, activation event or manual retry after the grant.
        try await waitUntil(timeout: .seconds(4)) { starts.count == 2 }
        quick.refreshTrust()
        XCTAssertEqual(starts, [.request, .resume])
        XCTAssertNil(quick.componentIssue)
        XCTAssertTrue(stops.isEmpty)
    }

    func testDelayedApprovalHonorsTrustAndShortcutRemoval() async throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        var trusted = true
        let palette = DelayedPalette()
        var starts: [PromptPaletteService.Startup] = []
        var stops: [Bool] = []
        let quick = PromptQuickController(owner: owner, makeKey: { Key() }, permission: { trusted },
            paletteEnabled: { palette.enabled }, startPalette: { mode in
                starts.append(mode)
                throw PromptPaletteService.Issue.notEnabled
            }, stopPalette: { stops.append($0) })
        owner.quick = quick
        owner.document = PromptDocument(enabled: true)
        owner.document.quickShortcut = shortcut
        quick.restore()
        defer { quick.stop() }
        try await waitUntil { quick.componentIssue != nil }
        trusted = false
        palette.enabled = true
        quick.refreshTrust()
        XCTAssertEqual(stops, [false])
        palette.enabled = false
        trusted = true
        quick.refreshTrust()
        try await waitUntil { quick.componentIssue != nil }
        let cleared = try quick.prepare(nil)
        owner.document.quickShortcut = nil
        quick.adopt(cleared)
        palette.enabled = true
        quick.refreshTrust()
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(starts, [.request, .request])
        XCTAssertEqual(stops, [false, true])
        XCTAssertNil(quick.componentIssue)
    }

    func testExitOfObservedProcessTriggersRecoveryWithoutAHotKey() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["10"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let pid = process.processIdentifier
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        var starts: [PromptPaletteService.Startup] = []
        let quick = PromptQuickController(owner: owner, makeKey: { Key() }, permission: { true },
            startPalette: { mode in
                starts.append(mode)
                return mode == .request ? pid : getpid()
            }, stopPalette: { _ in })
        owner.quick = quick
        owner.document = PromptDocument(enabled: true, quickShortcut: shortcut)
        quick.restore()
        defer { quick.stop() }
        try await waitUntil { quick.paletteFailureHandler != nil }
        process.terminate()
        try await waitUntil { starts.count == 2 && quick.paletteFailureHandler != nil }
        XCTAssertEqual(starts, [.request, .recover(pid)])
        XCTAssertNil(quick.componentIssue)
    }

    func testPaletteRecoveryIgnoresStaleFailuresAndLimitsRepeatedExits() async throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        var starts: [PromptPaletteService.Startup] = []
        let quick = PromptQuickController(owner: owner, makeKey: { Key() }, permission: { true },
            startPalette: { mode in starts.append(mode); return getpid() }, stopPalette: { _ in })
        owner.quick = quick
        owner.document = PromptDocument(enabled: true, quickShortcut: shortcut)
        quick.restore()
        defer { quick.stop() }
        try await waitUntil { quick.paletteFailureHandler != nil }
        let stale = try XCTUnwrap(quick.paletteFailureHandler)
        stale()
        stale()
        try await waitUntil { quick.paletteFailureHandler != nil }
        stale()
        XCTAssertEqual(starts, [.request, .recover(getpid())])
        quick.paletteFailureHandler?()
        try await waitUntil { quick.paletteFailureHandler != nil }
        quick.paletteFailureHandler?()
        XCTAssertEqual(starts, [.request, .recover(getpid()), .recover(getpid())])
        XCTAssertNil(quick.paletteFailureHandler)
        XCTAssertNotNil(quick.componentIssue)
        quick.retry()
        try await waitUntil { quick.paletteFailureHandler != nil }
        XCTAssertEqual(starts.last, .request)
        XCTAssertNil(quick.componentIssue)
    }

    func testRecoveryCannotRestartAfterRevocationOrShutdown() async throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        var starts: [PromptPaletteService.Startup] = []
        var stops: [Bool] = []
        var trusted = true
        let quick = PromptQuickController(owner: owner, makeKey: { Key() }, permission: { trusted },
            startPalette: { mode in
                starts.append(mode)
                if case .recover = mode { try? await Task.sleep(for: .seconds(5)) }
                return getpid()
            }, stopPalette: { stops.append($0) })
        owner.quick = quick
        owner.document = PromptDocument(enabled: true, quickShortcut: shortcut)
        quick.restore()
        try await waitUntil { quick.paletteFailureHandler != nil }
        trusted = false
        quick.paletteFailureHandler?()
        XCTAssertNil(quick.paletteFailureHandler)
        XCTAssertFalse(quick.trusted)
        trusted = true
        quick.refreshTrust()
        try await waitUntil { quick.paletteFailureHandler != nil }
        let failed = try XCTUnwrap(quick.paletteFailureHandler)
        failed()
        try await waitUntil { starts.last == .recover(getpid()) }
        quick.stop()
        failed()
        await Task.yield()
        XCTAssertNil(quick.paletteFailureHandler)
        XCTAssertEqual(stops, [false, false])
        XCTAssertEqual(starts, [.request, .request, .recover(getpid())])
    }

    func testChangedFocusRefusalAndUncertainDeliveryNeverRepeatInsertion() async {
        var writes = 0
        var reads = 0
        let moved = await PromptQuickRun.insert(sameTarget: { false }, send: {
            writes += 1
            return .submitted
        }, verify: { XCTFail("No write to verify"); return false })
        XCTAssertFalse(moved)
        XCTAssertEqual(writes, 0)
        let rejected = await PromptQuickRun.insert(sameTarget: { true }, send: {
            writes += 1
            return .refused
        }, verify: { XCTFail("Rejected before delivery"); return false })
        XCTAssertFalse(rejected)
        XCTAssertEqual(writes, 1)
        let uncertain = await PromptQuickRun.insert(sameTarget: { true }, send: {
            writes += 1
            return .unknown
        }, verify: { reads += 1; return false })
        XCTAssertFalse(uncertain)
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(reads, 5)
        reads = 0
        let verified = await PromptQuickRun.insert(sameTarget: { true }, send: {
            writes += 1
            return .submitted
        }, verify: { reads += 1; return reads == 2 })
        XCTAssertTrue(verified)
        XCTAssertEqual(writes, 3)
        XCTAssertEqual(reads, 2)
        let lost = await PromptQuickRun.insert(sameTarget: { true }, send: {
            writes += 1
            return .submitted
        }, verify: { reads += 1; return nil })
        XCTAssertFalse(lost)
        XCTAssertEqual(writes, 4)
        XCTAssertEqual(reads, 3)
    }

    func testClipboardGuardAndExplicitConfirmation() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let initial = board.changeCount
        board.clearContents()
        board.setString("新内容", forType: .string)
        let text = "## 小结\n含表情 👩🏽‍💻"
        XCTAssertEqual(PromptQuickRun.copy(text, to: board, ifUnchangedSince: initial), .changed)
        XCTAssertEqual(board.string(forType: .string), "新内容")
        XCTAssertEqual(PromptQuickRun.copy(text, to: board, ifUnchangedSince: board.changeCount), .copied)
        XCTAssertEqual(board.string(forType: .string), text)
        XCTAssertFalse(PromptQuickRun.supportsInsertion("com.apple.Terminal"))
        XCTAssertFalse(PromptQuickRun.supportsInsertion(""))
    }

    func testPanelSearchConfirmationAndCancel() throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let child = PromptEntry(title: "片段", blocks: [.init(text: "方案🙂")])
        let parent = PromptEntry(title: "周报", blocks: [.init(text: "# 总结\n"), .init(source: child.id, inline: true)])
        owner.document.entries = [parent, child]
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let run = PromptQuickRun(owner: owner, screen: screen, shortcut: "⌃⌥P", board: board)
        defer { run.cancel() }
        run.show(canInsert: false)
        let panel = try XCTUnwrap(run.panel)
        XCTAssertEqual(panel.frame.size, NSSize(width: 470, height: 322))
        XCTAssertEqual(panel.level.rawValue, NSWindow.Level.screenSaver.rawValue - 1)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.backgroundColor, .clear)
        XCTAssertEqual(panel.frame.midX, screen.visibleFrame.midX, accuracy: 1)
        let query = try XCTUnwrap(panel.firstResponder as? NSTextView)
        func key(_ code: UInt16, _ characters: String) throws {
            query.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        try key(125, "\u{F701}")
        XCTAssertEqual(panel.search.position, 1)
        query.insertText("不存在的标题", replacementRange: query.selectedRange())
        XCTAssertNil(panel.search.current)
        try key(36, "\r")
        XCTAssertTrue(panel.isVisible)
        query.selectAll(nil)
        query.insertText("周报", replacementRange: query.selectedRange())
        XCTAssertEqual(panel.search.current, parent.id)
        board.clearContents()
        board.setString("保留", forType: .string)
        try key(48, "\t")
        XCTAssertEqual(board.string(forType: .string), "保留")
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.search.current, parent.id)
        XCTAssertNil(owner.frequency.scores()[parent.id])
        try key(36, "\r")
        XCTAssertEqual(board.string(forType: .string), "# 总结\n方案🙂")
        XCTAssertFalse(panel.isVisible)
        XCTAssertNotNil(owner.frequency.scores()[parent.id])
        let count = board.changeCount
        let next = PromptQuickRun(owner: owner, screen: screen, shortcut: "⌃⌥P", board: board)
        next.show(canInsert: false)
        next.cancel()
        XCTAssertNil(next.panel)
        XCTAssertEqual(board.changeCount, count)
    }

    func testSettingsRecordCancelDeleteAndSaveWithoutAPIKey() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let key = Key()
        owner.quick = PromptQuickController(owner: owner, makeKey: { key }, permission: { false }, stopPalette: { _ in })
        owner.restore()
        defer { owner.stop() }
        let existing = PromptConnection(keySuffix: "0000")
        owner.document = PromptDocument(enabled: true, connections: [existing], selectedConnection: existing.id)
        owner.dialog = .settings
        let settings = NSHostingView(rootView: PromptSettings(owner: owner, initialPage: .quick))
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: settings.fittingSize),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = settings
        win.alphaValue = 0
        win.orderFront(nil)
        defer { win.orderOut(nil) }
        settings.layoutSubtreeIfNeeded()
        func recorder(_ view: NSView) -> PromptKeyButton? {
            if let button = view as? PromptKeyButton { return button }
            for child in view.subviews {
                if let button = recorder(child) { return button }
            }
            return nil
        }
        let button = try XCTUnwrap(recorder(settings))
        func record(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) async throws {
            button.performClick(nil)
            XCTAssertTrue(owner.quick.recording)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: 0, windowNumber: win.windowNumber, context: nil,
                characters: "p", charactersIgnoringModifiers: "p", isARepeat: false, keyCode: code))
            XCTAssertTrue(button.accept(event))
            await Task.yield()
            settings.layoutSubtreeIfNeeded()
            XCTAssertFalse(owner.quick.recording)
        }
        try await record(35, [.option, .control])
        try await record(53)
        XCTAssertEqual(button.title, shortcut.display)
        try await record(51)
        XCTAssertEqual(button.title, "录制快捷键")
        try await record(35, [.option, .control])
        XCTAssertNil(owner.document.quickShortcut)
        let originalSize = settings.bounds.size
        func click(_ point: NSPoint) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                win.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            await Task.yield()
            settings.layoutSubtreeIfNeeded()
        }
        try await click(NSPoint(x: 480, y: originalSize.height - 26))
        XCTAssertEqual(settings.bounds.size, originalSize)
        try await click(NSPoint(x: 596, y: originalSize.height - 26))
        XCTAssertEqual(button.title, shortcut.display)
        try await click(NSPoint(x: originalSize.width - 36, y: 25))
        try await waitUntil { owner.dialog == nil }
        let persisted = try owner.store.load()
        XCTAssertEqual(persisted.quickShortcut, shortcut)
        XCTAssertEqual(persisted.connections, [existing])
        XCTAssertEqual(key.binding, shortcut)
    }
}
