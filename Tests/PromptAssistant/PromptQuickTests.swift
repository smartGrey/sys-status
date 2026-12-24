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
        }, permission: { .unauthorized })
        owner.restore()
        defer { owner.stop() }
        XCTAssertEqual(owner.quick.settingsStatus(for: nil), .unconfigured)
        XCTAssertEqual(owner.quick.settingsStatus(for: shortcut).title, "保存快捷键后启用")
        XCTAssertNil(owner.document.quickShortcut)
        let data = try JSONEncoder().encode(owner.document)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("quickShortcut"))
        XCTAssertNil(try JSONDecoder().decode(PromptDocument.self, from: data).quickShortcut)
        owner.document.enabled = true
        XCTAssertTrue(keys.isEmpty)
        let first = try XCTUnwrap(owner.quick.prepare(shortcut))
        owner.document.quickShortcut = shortcut
        owner.quick.adopt(first)
        XCTAssertEqual(owner.quick.access, .unauthorized)
        XCTAssertEqual(owner.quick.settingsStatus(for: nil).title, "保存后停用")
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
        XCTAssertEqual(owner.quick.settingsStatus(for: nil), .unconfigured)
        XCTAssertNil(keys.last?.binding)
    }

    func testPermissionChangesNeverDisableTheCopyShortcut() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let key = Key()
        var access = PromptPasteStatus.unauthorized
        let quick = PromptQuickController(owner: owner, makeKey: { key }, permission: { access })
        owner.quick = quick
        owner.document = PromptDocument(enabled: true, quickShortcut: shortcut)
        quick.restore()
        defer { quick.stop() }
        for state in [PromptPasteStatus.unauthorized, .restricted, .ready, .unauthorized] {
            access = state
            quick.refreshTrust()
            XCTAssertEqual(quick.settingsStatus(for: shortcut), state)
            XCTAssertEqual(key.binding, shortcut)
            XCTAssertEqual(state.panelHelp == nil, state == .ready)
        }
    }

    func testSelectionAndReadOnlyTerminalPolicy() {
        typealias Selection = PromptInputFocus.Selection
        let caret = Selection.range(NSRange(location: 5, length: 0))
        XCTAssertTrue(caret.matches(caret))
        XCTAssertFalse(caret.matches(.range(NSRange(location: 6, length: 0))))
        XCTAssertFalse(caret.matches(.range(NSRange(location: 5, length: 2))))
        XCTAssertFalse(caret.matches(.unsupported))
        XCTAssertFalse(caret.matches(nil))
        XCTAssertTrue(Selection.unsupported.matches(.unsupported))
        XCTAssertTrue(PromptInputFocus.accepts(role: kAXTextFieldRole, editable: true,
                                               terminal: false, selection: .unsupported))
        XCTAssertTrue(PromptInputFocus.accepts(role: kAXTextAreaRole, editable: false,
                                               terminal: true, selection: caret))
        XCTAssertFalse(PromptInputFocus.accepts(role: kAXTextAreaRole, editable: false,
                                                terminal: true, selection: .unsupported))
        XCTAssertFalse(PromptInputFocus.accepts(role: kAXTextAreaRole, editable: false,
                                                terminal: false, selection: caret))
        XCTAssertFalse(PromptInputFocus.accepts(role: kAXStaticTextRole, editable: true,
                                                terminal: true, selection: caret))
    }

    func testPanelLosingAXFocusIsNotEvidenceOfMovement() {
        typealias Focus = PromptInputFocus
        let caret = Focus.Selection.range(NSRange(location: 7, length: 0))
        let other = Focus.Selection.range(NSRange(location: 7, length: 2))
        func check(_ window: Bool?, _ field: Bool?, _ selection: Focus.Selection?) -> Focus.Check {
            Focus.compare(sameWindow: window, sameField: field, start: caret, current: selection)
        }
        // Cursor can send AXFocusedUIElementChanged while the panel is key,
        // then return no focused element until the panel is dismissed.
        for gap in [check(true, nil, nil), check(nil, nil, nil), check(nil, true, caret),
                    check(true, true, nil), check(true, true, .unsupported)] {
            XCTAssertEqual(gap, .unavailable)
            XCTAssertFalse(gap.shouldNotify)
        }
        XCTAssertEqual(check(true, true, caret), .current)
        XCTAssertFalse(Focus.Check.current.shouldNotify)
        for change in [check(false, nil, nil), check(nil, false, nil), check(true, true, other),
                       check(nil, true, other)] {
            XCTAssertEqual(change, .moved)
            XCTAssertTrue(change.shouldNotify)
        }
        XCTAssertTrue(Focus.Check.protected.shouldNotify)
        XCTAssertTrue(Focus.Check.unauthorized.shouldNotify)
        XCTAssertEqual(Focus.compare(sameWindow: true, sameField: true, start: .unsupported,
                                     current: .unsupported), .current)
        XCTAssertEqual(Focus.compare(sameWindow: true, sameField: true, start: .unsupported,
                                     current: nil), .unavailable)
    }

    func testOnlyIncompleteFocusCanBeRecheckedAfterDismissal() async {
        typealias Check = PromptInputFocus.Check
        for outcome in [Check.current, .moved, .protected, .unauthorized] {
            var reads = 0
            let immediate = await PromptInputFocus.afterDismissal {
                reads += 1
                return outcome
            }
            XCTAssertEqual(immediate, outcome)
            XCTAssertEqual(reads, 1)
            reads = 0
            let recovered = await PromptInputFocus.afterDismissal {
                reads += 1
                return reads == 1 ? .unavailable : outcome
            }
            XCTAssertEqual(recovered, outcome)
            XCTAssertEqual(reads, 2)
        }
        var reads = 0
        let missing = await PromptInputFocus.afterDismissal {
            reads += 1
            return .unavailable
        }
        XCTAssertEqual(missing, .unavailable)
        XCTAssertLessThanOrEqual(reads, 3)
    }

    func testTakeOverwritesPreviousCopyButNeverPastesANewerClipboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("面板打开后复制的内容", forType: .string)
        let text = "引用 A🙂\n\n引用 B"
        guard case .written(let generation) = PromptQuickRun.copy(text, to: board, countAtChoice: board.changeCount) else {
            return XCTFail("Expected a new clipboard generation")
        }
        var posts = 0
        XCTAssertEqual(PromptQuickRun.paste(from: board, generation: generation, permitted: false) {
            XCTFail("Input position changed"); return true
        }, .copyOnly)
        XCTAssertEqual(PromptQuickRun.paste(from: board, generation: generation, permitted: true) {
            posts += 1; return true
        }, .sent)
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(board.string(forType: .string), text)
        board.clearContents()
        board.setString("其他应用刚刚复制", forType: .string)
        XCTAssertEqual(PromptQuickRun.paste(from: board, generation: generation, permitted: true) {
            XCTFail("Should never paste another application's data"); return true
        }, .changed)
        XCTAssertEqual(PromptQuickRun.copy(text, to: board, countAtChoice: generation), .changed)
        XCTAssertEqual(board.string(forType: .string), "其他应用刚刚复制")
    }

    func testLegacyCleanupRechecksIdentityAndRetriesWithNoPersistedFlag() async throws {
        let directory = try temporaryDirectory().resolvingSymlinksInPath()
        let file = directory.appendingPathComponent("NetRatePromptPalette.app")
        let keep = directory.appendingPathComponent("Keep.app")
        let fm = FileManager.default
        try fm.createDirectory(at: keep, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: file, withDestinationURL: keep)
        do {
            try await LegacyPromptPalette.retire(in: directory, verify: { _ in Data([1]) },
                                              deactivate: { _ in XCTFail("Symlink"); return false })
            XCTFail("Symlink must be left untouched")
        } catch {}
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        try fm.removeItem(at: file)
        try fm.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try await LegacyPromptPalette.retire(in: directory, verify: { _ in nil },
                                              deactivate: { _ in XCTFail("Untrusted"); return false })
            XCTFail("Unverified package must survive")
        } catch {}
        let marker = file.appendingPathComponent("identity")
        try Data([1]).write(to: marker)
        let verify: @Sendable (URL) -> Data? = { try? Data(contentsOf: $0.appendingPathComponent("identity")) }
        do {
            try await LegacyPromptPalette.retire(in: directory, verify: verify, deactivate: { _ in false })
            XCTFail("Failed deactivation must preserve the package")
        } catch {}
        do {
            try await LegacyPromptPalette.retire(in: directory, verify: verify, deactivate: { _ in
                try? Data([2]).write(to: marker)
                return true
            })
            XCTFail("Replacement package must survive")
        } catch {}
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        try await LegacyPromptPalette.retire(in: directory, verify: verify, deactivate: { _ in true })
        try await LegacyPromptPalette.retire(in: directory, verify: verify, deactivate: { _ in XCTFail("Gone"); return false })
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertTrue(fm.fileExists(atPath: keep.path))
    }

    func testShiftReturnCopiesOnlyAndReturnTabAndClickUseTheDefaultAction() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.document.entries = [PromptEntry(title: "常用语", blocks: [.init(text: "收到，谢谢")])]
        let panel = PromptQuickPanel(owner: owner)
        let query = try XCTUnwrap(panel.contentView?.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }.first)
        var actions: [Bool] = []
        panel.finish = { id, copyOnly in if id != nil { actions.append(copyOnly) } }
        func key(_ code: UInt16, shift: Bool, repeated: Bool = false) throws {
            let text = code == 48 ? "\t" : "\r"
            query.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: shift ? [.shift] : [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: code)))
        }
        try key(36, shift: true)
        try key(76, shift: true)
        try key(36, shift: false)
        try key(48, shift: false)
        panel.choose()
        try key(36, shift: true, repeated: true)
        try key(36, shift: false, repeated: true)
        XCTAssertEqual(actions, [true, true, false, false, false])
        query.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
                            replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(query.hasMarkedText())
        panel.choose(copyOnly: true)
        panel.choose()
        XCTAssertEqual(actions.count, 5)
    }

    func testPanelSearchCopyOnlyFeedbackAndCancel() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let child = PromptEntry(title: "片段", blocks: [.init(text: "方案🙂")])
        let parent = PromptEntry(title: "周报", blocks: [.init(text: "# 总结\n\n"), .init(source: child.id, inline: true)])
        owner.document.entries = [parent, child]
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let run = PromptQuickRun(owner: owner, screen: screen, board: board)
        defer { run.cancel() }
        run.show(access: .unauthorized)
        let panel = try XCTUnwrap(run.panel)
        XCTAssertEqual(panel.frame.size, NSSize(width: 470, height: 322))
        XCTAssertEqual(panel.level.rawValue, NSWindow.Level.screenSaver.rawValue - 1)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.backgroundColor, .clear)
        XCTAssertEqual(panel.frame.midX, screen.visibleFrame.midX, accuracy: 1)
        XCTAssertTrue(panel.allowsToolTipsWhenApplicationIsInactive)
        let footer = try XCTUnwrap(panel.contentView).subviews
        let labels = footer.compactMap { $0 as? NSTextField }
        let hint = try XCTUnwrap(labels.first { $0.stringValue == "未获得授权" })
        let tips = try XCTUnwrap(labels.first { $0.stringValue.contains("↩  复制") })
        let icon = try XCTUnwrap(footer.compactMap { $0 as? NSImageView }.first { $0.toolTip != nil })
        XCTAssertEqual(icon.toolTip, hint.toolTip)
        XCTAssertTrue(hint.toolTip?.contains("辅助功能") == true)
        XCTAssertTrue(hint.toolTip?.contains("提示词助手 → 设置 → 快捷面板") == true)
        XCTAssertLessThanOrEqual(hint.intrinsicContentSize.width, hint.frame.width)
        XCTAssertLessThanOrEqual(hint.frame.maxX, tips.frame.minX)
        panel.updateStatus(.ready)
        XCTAssertTrue(tips.stringValue.contains("↩  粘贴"))
        XCTAssertTrue(icon.isHidden)
        XCTAssertEqual(hint.stringValue, "⇧↩  只复制")
        XCTAssertNil(hint.toolTip)
        run.updateAccess(.ready)
        XCTAssertEqual(hint.stringValue, "未检测到输入框")
        XCTAssertTrue(tips.stringValue.contains("↩  复制"))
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
        let beforePreview = board.changeCount
        try await waitUntil { panel.preview.shown == parent.id }
        XCTAssertEqual(board.changeCount, beforePreview)
        XCTAssertNil(owner.frequency.scores()[parent.id])
        XCTAssertTrue(panel.firstResponder === query)
        board.clearContents()
        board.setString("保留", forType: .string)
        let previous = OperationFeedback.deliver
        var messages: [String] = []
        OperationFeedback.deliver = { message, _ in messages.append(message) }
        defer { OperationFeedback.deliver = previous }
        try key(48, "\t")
        try await waitUntil { run.panel == nil }
        XCTAssertEqual(messages, ["已复制，按 ⌘V 粘贴"])
        XCTAssertEqual(board.string(forType: .string), "# 总结\n\n方案🙂")
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.preview.shown)
        XCTAssertTrue(panel.childWindows?.isEmpty ?? true)
        XCTAssertNotNil(owner.frequency.scores()[parent.id])
        let copyOnly = PromptQuickRun(owner: owner, screen: screen, board: board)
        copyOnly.show(access: .unauthorized)
        copyOnly.panel?.choose(copyOnly: true)
        try await waitUntil { copyOnly.panel == nil }
        XCTAssertEqual(messages.last, "已复制")
        XCTAssertNil(copyOnly.panel)
        let count = board.changeCount
        let next = PromptQuickRun(owner: owner, screen: screen, board: board)
        next.show(access: .unauthorized)
        next.cancel()
        XCTAssertNil(next.panel)
        XCTAssertEqual(board.changeCount, count)
    }

    func testSettingsRecordCancelDeleteAndSaveWithoutAPIKey() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let key = Key()
        owner.quick = PromptQuickController(owner: owner, makeKey: { key }, permission: { .unauthorized })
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
