import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
final class PromptFindTests: XCTestCase {
    func testSearchUsesLiveTextAndPaintsAroundDeletedCharacters() {
        let block = PromptBlock(text: "🍏截图? A.C a.c aXc ??", marks: [
            .init(range: .init(location: 0, length: 0), removed: "消失"),
            .init(range: .init(location: 3, length: 0), removed: "旧"),
            .init(range: .init(location: 3, length: 1))
        ])
        let doc = PromptDocument(draft: [block])
        let visible = PromptFindText(doc, showMarks: true)
        let hidden = PromptFindText(doc, showMarks: false)
        XCTAssertTrue(visible.matches("旧").ranges.isEmpty)
        XCTAssertTrue(visible.matches("").pieces.isEmpty)
        XCTAssertEqual(visible.matches("a.c").ranges.count, 2)
        XCTAssertEqual(visible.matches("?").ranges.count, 3)
        XCTAssertEqual(visible.matches("🍏").pieces.first?.range, NSRange(location: 2, length: 2))
        let matches = visible.matches("截图")
        XCTAssertEqual(matches.ranges.map(\.location), [4])
        XCTAssertEqual(matches.pieces.map(\.range), [.init(location: 4, length: 1), .init(location: 6, length: 1)])
        XCTAssertEqual(matches.pieces.map(\.index), [0, 0])
        XCTAssertEqual(hidden.matches("截图").pieces.map(\.range), [.init(location: 2, length: 2)])
    }

    func testBracesAreLiteralAndSearchSkipsSourceLabelsAndImageIDs() {
        let item = PromptEntry(title: "标签", blocks: [.init(text: "正文{{项目}}⟦图:ABCD⟧")])
        let doc = PromptDocument(entries: [item], draft: [.init(text: "找"), .init(source: item.id, inline: true)])
        let source = PromptFindText(doc, showMarks: true)
        XCTAssertEqual(source.matches("{{项目}}").ranges.map(\.location), [4])
        XCTAssertEqual(source.matches("找正文").pieces.map(\.range),
                       [.init(location: 0, length: 1), .init(location: 2, length: 2)])
        for hidden in ["标签", "ABCD"] { XCTAssertTrue(source.matches(hidden).ranges.isEmpty) }
    }

    func testLargeDraftRestrictsDrawingToVisiblePieces() {
        let doc = PromptDocument(draft: [.init(text: String(repeating: "示例?\n", count: 30_000))])
        let hits = PromptFindText(doc, showMarks: false).matches("例?")
        XCTAssertEqual(hits.ranges.count, 30_000)
        XCTAssertEqual(hits.visible(in: .init(location: 104_002, length: 7)).map(\.index), [26000, 26001])
        XCTAssertTrue(hits.visible(in: .init(location: 120_000, length: 50)).isEmpty)
    }

    func testRefreshOnEditUndoRedoAIAndReset() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        owner.type("苹果", range: .init())
        let find = owner.find
        find.open(owner)
        find.search("苹果", in: owner)
        XCTAssertEqual(find.counter, "1/1")
        owner.type("苹果", range: owner.selection)
        find.move(-1, in: owner)
        XCTAssertEqual(find.counter, "2/2")
        owner.type("苹果", range: .init())
        XCTAssertEqual(find.count, 3)
        owner.undoDraft()
        XCTAssertEqual(find.count, 2)
        owner.redoDraft()
        XCTAssertEqual(find.count, 3)
        owner.change(.ai(UUID())) { $0.draft[0].revise(.init(location: 0, length: 4), to: "橙子") }
        XCTAssertEqual(find.counter, "1/1")
        XCTAssertEqual(find.matches.ranges.map(\.location), [6])
        owner.showMarks = false
        XCTAssertEqual(find.matches.ranges.map(\.location), [2])
        find.close(owner)
        find.open(owner)
        XCTAssertEqual(find.query, "苹果")
        owner.resetDraft()
        XCTAssertFalse(find.isOpen)
        XCTAssertEqual(find.query, "")
        XCTAssertEqual(find.count, 0)
    }

    func testPanelFocusShortcutsAndScrollingLeaveDraftAndSelectionIntact() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        owner.document.enabled = true
        let text = "初始\n截图\n" + String(repeating: "内容\n", count: 80) + "截图\n截图"
        owner.type(text, range: .init())
        let original = (text as NSString).range(of: "初始")
        owner.select(original)
        let history = owner.history.back.count
        let panel = try XCTUnwrap(owner.panelContent.show(.zero, screen, false))
        panel.setContentSize(.init(width: 760, height: 525))
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        let root = try XCTUnwrap(panel.contentView)
        root.layoutSubtreeIfNeeded()
        let draft = try XCTUnwrap(owner.textView)
        let scroll = try XCTUnwrap(draft.enclosingScrollView)
        try await waitUntil { scroll.frame.height > 100 }
        let frame = scroll.frame
        let find = owner.find
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            if flags.contains(.command) { XCTAssertTrue(panel.performKeyEquivalent(with: event)) }
            else { panel.sendEvent(event) }
        }
        XCTAssertTrue(panel.makeFirstResponder(draft))
        try key(3, "f", .command)
        try await waitUntil { find.focused }
        XCTAssertEqual(scroll.frame, frame)
        XCTAssertEqual(find.query, "初始")
        XCTAssertEqual(find.counter, "1/1")
        let editor = try XCTUnwrap(find.field?.currentEditor() as? NSTextView)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 2))
        editor.insertText("没有命中", replacementRange: editor.selectedRange())
        XCTAssertEqual(find.counter, "0/0")
        try key(3, "f", .command)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 4))
        editor.setMarkedText("jietu", selectedRange: .init(location: 5, length: 0), replacementRange: editor.selectedRange())
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(find.query, "没有命中")
        editor.insertText("截图", replacementRange: editor.markedRange())
        XCTAssertEqual(find.counter, "1/3")
        try key(36, "\r")
        XCTAssertEqual(find.counter, "2/3")
        try await waitUntil { draft.visibleRect.minY > 200 }
        try key(36, "\r", .shift)
        XCTAssertEqual(find.counter, "1/3")
        try key(5, "g", [.command, .shift])
        XCTAssertEqual(find.counter, "3/3")
        try key(5, "g", .command)
        XCTAssertEqual(find.counter, "1/3")
        try key(36, "\r")
        let position = draft.visibleRect.minY
        try key(53, "\u{1b}")
        try await waitUntil { !find.isOpen && panel.firstResponder === draft }
        XCTAssertEqual(draft.visibleRect.minY, position, accuracy: 1)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(owner.document.composition.raw, text)
        XCTAssertEqual(draft.selectedRange(), original)
        XCTAssertEqual(owner.selection, original)
        XCTAssertEqual(owner.history.back.count, history)
        let scope = try PromptScope(owner.document, selection: owner.selection, preset: .markdown, instruction: "")
        XCTAssertEqual(scope.text, "初始")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(board.string(forType: .string), "初始")
        panel.makeFirstResponder(nil)
        try key(3, "f", .command)
        try await waitUntil { owner.browser.searchFocused }
        XCTAssertFalse(find.isOpen)
    }
}
