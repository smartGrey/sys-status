import AppKit
import XCTest
@testable import StatusBarCore

final class PromptAssistantTests: XCTestCase {
    func testBracesRemainLiteralAcrossBlocks() {
        let blocks = [PromptBlock(text: "🔖 {{模块}} / {{模块}}"),
                      PromptBlock(text: "{{模块}} {{形式=表格|表格|图}}"),
                      PromptBlock(text: "{{跳过}}", enabled: false)]
        let layout = PromptComposition(blocks)
        XCTAssertTrue(layout.atoms.isEmpty)
        XCTAssertEqual(layout.raw, "🔖 {{模块}} / {{模块}}\n{{模块}} {{形式=表格|表格|图}}")
    }

    func testDirectAndIndirectDraftReferencesFollowSourceChanges() {
        var library = PromptDocument()
        var fragment = PromptEntry(title: "问", blocks: [.init(text: "逐个问")])
        let first = PromptEntry(title: "讨论", blocks: [.init(source: fragment.id)])
        let second = PromptEntry(title: "调研", blocks: [.init(text: "调研"), .init(source: fragment.id)])
        [fragment, first, second].forEach { library.save($0) }
        library.draft = [.init(text: "本次改过"), .init(source: second.id), .init(source: fragment.id)]
        XCTAssertEqual(library.composition.raw, "本次改过\n调研\n逐个问\n逐个问")
        fragment.blocks[0].text = "一次只问一个问题"
        let date = Date.now.addingTimeInterval(60)
        library.save(fragment, now: date)
        XCTAssertEqual(library.composition.raw, "本次改过\n调研\n一次只问一个问题\n一次只问一个问题")
        XCTAssertEqual(library.draft[0].text, "本次改过")
        XCTAssertEqual(library.effectiveUpdate(first), date)
        XCTAssertEqual(library.references(fragment.id).count, 2)
        library.remove(fragment)
        XCTAssertEqual(library.entries.count, 2)
        XCTAssertNil(library.entries[0].blocks[0].source)
        XCTAssertEqual(library.entries[0].blocks[0].text, fragment.blocks[0].text)
        XCTAssertEqual(library.draft[1].source, second.id)
        XCTAssertNil(library.draft[2].source)
        XCTAssertEqual(library.draft[2].text, fragment.blocks[0].text)
        XCTAssertNoThrow(try library.validate())
    }

