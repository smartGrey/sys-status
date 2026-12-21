import AppKit
import XCTest
@testable import StatusBarCore

final class PromptAssistantTests: XCTestCase {
    func testRepeatedFieldsAcrossBlocksAndLiteralValue() {
        let blocks = [PromptBlock(text: "🔖 {{模块}} / {{模块}}"),
                      PromptBlock(text: "{{模块}} {{形式=表格|表格|图}}"),
                      PromptBlock(text: "{{跳过}}", enabled: false)]
        let fields = PromptField.unique(in: blocks)
        XCTAssertEqual(fields.map(\.name), ["模块", "形式"])
        XCTAssertEqual(fields.last?.options, ["表格", "图"])
        XCTAssertEqual(PromptField.render(blocks, values: ["模块": "{{形式}}"]), "🔖 {{形式}} / {{形式}}\n{{形式}} 表格")
        XCTAssertEqual(PromptField.render(blocks, values: ["模块": "预览", "形式": "图"]), "🔖 预览 / 预览\n预览 图")
        XCTAssertTrue(blocks[0].text.contains("{{模块}}"))
    }

    func testLiveReferencesVersusDraftSnapshots() {
        var library = PromptDocument()
        var fragment = PromptEntry(title: "问", blocks: [.init(text: "逐个问")])
        let first = PromptEntry(title: "讨论", blocks: [.init(source: fragment.id)])
        let second = PromptEntry(title: "调研", blocks: [.init(text: "调研"), .init(source: fragment.id)])
        [fragment, first, second].forEach { library.save($0) }
        library.draft = library.resolved(first)
        library.draft[0].text = "本次改过"
        library.draft += library.resolved(second)
        XCTAssertEqual(library.composition.raw, "本次改过\n调研\n逐个问")
        XCTAssertTrue(library.draft.allSatisfy { $0.source == nil })
        fragment.blocks[0].text = "一次只问一个问题"
        let date = Date.now.addingTimeInterval(60)
        library.save(fragment, now: date)
        XCTAssertEqual(library.resolved(first).first?.text, fragment.blocks[0].text)
        XCTAssertEqual(library.resolved(second).last?.text, fragment.blocks[0].text)
        XCTAssertEqual(library.draft[0].text, "本次改过")
        XCTAssertEqual(library.effectiveUpdate(first), date)
        XCTAssertEqual(library.references(fragment.id).count, 2)
        library.remove(fragment)
        XCTAssertEqual(library.entries.count, 2)
        XCTAssertNil(library.entries[0].blocks[0].source)
        XCTAssertEqual(library.entries[0].blocks[0].text, fragment.blocks[0].text)
        XCTAssertNil(library.draft[0].source)
        XCTAssertNoThrow(try library.validate())
    }

    func testSavingDraftDoesNotSaveFieldValues() {
        var doc = PromptDocument()
        let entry = PromptEntry(title: "片段", blocks: [.init(text: "{{项目}}")])
        doc.save(entry)
        doc.draft = doc.resolved(entry)
        doc.values["项目"] = "本次值"
        let result = PromptEntry(blocks: [.init(text: doc.composition.raw)])
        XCTAssertNil(result.blocks.first?.source)
        XCTAssertEqual(doc.resolved(result).first?.text, "{{项目}}")
        XCTAssertEqual(doc.matches(search: "项目", filter: []).count, 1)
    }

    func testTagFacetsAllModeMovesAndRemoval() {
        let tool = PromptGroup(name: "工具"), task = PromptGroup(name: "任务")
        let a = PromptTag(group: tool.id, name: "Codex")
        let b = PromptTag(group: tool.id, name: "Claude")
        let c = PromptTag(group: task.id, name: "研究")
        var doc = PromptDocument()
        doc.groups = [tool,task]
        doc.tags = [a,b,c]
        let ids = Set(doc.tags.map(\.id))
        doc.save(PromptEntry(title: "甲", tags: [a.id,c.id]))
        doc.save(PromptEntry(title: "乙", tags: [b.id,c.id]))
        doc.save(PromptEntry(title: "丙", tags: [b.id]))
        XCTAssertEqual(doc.matches(search: "", filter: ids).count, 2)
        XCTAssertEqual(doc.matches(search: "研究 Codex", filter: ids).map(\.title), ["甲"])
        XCTAssertTrue(doc.matches(search: "", filter: ids, requiringAll: [tool.id]).isEmpty)
        XCTAssertEqual(doc.orderedTags(tool.id).first?.id, b.id)
        doc.moveTag(a, by: -1)
        XCTAssertEqual(doc.orderedTags(tool.id).first?.id, a.id)
        doc.tags[1].group = task.id
        XCTAssertEqual(doc.matches(search: "工具", filter: ids).map(\.title), ["甲"])
        doc.removeTag(a.id)
        XCTAssertEqual(doc.entries.count, 3)
        XCTAssertFalse(doc.entries[0].tags.contains(a.id))
    }

