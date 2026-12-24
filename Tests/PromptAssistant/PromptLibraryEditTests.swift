import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
final class PromptLibraryEditTests: XCTestCase {
    private let source = PromptEntry(title: "尺寸", blocks: [.init(text: "窄窗口和{{尺寸}}")])

    private func editor() -> PromptLibraryEdit {
        let entry = PromptEntry(title: "检查", blocks: [
            .init(text: "🍎检查"), .init(source: source.id, inline: true), .init(text: "。", inline: true),
            .init(text: "隐藏", enabled: false), .init(source: source.id)
        ])
        return PromptLibraryEdit(entry: entry, library: PromptLibrary([entry, source]))
    }

    func testOnlyDirectBlockCanBeEditedAndCrossBoundaryReplacementIsAtomic() throws {
        let edit = editor()
        let before = edit.layout.raw
        let link = try XCTUnwrap(edit.layout.links.first).range
        edit.select(.init(location: link.location + 2, length: 1))
        XCTAssertEqual(edit.selection, link)
        edit.replace(edit.selection, with: "更换")
        XCTAssertEqual(edit.layout.raw, (before as NSString).replacingCharacters(in: link, with: "更换"))
        XCTAssertEqual(edit.layout.links.count, 1)
        XCTAssertEqual(edit.graph.bodies[source.id], source.blocks[0].text)
        edit.undo()
        XCTAssertEqual(edit.selection, link)
        let selection = NSRange(location: 2, length: edit.layout.length - 3)
        edit.replace(selection, with: "结束")
        XCTAssertEqual(edit.layout.raw, "🍎结束")
        XCTAssertTrue(edit.layout.links.isEmpty)
        edit.undo()
        XCTAssertEqual(edit.layout.raw, before)
        XCTAssertEqual(edit.layout.references.count, 2)
        XCTAssertEqual(edit.state.blocks, edit.original.blocks)
    }

    func testNestedSaveRefreshesBothOccurrencesAndParentUndoCannotRevertChild() throws {
        let edit = editor()
        var doc = PromptDocument(entries: [source, edit.original], draft: [.init(source: edit.id)])
        edit.select(.init(location: edit.layout.length, length: 0))
        edit.title = "未保存标题"
        edit.replace(edit.selection, with: "尾")
        let child = PromptLibraryEdit(entry: source, library: edit.graph, ancestors: [edit.id])
        child.replace(child.layout.full, with: "宽")
        doc = try child.merging(into: doc)
        edit.refresh(PromptLibrary(doc.entries))
        XCTAssertEqual(edit.layout.raw, "🍎检查宽。\n宽尾")
        XCTAssertEqual(edit.selection.location, edit.layout.length)
        XCTAssertEqual(edit.title, "未保存标题")
        XCTAssertEqual(doc.composition.raw, "🍎检查宽。\n宽")
        edit.undo()
        XCTAssertEqual(edit.selection.location, edit.layout.length)
        XCTAssertEqual(edit.layout.raw, doc.composition.raw)
        XCTAssertEqual(doc.entries[0].blocks[0].text, "宽")
        XCTAssertEqual(doc.entries[1].title, "检查")
        edit.undo(redo: true)
        doc = try edit.merging(into: doc)
        XCTAssertEqual(doc.composition.raw, "🍎检查宽。\n宽尾")
        XCTAssertThrowsError(try child.merging(into: doc))
    }

