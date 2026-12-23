import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
final class PromptOrganizationTests: XCTestCase {
    private func controller() throws -> PromptController {
        _ = NSApplication.shared
        return PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
    }

    func testBranchesUseStableBlockPathsAndLocateWithoutSelecting() throws {
        let leaf = PromptEntry(title: "场景", blocks: [.init(text: "周报")])
        let parent = PromptEntry(title: "写法", blocks: [.init(source: leaf.id)])
        let owner = try controller()
        defer { owner.stop() }
        owner.document = .init(entries: [parent, leaf], draft: [
            .init(text: "前文"), .init(source: parent.id), .init(source: parent.id, inline: true)
        ])
        let refs = owner.composition.references
        XCTAssertEqual(refs.map(\.depth), [0, 1, 0, 1])
        XCTAssertEqual(Set(refs.map(\.id)).count, 4)
        XCTAssertEqual(refs[0].range, refs[1].range)
        XCTAssertEqual(PromptBranch.visible(refs, folded: [refs[0].id]).map(\.ref), [refs[0],refs[2],refs[3]])
        owner.document.draft[0].text += "增加内容"
        XCTAssertEqual(owner.composition.references.map(\.id), refs.map(\.id))
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 210))
        owner.selection = NSRange(location: 0, length: 2)
        view.configure(owner)
        owner.locate(refs[3])
        XCTAssertEqual(owner.locatedReference, refs[3].id)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 2))
        XCTAssertEqual(owner.selection, view.selectedRange())
        owner.resetDraft()
        XCTAssertNil(owner.locatedReference)
    }

    func testPlainMatchesCannotCrossReferencesOrConsumeTheirContents() {
        let leaf = PromptEntry(title: "要点", blocks: [.init(text: "这是一条独立提示词")])
        let full = PromptEntry(title: "全部", blocks: [.init(text: String(repeating: leaf.blocks[0].text, count: 3))])
        let graph = PromptLibrary([leaf, full])
        let body = PromptComposition([.init(text: leaf.blocks[0].text), .init(source: leaf.id, inline: true),
                                      .init(text: leaf.blocks[0].text, inline: true)], library: graph)
        let index = PromptMatcher(graph)
        XCTAssertEqual(index.matches(body.raw).map(\.id), [full.id])
        let hits = index.matches(body.raw, excluding: body.links.map(\.range))
        XCTAssertEqual(hits.map(\.id), [leaf.id])
        XCTAssertEqual(hits.first?.ranges, [body.spans[0].range, body.spans[2].range])
        XCTAssertTrue(index.matches(body.raw, excluding: [body.full]).isEmpty)
    }

    func testRepeatedNestedReferencesSurviveFolderChangesAndReload() throws {
        let owner = try controller()
        defer { owner.stop() }
        let folder = PromptFolder(name: "常用")
        let leaf = PromptEntry(title: "场景", blocks: [.init(text: "周报")], folderID: folder.id)
        let sample = PromptEntry(title: "举例", blocks: [.init(source: leaf.id)])
        let style = PromptEntry(title: "写法", blocks: [.init(source: sample.id)])
        let report = PromptEntry(title: "周报写作", blocks: [.init(source: style.id)])
        var doc = PromptDocument(entries: [report, style, sample, leaf], folders: [folder],
                                 draft: [.init(source: style.id), .init(source: report.id)])
        let refs = doc.composition.references
        XCTAssertEqual(refs.map(\.depth), [0, 1, 2, 0, 1, 2, 3])
        XCTAssertEqual(Set(refs.map(\.id)).count, refs.count)
        let collapsed = PromptBranch.visible(refs, folded: [refs[1].id, refs[4].id])
        XCTAssertEqual(collapsed.map(\.ref), [refs[0], refs[1], refs[3], refs[4]])
        XCTAssertTrue(collapsed.last?.hasChildren == true)
        doc.removeFolder(folder.id)
        try owner.store.save(doc)
        let loaded = try owner.store.load()
        XCTAssertNil(loaded.entries.last?.folderID)
        XCTAssertEqual(loaded.composition.references, refs)
        XCTAssertEqual(loaded.composition.raw, doc.composition.raw)
    }

    func testFolderOperationsPreserveLibraryAndSurviveReload() throws {
        let store = try controller().store
        let one = PromptFolder(name: "写作"), two = PromptFolder(name: "开发")
        let a = PromptEntry(title: "甲", blocks: [.init(text: "原始素材")])
        let b = PromptEntry(title: "乙", blocks: [.init(source: a.id)])
        let c = PromptEntry(title: "丙")
        var doc = PromptDocument(sort: .manual, entries: [a,b,c], draft: [.init(source: b.id)])
        try store.save(doc)
        doc = try store.load()
        XCTAssertNil(doc.folders)
        XCTAssertNil(doc.entries.first?.folderID)
        XCTAssertTrue(doc.saveFolder(one))
        XCTAssertTrue(doc.saveFolder(two))
        XCTAssertFalse(doc.saveFolder(.init(name: " 写作  ")))
        XCTAssertFalse(doc.saveFolder(.init(name: "未分组")))
        XCTAssertFalse(doc.saveFolder(.init(name: "\n")))
        doc.moveFolder(two.id, to: one.id, after: false)
        doc.moveEntry(a.id, to: one)
        doc.moveEntry(b.id, to: one, beside: a.id, after: false)
        doc.moveEntry(c.id, to: two)
        doc.setFolded(true, one.id)
        try store.save(doc)
        doc = try store.load()
        XCTAssertEqual(doc.folders, [two, one])
        XCTAssertEqual(doc.foldedFolders, [one.id])
        XCTAssertEqual(doc.matches(search: "", filter: []).map(\.id), [b.id, a.id, c.id])
        XCTAssertEqual(doc.entries.map(\.updated), [a.updated, b.updated, c.updated])
        doc.removeFolder(one.id)
        XCTAssertEqual(doc.composition.raw, a.blocks[0].text)
        XCTAssertEqual(doc.entries.filter { $0.folderID == nil }, [a,b])
        XCTAssertEqual(doc.entries[2].folderID, two.id)
        try doc.validate()
    }

    func testNestedEditorFolderChangeDoesNotBumpModifiedTime() throws {
        let entry = PromptEntry(title: "甲", blocks: [.init(text: "内容")])
        let folder = PromptFolder(name: "素材")
        let doc = PromptDocument(entries: [entry], folders: [folder])
        let edit = PromptLibraryEdit(entry: entry, library: PromptLibrary(doc.entries))
        edit.folderID = folder.id
        XCTAssertTrue(edit.dirty)
        XCTAssertFalse(edit.contentChanged)
        let saved = try edit.merging(into: doc)
        XCTAssertEqual(saved.entries[0].updated, entry.updated)
        XCTAssertEqual(saved.entries[0].folderID, folder.id)
        var orphan = saved
        orphan.folders = nil
        XCTAssertThrowsError(try orphan.validate())
    }

    func testCollapseSearchAndGraphRevealShareVisibleOrder() throws {
        let owner = try controller()
        defer { owner.stop() }
        let folder = PromptFolder(name: "文档整理")
        let a = PromptEntry(title: "第一种", blocks: [.init(text: "具体内容")], folderID: folder.id)
        let b = PromptEntry(title: "另一种", blocks: [.init(text: "其他内容")])
        owner.document = .init(entries: [b,a], folders: [folder])
        let browser = owner.browser
        XCTAssertEqual(browser.rows(owner), [a,b])
        owner.document.setFolded(true, folder.id)
        XCTAssertEqual(browser.rows(owner), [b])
        browser.move(1, owner)
        XCTAssertEqual(browser.active, b.id)
        browser.query = folder.name
        XCTAssertEqual(browser.rows(owner), [a])
        browser.query = ""
        XCTAssertEqual(browser.rows(owner), [b])
        browser.toggleRelations(owner)
        browser.select(a.id, owner, from: .graph)
        XCTAssertEqual(browser.rows(owner), [a,b])
        let search = PromptReferenceSearch(owner: owner)
        search.search(folder.name)
        XCTAssertEqual(search.rows.map(\.id), [a.id])
        XCTAssertTrue(PromptIndex(document: owner.document, entries: [a,b], includeFolders: false).rank(folder.name).isEmpty)
        XCTAssertTrue(owner.document.saveFolder(.init(id: folder.id, name: "新分类")))
        XCTAssertEqual(owner.matches("新分类", filter: []).map(\.id), [a.id])
    }

    func testFrequencyExpiresAndOnlyBreaksSearchTies() throws {
        let owner = try controller()
        defer { owner.stop() }
        let today = Date()
        let a = PromptEntry(title: "周报", blocks: [.init(text: "文案")])
        let b = PromptEntry(title: "代码评审", blocks: [.init(text: "周报")])
        let c = PromptEntry(title: "旧条目", blocks: [.init(text: "其他")])
        owner.document = .init(sort: .manual, entries: [a,b,c])
        let history = owner.frequency
        history.record(c.id, now: Calendar.current.date(byAdding: .day, value: -30, to: today)!)
        history.record(b.id, now: Calendar.current.date(byAdding: .day, value: -7, to: today)!)
        history.record(b.id, now: today)
        XCTAssertEqual(history.scores()[b.id], 1.5)
        XCTAssertNil(history.scores()[c.id])
        let picker = PromptReferenceSearch(owner: owner)
        XCTAssertEqual(picker.current, b.id)
        picker.search("周报")
        XCTAssertEqual(picker.current, a.id)
        XCTAssertEqual(owner.browser.rows(owner).first?.id, a.id)
        XCTAssertEqual(PromptController(url: owner.store.url).frequency.scores(), history.scores())
    }

    func testFrequencyOnlyChangesAfterExplicitUseAndNeverChangesEditingRank() throws {
        let owner = try controller()
        defer { owner.stop() }
        let one = PromptEntry(title: "报告", blocks: [.init(text: "相同的内容")])
        let two = PromptEntry(title: "报告", blocks: [.init(text: "相同的内容")])
        owner.document = .init(sort: .manual, entries: [one, two])
        let search = PromptReferenceSearch(owner: owner)
        search.move(1)
        search.search("报告")
        XCTAssertTrue(owner.frequency.scores().isEmpty)
        owner.insertReference(two.id, range: NSRange())
        let next = PromptReferenceSearch(owner: owner)
        next.search("报告")
        XCTAssertEqual(next.current, two.id)
        XCTAssertEqual(owner.frequency.scores(), [two.id: 1])
        XCTAssertEqual(owner.matches("报告", filter: []), [one, two])
        let editor = PromptLibraryEdit(entry: two, library: owner.library)
        let editing = PromptReferenceSearch(edit: editor, document: owner.document, frequency: owner.frequency.scores())
        XCTAssertEqual(editing.rows.map(\.id), [one.id])
    }

    func testGroupFilteringAndMoveWithImplicitOrder() throws {
        let owner = try controller()
        defer { owner.stop() }
        let group = PromptGroup(name: "主题")
        let tag = PromptTag(group: group.id, name: "讨论")
        let folder = PromptFolder(name: "日常")
        let a = PromptEntry(title: "A", tags: [tag.id], folderID: folder.id)
        let b = PromptEntry(title: "B", folderID: folder.id)
        owner.document = .init(sort: .title, entries: [a,b], folders: [folder], groups: [group], tags: [tag])
        owner.browser.filters = [tag.id]
        XCTAssertEqual(owner.browser.projection(owner).count, 2)
        owner.document.moveEntry(a.id, to: .unfiled, beside: b.id)
        XCTAssertEqual(owner.document.entries, [a,b])
        owner.document.moveEntry(a.id, to: .unfiled)
        XCTAssertNil(owner.browser.rows(owner).first?.folderID)
        XCTAssertEqual(owner.browser.rows(owner).first?.tags, [tag.id])
        owner.document.remove(a)
        XCTAssertFalse(owner.document.manualOrder?.contains(a.id) == true)
        try owner.document.validate()
    }
}
