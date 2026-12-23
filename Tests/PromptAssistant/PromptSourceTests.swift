import SwiftUI
import XCTest
@testable import StatusBarCore

@MainActor
final class PromptSourceTests: XCTestCase {
    private let asset = PromptEntry(title: "读者", blocks: [.init(text: "请面向{{读者=开发者|开发者|设计师}}说明。")],
                                    allowsAIReference: false)
    private let frame = NSRect(x: 0, y: 0, width: 450, height: 320)

    private func owner(_ provider: ScriptedProvider = ScriptedProvider([])) throws -> PromptController {
        _ = NSApplication.shared
        let agent = PromptAgent { session, _ in try await session.run(provider: provider, key: "test") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()), agent: agent)
        owner.restore()
        let connection = PromptConnection()
        owner.document = PromptDocument(enabled: true, entries: [asset], draft: [.init(text: "原稿")],
                                        connections: [connection], selectedConnection: connection.id)
        return owner
    }

    private func input(_ owner: PromptController, answering: Bool = false) -> PromptInputView {
        let view = PromptInputView(frame: frame)
        let agent = owner.agent
        let binding = Binding(get: { answering ? agent.noteInput : agent.instructionInput },
                              set: { if answering { agent.noteInput = $0 } else { agent.instructionInput = $0 } })
        view.configure(.init(value: binding, label: "测试", owner: owner, lines: 4))
        return view
    }

    private func type(_ value: String, _ view: NSTextView) {
        view.insertText(value, replacementRange: view.selectedRange())
    }

    func testKeyboardCopiesReportOnceOnSourceScreenAndButtonsStayInline() throws {
        let owner = try owner()
        let board = NSPasteboard.withUniqueName()
        owner.keyboardPasteboard = board
        let previous = OperationFeedback.deliver
        defer {
            OperationFeedback.deliver = previous
            owner.stop()
            board.releaseGlobally()
        }
        let screen = try XCTUnwrap(NSScreen.screens.first(where: { $0 != NSScreen.main }) ?? NSScreen.main)
        let area = screen.visibleFrame
        let anchor = NSRect(x: area.midX, y: area.maxY, width: 20, height: 22)
        let panel = try XCTUnwrap(owner.panelContent.show(anchor, screen, false))
        panel.alphaValue = 0
        panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.midY - panel.frame.height / 2))
        panel.makeKeyAndOrderFront(nil)
        panel.contentView?.layoutSubtreeIfNeeded()
        let draft = try XCTUnwrap(owner.textView)
        XCTAssertTrue(panel.makeFirstResponder(draft))
        var messages = [String]()
        OperationFeedback.deliver = { message, target in
            XCTAssertEqual(target, screen)
            messages.append(message)
        }
        func key(_ letter: String, _ code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
            XCTAssertTrue(panel.performKeyEquivalent(with: event))
        }
        owner.select(.init(location: 1, length: 0))
        draft.sync()
        board.setString("保留", forType: .string)
        try key("c", 8)
        XCTAssertEqual(board.string(forType: .string), "保留")
        try key("\r", 36)
        XCTAssertEqual(board.string(forType: .string), "原稿")
        owner.select(.init(location: 1, length: 1))
        draft.sync()
        try key("c", 8)
        XCTAssertEqual(board.string(forType: .string), "稿")
        try key("\r", 36)
        XCTAssertEqual(messages, ["请先选择文字，⌘Enter 可复制全文", "已复制全文", "已复制选区", "已复制选区"])
        XCTAssertEqual(panel.firstResponder, draft)
        XCTAssertNil(owner.copied)
        messages.removeAll()
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(owner.copied, owner.document.draftID)
        XCTAssertTrue(messages.isEmpty)
        XCTAssertTrue(panel.makeFirstResponder(nil))
        owner.browser.select(asset.id, owner)
        owner.browser.listFocused = true
        try key("c", 8)
        XCTAssertEqual(board.string(forType: .string), asset.blocks[0].text)
        XCTAssertEqual(messages, ["已复制提示词"])
    }

    func testEditorAndInputCopyFeedbackAndInvalidContent() throws {
        let owner = try owner()
        let board = NSPasteboard.withUniqueName()
        let previous = OperationFeedback.deliver
        defer {
            OperationFeedback.deliver = previous
            owner.stop()
            board.releaseGlobally()
        }
        let toast = OperationFeedback.shortcut
        var messages = [String]()
        OperationFeedback.deliver = { text, _ in messages.append(text) }
        let edit = PromptLibraryEdit(entry: asset, library: owner.library)
        let editor = PromptTextView(frame: frame)
        editor.configure(owner, edit: edit)
        editor.setSelectedRange(.init(location: 0, length: 3))
        editor.copyFromKeyboard(to: board, toast: toast)
        XCTAssertEqual(board.string(forType: .string), "请面向")
        let prompt = input(owner)
        type("助手输入", prompt)
        prompt.setSelectedRange(.init(location: 2, length: 2))
        prompt.copyFromKeyboard(to: board, toast: toast)
        XCTAssertEqual(board.string(forType: .string), "输入")
        XCTAssertFalse(owner.copy("", id: asset.id, to: board, toast: toast))
        XCTAssertFalse(owner.copy("⟦图:AA⟧", id: asset.id, to: board, toast: toast))
        XCTAssertEqual(board.string(forType: .string), "输入")
        XCTAssertEqual(messages, ["已复制", "已复制", "没有可复制的内容", "图片已失效，请重新插入"])
        XCTAssertNil(owner.copied)
        XCTAssertNil(owner.issue)
    }

    func testSourceRangesOnChineseTablesCodeAndGoal() throws {
        let raw = """
        /goal ## 复核 📦

        | 任务 | 说明 |
        | --- | ---: |
        | {{格式}} | **保留数字** |

        - [x] \u{0060}a_b\u{0060} [文档](./README.md)
        > 引用~~删除~~

        ```sh
        # 代码
        echo "**不加粗**"
        ```
        """
        let result = PromptMarkdown.parse(raw, protected: [])
        let ns = raw as NSString
        func has(_ style: PromptMarkdown.Style, _ key: String) -> Bool {
            let range = ns.range(of: key)
            return result.spans.contains { $0.style == style && NSIntersectionRange($0.range, range) == range }
        }
        XCTAssertTrue(has(.heading(2), "## 复核 📦"))
        XCTAssertFalse(has(.heading(2), "/goal"))
        XCTAssertTrue(has(.table, "任务"))
        XCTAssertTrue(has(.strong, "保留数字"))
        XCTAssertTrue(has(.marker, "| --- | ---: |"))
        XCTAssertTrue(has(.item(6), "- [x]"))
        XCTAssertTrue(has(.link, "文档"))
        XCTAssertTrue(has(.strike, "删除"))
        XCTAssertTrue(has(.quote, "引用"))
        XCTAssertTrue(has(.code, "a_b"))
        XCTAssertTrue(has(.code, "echo"))
        XCTAssertFalse(has(.heading(1), "代码"))
        XCTAssertFalse(has(.strong, "不加粗"))
        XCTAssertTrue(result.spans.allSatisfy { Range($0.range, in: raw) != nil })
    }

    func testLayeringLeavesSourceSelectionAndDiffIntact() throws {
        let owner = try owner()
        defer { owner.stop() }
        let source = "# 标题\n\n- **新增** {{主题}}"
        let r = (source as NSString).range(of: "新增")
        owner.document.draft = [.init(text: source, marks: [.init(range: .init(location: r.location, length: 0), removed: "原文"),
                                                          .init(range: r)])]
        owner.selection = r
        owner.showMarks = true
        let view = PromptTextView(frame: frame)
        view.configure(owner)
        let storage = try XCTUnwrap(view.textStorage)
        func attr(_ key: NSAttributedString.Key, _ text: String) -> Any? {
            storage.attribute(key, at: (storage.string as NSString).range(of: text).location, effectiveRange: nil)
        }
        XCTAssertEqual(storage.string, "# 标题\n\n- **原文新增** {{主题}}")
        XCTAssertGreaterThan(try XCTUnwrap(attr(.font, "标题") as? NSFont).pointSize, 16)
        XCTAssertGreaterThan(try XCTUnwrap(attr(.paragraphStyle, "新增") as? NSParagraphStyle).headIndent, 0)
        XCTAssertNotNil(attr(.strikethroughStyle, "原文"))
        XCTAssertEqual(attr(.foregroundColor, "新增") as? NSColor, PromptInk.addition)
        XCTAssertNil(attr(.attachment, "{{主题}}"))
        owner.showMarks = false
        view.sync()
        XCTAssertFalse(storage.string.contains("原文"))
        XCTAssertEqual(owner.selection, r)
        XCTAssertEqual(owner.document.composition.raw, source)
        XCTAssertEqual((storage.string as NSString).substring(with: view.selectedRange()), "新增")
    }

    func testLongDocumentDropsStaleAnalysis() async throws {
        let highlighter = PromptHighlight()
        var applied = 0
        let long = String(repeating: "一段内容及 **强调**\n\n", count: 300)
        highlighter.update("# 旧稿\n" + long, protected: []) { applied += 100 }
        highlighter.update("## 新稿\n" + long, protected: []) { applied += 1 }
        try await waitUntil { applied > 0 }
        XCTAssertEqual(applied, 1)
        XCTAssertTrue(highlighter.syntax.spans.contains { $0.style == .heading(2) })
        XCTAssertFalse(highlighter.syntax.spans.contains { $0.style == .heading(1) })
    }

    func testTriggerBoundariesAndCancellation() throws {
        for s in ["me", "https://test.org/", "[文档](dir/", "`示例", "```swift\n", "~~~\nabc\n", "\\", "    "] {
            XCTAssertFalse(PromptMention.allowed(in: s, at: s.utf16.count), s)
        }
        for s in ["", "请按", "📦 ", "`网络` ", "```\nx\n```\n"] {
            XCTAssertTrue(PromptMention.allowed(in: s, at: s.utf16.count), s)
        }
        let owner = try owner()
        defer { owner.stop() }
        let view = input(owner)
        type("test@example.com", view)
        XCTAssertNil(view.suggestions)
        type("，请按", view)
        type("＠", view)
        type("读者", view)
        XCTAssertEqual(view.suggestions?.current, asset.id)
        view.endMention()
        XCTAssertTrue(owner.agent.instruction.hasSuffix("＠读者"))
        type("。", view)
        XCTAssertNil(view.suggestions)
    }

    func testDraftReplacesOnlyQueryAfterLiteralBracesAndUndo() throws {
        let owner = try owner()
        defer { owner.stop() }
        owner.document.draft = [.init(text: "{{项目}}请处理🍎")]
        let view = PromptTextView(frame: frame)
        owner.select(.init(location: "{{项目}}请".utf16.count, length: 0))
        view.configure(owner)
        type("@", view)
        type("读", view)
        XCTAssertEqual(view.suggestions?.current, asset.id)
        let before = owner.document.composition.raw
        view.chooseMention(asset.id)
        XCTAssertEqual(owner.document.composition.raw, "{{项目}}请" + asset.blocks[0].text + "处理🍎")
        XCTAssertEqual(owner.document.draft.compactMap(\.source), [asset.id])
        owner.undoDraft()
        XCTAssertEqual(owner.document.composition.raw, before)
    }

    func testEditorReplacesQueryWithLinkExcludesCycleAndSupportsUndo() throws {
        let root = PromptEntry(title: "根", blocks: [.init(text: "前后")])
        let parent = PromptEntry(title: "上级", blocks: [.init(source: root.id)])
        let edit = PromptLibraryEdit(entry: root, library: PromptLibrary([root, parent, asset]))
        let owner = try owner()
        defer { owner.stop() }
        let view = PromptTextView(frame: frame)
        edit.select(.init(location: 1, length: 0))
        view.configure(owner, edit: edit)
        type("@", view)
        XCTAssertEqual(view.suggestions?.rows.map(\.id), [asset.id])
        type("读者", view)
        view.chooseMention(asset.id)
        XCTAssertEqual(edit.layout.references.map(\.source), [asset.id])
        XCTAssertEqual(edit.layout.raw, "前" + asset.blocks[0].text + "后")
        edit.undo()
        XCTAssertEqual(edit.layout.raw, "前@读者后")
    }

    func testChipsKeepBodyAcrossLibraryChangesUndoAndSelection() async throws {
        let owner = try owner()
        defer { owner.stop() }
        let view = input(owner)
        type("前", view)
        type("@", view)
        view.chooseMention(asset.id)
        type("和", view)
        type("@", view)
        view.chooseMention(asset.id)
        type("后", view)
        let expected = "前" + asset.blocks[0].text + "和" + asset.blocks[0].text + "后"
        owner.document.entries = []
        XCTAssertEqual(owner.agent.instruction, expected)
        XCTAssertEqual(owner.agent.instructionInput.references.count, 2)
        XCTAssertEqual(owner.agent.instructionInput.text(in: .init(location: 1, length: 1)), asset.blocks[0].text)
        // A click on the popover's action starts a new AppKit event.
        try await waitUntil { view.undoManager?.groupingLevel == 0 }
        view.resolveReference(at: 1, expand: true)
        XCTAssertEqual(owner.agent.instructionInput.references.count, 1)
        XCTAssertEqual(owner.agent.instruction, expected)
        try await waitUntil { view.undoManager?.groupingLevel == 0 }
        view.undoManager?.undo()
        XCTAssertEqual(owner.agent.instructionInput.references.count, 2)
        try await waitUntil { view.undoManager?.groupingLevel == 0 }
        view.resolveReference(at: 3, expand: false)
        XCTAssertEqual(owner.agent.instruction, "前" + asset.blocks[0].text + "和后")
    }

    func testComposingAndCandidateKeysDoNotSubmitOrAffectLibrarySelection() throws {
        let owner = try owner()
        defer { owner.stop() }
        owner.document.entries.append(.init(title: "交流", blocks: [.init(text: "仅讨论")]))
        owner.browser.query = "无关"
        var sends = 0
        let view = PromptInputView(frame: frame)
        let agent = owner.agent
        view.configure(.init(value: Binding(get: { agent.instructionInput }, set: { agent.instructionInput = $0 }),
                             label: "输入", owner: owner, lines: 4, submit: { sends += 1 }))
        func key(_ code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil, characters: "\r",
                                         charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code))
        }
        type("说明", view)
        type("@", view)
        XCTAssertEqual(view.suggestions?.rows.count, 2)
        view.setMarkedText("du", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.mentionKey(try key(36)))
        XCTAssertEqual(agent.instruction, "说明@")
        view.insertText("读者", replacementRange: view.markedRange())
        XCTAssertEqual(view.suggestions?.rows.map(\.id), [asset.id])
        view.keyDown(with: try key(36))
        XCTAssertEqual(sends, 0)
        XCTAssertEqual(agent.instruction, "说明" + asset.blocks[0].text)
        view.keyDown(with: try key(36))
        XCTAssertEqual(sends, 1)
        type("@", view)
        XCTAssertTrue(view.mentionKey(try key(125)))
        XCTAssertEqual(view.suggestions?.position, 1)
        XCTAssertTrue(view.mentionKey(try key(126)))
        XCTAssertEqual(view.suggestions?.position, 0)
        XCTAssertTrue(view.mentionKey(try key(48)))
        XCTAssertEqual(agent.instructionInput.references.count, 2)
        type("@", view)
        type("无匹配XYZ", view)
        view.keyDown(with: try key(36))
        XCTAssertEqual(sends, 1)
        XCTAssertTrue(agent.instruction.hasSuffix("@无匹配XYZ"))
        XCTAssertEqual(owner.browser.query, "无关")
    }

    func testExplicitSnapshotsFollowCurrentRequestAndMemoryOnly() async throws {
        let provider = ScriptedProvider([
            tool("ask", #"{"question":"有补充吗？","options":[]}"#), tool("reply", #"{"text":"收到"}"#)
        ])
        let owner = try owner(provider)
        defer { owner.stop() }
        let parent = PromptEntry(title: "约定", blocks: [.init(text: "第一段"), .init(source: asset.id)])
        let hidden = PromptEntry(title: "无关条目", blocks: [.init(text: "无关的秘密")], allowsAIReference: false)
        owner.document.entries += [parent, hidden]
        let view = input(owner)
        type("@", view)
        XCTAssertEqual(view.suggestions?.rows.first(where: { $0.id == parent.id })?.manual, true)
        view.chooseMention(parent.id)
        let text = "第一段\n" + asset.blocks[0].text
        XCTAssertEqual(owner.agent.instruction, text)
        let markdown = try PromptScope(owner.document, selection: .init(), preset: .markdown, instruction: owner.agent.instruction)
        let parts = try PromptContext(markdown).input
        XCTAssertTrue(parts.catalog.isEmpty)
        XCTAssertTrue(parts.current.contains(text))
        let doc = owner.document
        let automatic = try PromptContext(PromptScope(doc, selection: .init(), preset: .custom, instruction: "普通指令"))
        XCTAssertFalse(automatic.input.catalog.contains(asset.blocks[0].text))
        XCTAssertTrue(automatic.input.catalog.contains(PromptCatalog.omission))
        let preview = try await PromptContextUsage.estimate(doc, graph: owner.library, selection: .init(),
                                                           instruction: text, turn: nil)
        let direct = try PromptContext(PromptScope(doc, selection: .init(), preset: .custom, instruction: text))
        XCTAssertEqual(preview.current, try PromptContextUsage(direct).current)
        XCTAssertEqual(direct.input.catalog, automatic.input.catalog)
        owner.agent.start(.custom, owner: owner)
        try await waitUntil { owner.agent.question != nil }
        let answer = input(owner, answering: true)
        type("@", answer)
        answer.chooseMention(asset.id)
        owner.agent.respond(owner)
        try await waitUntil { !owner.agent.active }
        let calls = await provider.requests
        XCTAssertEqual(calls.count, 2)
        for messages in calls {
            XCTAssertTrue(messages.last?.content?.contains(text) == true)
            XCTAssertFalse(messages.compactMap(\.content).joined().contains("无关的秘密"))
        }
        XCTAssertEqual(owner.document.memory.last?.instruction, text)
        XCTAssertEqual(owner.document.memory.last?.answers.last?.text, asset.blocks[0].text)
        XCTAssertTrue(owner.agent.noteInput.references.isEmpty)
        XCTAssertTrue(owner.agent.instructionInput.references.isEmpty)
    }
}