    func testEqualRangeEightLevelsKeepLabelsAndBlockDirtyAncestorCycles() throws {
        var entries = [source]
        for i in 2...8 {
            entries.append(PromptEntry(title: "层\(i)", blocks: [.init(source: entries.last!.id)]))
        }
        let graph = PromptLibrary(entries)
        let root = PromptEntry(title: "未保存", blocks: [.init(source: entries.last!.id)])
        let layout = PromptComposition(root.blocks, library: graph)
        XCTAssertEqual(layout.references.map(\.depth), Array(0..<8))
        XCTAssertTrue(layout.references.allSatisfy { $0.range == layout.full })
        XCTAssertEqual(layout.atoms.map(\.display), Array(0..<8))
        XCTAssertEqual(layout.rawRange(layout.displayRange(layout.full)), layout.full)
        let edit = PromptLibraryEdit(entry: source, library: graph, ancestors: [root.id])
        XCTAssertTrue(edit.excluded.contains(root.id))
        XCTAssertTrue(entries.allSatisfy { edit.excluded.contains($0.id) })
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.document.entries = entries
        owner.document.draft = root.blocks
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 410, height: 340))
        view.configure(owner)
        XCTAssertEqual(view.string, String(repeating: "\u{fffc}", count: 8) + layout.raw)
        view.setSelectedRange(.init(location: 3, length: 1))
        XCTAssertEqual(owner.selection, layout.full)
        XCTAssertEqual(view.selectedRange(), layout.displayRange(layout.full))
        owner.stop()
    }

    func testReferenceCycleAndColorPersistence() throws {
        let root = PromptEntry(title: "测试", blocks: [.init(text: "甲乙丙")])
        let parent = PromptEntry(title: "上级", blocks: [.init(source: root.id)])
        let edit = PromptLibraryEdit(entry: root, library: PromptLibrary([root, parent]))
        edit.insert(parent.id)
        XCTAssertFalse(edit.dirty)
        let group = PromptGroup(name: "测试")
        let tag = PromptTag(group: group.id, name: "青", color: .teal)
        edit.tags = [tag.id]
        edit.newTags = [tag]
        edit.groups = [group]
        let saved = try edit.merging(into: .init(entries: [root,parent]))
        XCTAssertEqual(saved.entries.count, 2)
        XCTAssertEqual(PromptLibrary(saved.entries).bodies[root.id], "甲乙丙")
        let copy = try JSONDecoder().decode(PromptDocument.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(copy.tags.first?.color, .teal)
        XCTAssertEqual(copy.entries.first?.tags, [tag.id])
    }

    func testReferencePickerUsesLibrarySearchAndProtectsSelection() throws {
        let group = PromptGroup(name: "设计规范")
        let label = PromptTag(group: group.id, name: "排版")
        let entry = PromptEntry(title: "A", blocks: [.init(text: "甲乙")])
        let parent = PromptEntry(title: "父级", blocks: [.init(source: entry.id)])
        let grandparent = PromptEntry(title: "祖先", blocks: [.init(source: parent.id)])
        let empty = PromptEntry(title: "空白", blocks: [.init(text: "  \n")])
        let child = PromptEntry(title: "B", blocks: [.init(text: "换行\n对齐")], tags: [label.id])
        let doc = PromptDocument(sort: .title, entries: [entry, source, parent, grandparent, empty, child],
                                 groups: [group], tags: [label])
        let edit = PromptLibraryEdit(entry: entry, library: PromptLibrary(doc.entries))
        let picker = PromptReferenceSearch(edit: edit, document: doc)
        let ids = doc.matches(search: "", filter: []).filter { $0.id == source.id || $0.id == child.id }.map(\.id)
        XCTAssertEqual(picker.rows.map(\.id), ids)
        XCTAssertEqual(picker.current, ids.first)
        picker.move(1)
        XCTAssertEqual(picker.current, ids.last)
        picker.move(1)
        XCTAssertEqual(picker.current, ids.last)
        picker.move(-1)
        XCTAssertEqual(picker.current, ids.first)
        for query in ["b", "换行", "排版", "设计规范 对齐"] {
            picker.search(query)
            XCTAssertEqual(picker.rows.map(\.id), [child.id])
            XCTAssertEqual(picker.current, child.id)
            XCTAssertEqual(picker.rows.first?.summary, "换行 对齐")
        }
        picker.search("无匹配xyz")
        XCTAssertNil(picker.current)
        picker.search("")
        XCTAssertEqual(picker.rows.map(\.id), ids)
        edit.select(.init(location: 0, length: 1))
        edit.insert(child.id)
        XCTAssertEqual(edit.layout.raw, "换行\n对齐乙")
        edit.undo()
        edit.select(.init(location: 1, length: 0))
        edit.insert(child.id)
        XCTAssertEqual(edit.layout.raw, "甲换行\n对齐乙")
        XCTAssertEqual(edit.selection.location, 6)
        edit.undo()
        XCTAssertEqual(edit.selection.location, 1)
        XCTAssertEqual(edit.layout.raw, "甲乙")
    }

    func testReferencePermissionIsTransactionalAndDefaultsOnForLegacyEntries() throws {
        let encoded = try JSONEncoder().encode(source)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        old.removeValue(forKey: "allowsAIReference")
        let legacy = try JSONDecoder().decode(PromptEntry.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertTrue(legacy.allowsAIReference)
        XCTAssertTrue(PromptEntry().allowsAIReference)
        let doc = PromptDocument(entries: [legacy])
        let edit = PromptLibraryEdit(entry: legacy, library: PromptLibrary(doc.entries))
        edit.allowsAIReference = false
        XCTAssertTrue(doc.entries[0].allowsAIReference)
        XCTAssertTrue(edit.original.allowsAIReference)
        var saved = try edit.merging(into: doc)
        var copy = saved.entries[0]
        copy.id = UUID()
        saved.save(copy)
        let store = PromptStore(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        try store.save(saved)
        let restored = try store.load()
        XCTAssertEqual(restored.entries.map(\.allowsAIReference), [false, false])
        let reopened = PromptLibraryEdit(entry: restored.entries[0], library: PromptLibrary(restored.entries))
        XCTAssertFalse(reopened.allowsAIReference)
    }

    func testLocalSearchCopyInsertionAndMatchingKeepManualEntries() throws {
        let item = PromptEntry(title: "项目背景", blocks: [.init(text: "保留所有原始截图{{平台=macOS}}")],
                               allowsAIReference: false)
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let board = NSPasteboard.withUniqueName()
        defer { owner.stop(); board.releaseGlobally() }
        owner.document = PromptDocument(entries: [item])
        XCTAssertEqual(owner.matches("原始截图", filter: []).first?.id, item.id)
        let edit = PromptLibraryEdit(entry: .init(), library: owner.library)
        let picker = PromptReferenceSearch(edit: edit, document: owner.document)
        XCTAssertEqual(picker.rows.first?.allowsAIReference, false)
        edit.insert(item.id)
        XCTAssertEqual(edit.layout.raw, item.blocks[0].text)
        owner.copy(owner.text(of: item), id: item.id, to: board)
        XCTAssertEqual(board.string(forType: .string), item.blocks[0].text)
        XCTAssertTrue(owner.document.draft.isEmpty)
        owner.insert(item)
        let raw = owner.document.composition.raw
        XCTAssertEqual(raw, item.blocks[0].text)
        XCTAssertEqual(PromptMatcher(owner.library).matches(raw).first?.source, item.id)
        let scope = try PromptScope(owner.document, selection: .init(), preset: .optimize, instruction: "")
        let input = try PromptSession(scope).context.input
        XCTAssertTrue(input.catalog.isEmpty)
        XCTAssertTrue(input.draft.contains(raw))
        XCTAssertFalse(input.draft.contains(item.title))
    }

    func testDeletingSourceMaterializesHistoryAndKeepsIndirectLinks() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        var manual = source
        manual.allowsAIReference = false
        let middle = PromptEntry(title: "中层", blocks: [.init(source: manual.id)])
        let outer = PromptEntry(title: "外层", blocks: [.init(source: middle.id)])
        owner.document.entries = [manual, middle, outer]
        owner.insert(manual)
        owner.insert(outer)
        let before = owner.document.composition.raw
        XCTAssertTrue(owner.library.exposesTextOnRemoval(of: manual.id, in: middle))
        let impact = owner.document.impact(of: manual.id, in: owner.library)
        for word in ["中层", "外层", "当前草稿"] { XCTAssertTrue(impact.contains(word)) }
        try owner.delete(manual)
        XCTAssertEqual(owner.document.composition.raw, before)
        XCTAssertNil(owner.document.draft.first?.source)
        XCTAssertTrue(owner.library.entries[middle.id]!.sources.isEmpty)
        XCTAssertEqual(owner.library.entries[outer.id]?.sources, [middle.id])
        XCTAssertEqual(try owner.store.load().composition.raw, before)
        owner.undoDraft()
        XCTAssertEqual(owner.document.composition.raw, manual.blocks[0].text)
        XCTAssertNoThrow(try owner.document.validate())
        owner.redoDraft()
        XCTAssertEqual(owner.document.composition.raw, before)
        XCTAssertNoThrow(try owner.document.validate())
    }

    func testFailedDeletionLeavesLiveReferencesAndUndoUntouched() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        owner.document.entries = [source]
        owner.insert(source)
        XCTAssertTrue(owner.flush())
        let steps = owner.history.back.count
        try Data("corrupt".utf8).write(to: owner.store.url)
        XCTAssertThrowsError(try owner.delete(source))
        XCTAssertEqual(owner.document.entries, [source])
        XCTAssertEqual(owner.document.draft.first?.source, source.id)
        XCTAssertEqual(owner.history.back.count, steps)
    }

    func testDraftRemapsSelectionHistoryAndClipboardAfterRepeatedSourceChanges() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        var item = source
        owner.document.entries = [item]
        owner.insert(item)
        owner.insert(item)
        owner.type("尾", range: owner.selection)
        let count = owner.history.back.count
        item.blocks[0].text = "新内容"
        owner.document.save(item)
        XCTAssertEqual(owner.composition.raw, "新内容\n新内容尾")
        XCTAssertEqual(owner.selection.location, owner.composition.length)
        XCTAssertEqual(owner.history.back.count, count)
        owner.undoDraft()
        XCTAssertEqual(owner.composition.raw, "新内容\n新内容")
        XCTAssertEqual(owner.selection.location, owner.composition.length)
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 410, height: 200))
        view.configure(owner)
        view.deleteBackward(nil)
        XCTAssertEqual(owner.composition.raw, "新内容\n")
        view.travel(redo: false)
        view.setSelectedRange(.init())
        view.deleteForward(nil)
        XCTAssertEqual(owner.composition.raw, "\n新内容")
        view.travel(redo: false)
        view.setSelectedRange(.init(location: 2, length: 5))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(board.string(forType: .string), "新内容\n新内容")
        XCTAssertTrue(view.receive(board, at: nil))
        XCTAssertEqual(owner.composition.raw, "新内容\n新内容")
        XCTAssertTrue(owner.composition.links.isEmpty)
        owner.undoDraft()
        XCTAssertEqual(owner.composition.links.count, 2)
        XCTAssertTrue(owner.flush())
        XCTAssertEqual(try owner.store.load().draft, owner.document.draft)
    }

    func testNativeCaretAndIMECommitOnce() throws {
        let edit = editor()
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        view.configure(owner, edit: edit)
        let link = try XCTUnwrap(edit.layout.references.first)
        let start = link.range.location
        let before = edit.layout.raw
        view.setSelectedRange(.init(location: start - 1, length: 0))
        view.moveRight(nil)
        view.moveRight(nil)
        XCTAssertEqual(edit.selection.location, NSMaxRange(link.range))
        view.setMarkedText("x", selectedRange: .init(location: 1, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
        view.setMarkedText("xiao", selectedRange: .init(location: 4, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
        XCTAssertEqual(edit.layout.raw, before)
        view.insertText("小", replacementRange: .init(location: NSNotFound, length: 0))
        XCTAssertEqual(edit.layout.raw, (before as NSString).replacingCharacters(in: NSRange(location: NSMaxRange(link.range), length: 0), with: "小"))
        edit.undo()
        XCTAssertEqual(edit.layout.raw, before)
        view.moveLeftAndModifySelection(nil)
        XCTAssertEqual(edit.selection, link.range)
        view.deleteBackward(nil)
        XCTAssertEqual(edit.layout.references.count, 1)
        edit.undo()
        XCTAssertEqual(edit.layout.references.count, 2)
        view.setSelectedRange(.init(location: start-1, length: 4))
        view.insertText("查改", replacementRange: .init(location: NSNotFound, length: 0))
        XCTAssertEqual(edit.layout.raw, "🍎检查改。\n" + source.blocks[0].text)
        XCTAssertEqual(edit.layout.references.count, 1)
    }
}