    func testDatesAndSortOrder() {
        var doc = PromptDocument()
        let a = PromptEntry(title: "a")
        let b = PromptEntry(title: "b")
        let start = Date(timeIntervalSince1970: 999)
        doc.save(a, now: start)
        doc.save(b, now: start.addingTimeInterval(1))
        doc.save(a, now: start.addingTimeInterval(1))
        XCTAssertEqual(doc.entries[0].updated, start)
        var revised = a
        revised.blocks[0].text = "调整正文"
        doc.save(revised, now: start.addingTimeInterval(2))
        XCTAssertEqual(doc.entries[0].created, start)
        XCTAssertEqual(doc.entries[1].updated, start.addingTimeInterval(1))
        for (sort, id) in [(PromptSort.updated, a.id), (.created,b.id), (.title,a.id)] {
            doc.sort = sort
            XCTAssertEqual(doc.matches(search: "", filter: []).first?.id, id)
        }
    }

    func testBackupsAndReadFailureProtection() throws {
        let store = PromptStore(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        var doc = PromptDocument()
        doc.draft = [PromptBlock(text: "😀\n测试")]
        try store.save(doc)
        doc.values = ["模块": "测试"]
        try store.save(doc)
        XCTAssertEqual(try store.load().values, doc.values)
        let backup = PromptStore(url: store.backup)
        XCTAssertTrue(try backup.load().values.isEmpty)
        try Data("invalid".utf8).write(to: store.url)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(doc))
        XCTAssertEqual(try backup.load().draft, doc.draft)
        doc.version = 99
        XCTAssertThrowsError(try doc.validate())
    }

    @MainActor func testCopyIsPlainAndKeepsDraft() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = AppDataFile.prompts.url(in: try temporaryDirectory())
        let owner = PromptController(url: url)
        owner.restore()
        owner.document.draft = [.init(text: "保留")]
        owner.copy([.init(text: "写给{{对象}}")], values: ["对象":"助手"], id: UUID(), to: board)
        XCTAssertEqual(board.string(forType: .string), "写给助手")
        XCTAssertEqual(owner.document.draft[0].text, "保留")
        owner.document.values["对象"] = "项目"
        owner.stop()
        let reload = PromptController(url: url)
        reload.restore()
        XCTAssertEqual(owner.document.draft, reload.document.draft)
        XCTAssertEqual(reload.document.values["对象"], "项目")
        reload.stop()
    }

    @MainActor func testHoverDismissesAfterReusingPanelWithSearchFocus() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let anchor = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 30, height: 20)
        let move = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        let entry = StatusEntry()
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        owner.document.enabled = true
        let shell = StatusPanelShell(item: entry.item, content: owner.panelContent)
        defer { shell.stop(); owner.stop(); entry.removeForExit() }

        shell.click(under: anchor, on: screen)
        try await waitUntil { owner.textView?.window?.isKeyWindow == true }
        let window = try XCTUnwrap(owner.textView?.window)
        XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(owner.textView)))
        XCTAssertTrue(shell.editing)
        owner.focusSearch += 1
        try await waitUntil { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
        XCTAssertTrue(shell.editing)
        shell.hide()

        shell.presentPreview(.init(module: .prompts, anchor: anchor, screen: screen))
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(shell.previewing)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertFalse(shell.editing, "The previous search must not block other modules' previews")
        shell.handle(move, at: NSPoint(x: window.frame.minX - 20, y: window.frame.midY))
        try await waitUntil { !window.isVisible }
        XCTAssertFalse(shell.previewing)
    }

    @MainActor func testModuleTogglePanelAndRestore() throws {
        let url = AppDataFile.prompts.url(in: try temporaryDirectory())
        let owner = PromptController(url: url)
        let screen = try XCTUnwrap(NSScreen.main)
        let anchor = CGRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 30, height: 20)
        let entry = StatusEntry()
        defer { entry.removeForExit() }
        owner.enabledChanged = { entry.updatePrompts($0) }
        owner.restore()
        XCTAssertNil(owner.panelContent.show(anchor, screen, false))
        owner.toggle()
        XCTAssertTrue(entry.enabledModules.contains(.prompts))
        let window = try XCTUnwrap(owner.panelContent.show(anchor, screen, false))
        XCTAssertEqual(window.title, "提示词助手")
        XCTAssertTrue(screen.visibleFrame.contains(window.frame))
        owner.document.draft = [.init(text: "{{未填写}}")]
        owner.copyDraft()
        XCTAssertEqual(owner.missing, "未填写")
        owner.panelContent.close()
        XCTAssertTrue(try owner.store.load().enabled)
        owner.toggle()
        XCTAssertFalse(try owner.store.load().enabled)
        XCTAssertFalse(entry.enabledModules.contains(.prompts))
        owner.stop()
    }
}