    func testSavingDraftPreservesLink() {
        var doc = PromptDocument()
        let entry = PromptEntry(title: "片段", blocks: [.init(text: "{{项目}}")])
        doc.save(entry)
        doc.draft = [.init(source: entry.id)]
        let result = PromptEntry(blocks: doc.composition.extract(doc.composition.full))
        XCTAssertEqual(result.blocks.first?.source, entry.id)
        XCTAssertEqual(PromptComposition(result.blocks, library: PromptLibrary(doc.entries)).raw, "{{项目}}")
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
        doc.enabled = true
        try store.save(doc)
        XCTAssertTrue(try store.load().enabled)
        let backup = PromptStore(url: store.backup)
        XCTAssertFalse(try backup.load().enabled)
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
        owner.copy("写给{{对象}}", id: UUID(), to: board)
        XCTAssertEqual(board.string(forType: .string), "写给{{对象}}")
        XCTAssertEqual(owner.document.draft[0].text, "保留")
        owner.stop()
        let reload = PromptController(url: url)
        reload.restore()
        XCTAssertEqual(owner.document.draft, reload.document.draft)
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

    @MainActor private func titlebarClick(_ panel: StatusPanelWindow, x: CGFloat? = nil, count: Int = 2) throws {
        panel.contentView?.layoutSubtreeIfNeeded()
        let point = NSPoint(x: x ?? panel.frame.width - 120, y: panel.frame.height - 20)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1)))
        }
    }

    @MainActor func testTitlebarFillPinsPromptAndKeepsItPinnedWhenRestored() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let anchor = CGRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 26, height: 20)
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let entry = StatusEntry()
        let shell = StatusPanelShell(item: entry.item, content: owner.panelContent)
        defer { shell.stop(); owner.stop(); entry.removeForExit() }
        owner.restore()
        owner.document.enabled = true
        let item = PromptEntry(title: "保留", blocks: [.init(text: "正文")])
        owner.document.save(item)
        owner.document.draft = [.init(text: "保留这份草稿")]
        owner.browser.query = "保留"
        let savedSize = owner.document.size
        shell.start()
        shell.show(under: anchor, on: screen)
        try await waitUntil { owner.textView?.window?.isVisible == true }
        let editor = try XCTUnwrap(owner.textView)
        let panel = try XCTUnwrap(editor.window as? StatusPanelWindow)
        let chrome = try XCTUnwrap(panel.contentView as? PanelChrome)
        let original = panel.frame
        XCTAssertTrue(shell.previewing)
        owner.browser.select(item.id, owner)
        try await waitUntil { owner.browser.shown == item.id }

        try titlebarClick(panel)
        XCTAssertFalse(shell.previewing)
        XCTAssertFalse(shell.opened)
        XCTAssertTrue(shell.isPinned)
        XCTAssertEqual(chrome.pin.state, .on)
        XCTAssertEqual(panel.frame, screen.visibleFrame)
        XCTAssertEqual(panel.frameBeforeFill, original)
        XCTAssertNil(owner.browser.shown)
        XCTAssertEqual(owner.browser.active, item.id)
        XCTAssertEqual(owner.browser.query, "保留")
        shell.trackAnchor { _ in anchor.offsetBy(dx: 60, dy: 0) }
        shell.resetPosition(spaceChanged: true)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame, screen.visibleFrame)
        XCTAssertEqual(owner.document.size, savedSize)

        XCTAssertTrue(panel.makeFirstResponder(editor))
        let selection = NSRange(location: 1, length: 2)
        editor.setSelectedRange(selection)
        try titlebarClick(panel)
        XCTAssertEqual(panel.frame, original)
        XCTAssertTrue(shell.isPinned)
        XCTAssertEqual(chrome.pin.state, .on)
        XCTAssertTrue(panel.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertEqual(owner.document.composition.raw, "保留这份草稿")

        panel.togglePinned?()
        XCTAssertFalse(shell.isPinned)
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(chrome.pin.state, .off)
        shell.click(under: anchor, on: screen)
        XCTAssertTrue(shell.opened)
        XCTAssertFalse(shell.isPinned)
        try titlebarClick(panel)
        XCTAssertTrue(shell.isPinned)
        XCTAssertEqual(panel.frame, screen.visibleFrame)
        try titlebarClick(panel)
        XCTAssertTrue(shell.isPinned)
        panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 6, y: screen.visibleFrame.minY + 6))
        let pinned = panel.frame
        try titlebarClick(panel)
        XCTAssertTrue(shell.isPinned)
        shell.stop(rememberPins: true)
        shell.start()
        XCTAssertTrue(shell.isPinned)
        XCTAssertEqual(panel.frame, screen.visibleFrame)
        try titlebarClick(panel)
        XCTAssertTrue(shell.isPinned)
        XCTAssertEqual(panel.frame, pinned)
        XCTAssertEqual(try owner.store.load().size, savedSize)
    }

    @MainActor func testTitlebarHitTestingAndManualResizeAfterFill() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        owner.document.enabled = true
        defer { owner.panelContent.close(); owner.stop() }
        let screen = try XCTUnwrap(NSScreen.main)
        let area = screen.visibleFrame
        let anchor = CGRect(x: area.midX, y: area.maxY, width: 26, height: 20)
        let panel = try XCTUnwrap(owner.panelContent.show(anchor, screen, false))
        let chrome = try XCTUnwrap(panel.contentView as? PanelChrome)
        // NSWindow only dispatches mouse events while ordered on screen.
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        let original = panel.frame
        try titlebarClick(panel, count: 1)
        try titlebarClick(panel, x: 26)
        XCTAssertEqual(panel.frame, original)
        XCTAssertNil(panel.frameBeforeFill)
        for x in [175, chrome.pin.frame.midX, chrome.pin.frame.minX - 16] {
            XCTAssertFalse(chrome.hitTest(NSPoint(x: x, y: chrome.bounds.maxY - 20), primaryClick: true) is PanelDragView)
        }
        panel.protectsInteraction = { true }
        try titlebarClick(panel)
        XCTAssertEqual(panel.frame, original)
        panel.protectsInteraction = { false }
        try titlebarClick(panel)
        XCTAssertEqual(panel.frame, area)
        var pins = 0
        panel.beginPinning = { pins += 1 }
        owner.windowWillStartLiveResize(Notification(name: NSWindow.willStartLiveResizeNotification, object: panel))
        XCTAssertNil(panel.frameBeforeFill)
        XCTAssertEqual(pins, 1)
        panel.setFrame(area.insetBy(dx: 30, dy: 28), display: false)
        owner.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: panel))
        let resized = panel.frame
        XCTAssertEqual(owner.document.size, resized.size)
        try titlebarClick(panel)
        try titlebarClick(panel)
        XCTAssertEqual(panel.frame, resized)
        owner.panelContent.close()
        XCTAssertEqual(try owner.store.load().size, resized.size)
    }

    @MainActor func testFillingReusedPanelOnDifferentScreensDoesNotReuseRestoreFrame() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.document.enabled = true
        defer { owner.stop() }
        for screen in NSScreen.screens {
            let area = screen.visibleFrame
            let anchor = CGRect(x: area.maxX - 80, y: area.maxY, width: 26, height: 20)
            let panel = try XCTUnwrap(owner.panelContent.show(anchor, screen, false))
            let original = panel.frame
            XCTAssertTrue(area.contains(original))
            XCTAssertNil(panel.frameBeforeFill)
            panel.toggleFill()
            XCTAssertEqual(panel.frame, area)
            owner.panelContent.follow(anchor.offsetBy(dx: -90, dy: 0), screen)
            XCTAssertEqual(panel.frame, area)
            panel.toggleFill()
            XCTAssertEqual(panel.frame, original)
            panel.toggleFill()
            owner.panelContent.close()
            XCTAssertNil(panel.frameBeforeFill)
        }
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
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(board.string(forType: .string), "{{未填写}}")
        owner.panelContent.close()
        XCTAssertTrue(try owner.store.load().enabled)
        owner.toggle()
        XCTAssertFalse(try owner.store.load().enabled)
        XCTAssertFalse(entry.enabledModules.contains(.prompts))
        owner.stop()
    }
}
