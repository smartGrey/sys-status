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
        XCTAssertEqual(owner.draftRows.map(\.id), refs.map { .reference($0.id) })
        owner.document.draft[0].text += "增加内容"
        XCTAssertEqual(owner.composition.references.map(\.id), refs.map(\.id))
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 380, height: 210))
        owner.selection = NSRange(location: 0, length: 2)
        view.configure(owner)
        owner.locate(.reference(refs[3].id))
        XCTAssertEqual(owner.locatedTarget, .reference(refs[3].id))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 2))
        XCTAssertEqual(owner.selection, view.selectedRange())
        owner.resetDraft()
        XCTAssertNil(owner.locatedTarget)
    }

    func testPlainMatchesCannotCrossReferencesOrConsumeTheirContents() {
        let leaf = PromptEntry(title: "要点", blocks: [.init(text: "这是一条独立提示词")])
        let full = PromptEntry(title: "全部", blocks: [.init(text: String(repeating: leaf.blocks[0].text, count: 3))])
        let graph = PromptLibrary([leaf, full])
        let body = PromptComposition([.init(text: leaf.blocks[0].text), .init(source: leaf.id, inline: true),
                                      .init(text: leaf.blocks[0].text, inline: true)], library: graph)
        let index = PromptMatcher(graph)
        XCTAssertEqual(index.matches(body.raw).map(\.source), [full.id])
        let hits = index.matches(body.raw, excluding: body.links.map(\.range))
        XCTAssertEqual(hits.map(\.source), [leaf.id, leaf.id])
        XCTAssertEqual(hits.map(\.range), [body.spans[0].range, body.spans[2].range])
        XCTAssertEqual(hits.map(\.sourceIndex), [0, 0])
        XCTAssertTrue(index.matches(body.raw, excluding: [body.full]).isEmpty)
    }

    func testInterleavedMatchesAndNestedReferencesTrackEachOccurrence() throws {
        let owner = try controller()
        defer { owner.stop() }
        let exact = "请说明你的判断依据并且逐个向我提问"
        let partial = "请说明你的判断依据并且逐个向他提问"
        let ask = PromptEntry(title: "提问", blocks: [.init(text: exact)])
        let other = PromptEntry(title: "分工", blocks: [.init(text: "写明每项任务的截止日期")])
        let parent = PromptEntry(title: "计划", blocks: [.init(source: ask.id)])
        owner.document = .init(entries: [ask, other, parent], draft: [
            .init(text: "开头🌳" + exact), .init(source: parent.id, inline: true),
            .init(text: other.blocks[0].text), .init(source: parent.id),
            .init(text: "⟦图:A⟧" + partial)
        ])
        let body = owner.composition
        let refs = body.references
        let hits = PromptMatcher(owner.library).matches(body.raw, excluding: body.links.map(\.range))
        owner.matchesInDraft = hits
        XCTAssertEqual(hits.map(\.partial), [false, false, true])
        XCTAssertEqual(hits.map(\.sourceIndex), [0, 1, 0])
        XCTAssertEqual(hits.map { (body.raw as NSString).substring(with: $0.range) }, [exact, other.blocks[0].text, partial])
        guard hits.count == 3, refs.count == 4 else { return XCTFail("Unexpected occurrence count") }
        XCTAssertEqual(owner.draftRows.map(\.id), [
            .match(hits[0].id), .reference(refs[0].id), .reference(refs[1].id),
            .match(hits[1].id), .reference(refs[2].id), .reference(refs[3].id), .match(hits[2].id)
        ])
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        let original = NSRange(location: 0, length: 2)
        owner.selection = original
        view.configure(owner)
        let display = PromptDisplay(body, show: true)
        for run in display.referenceRuns {
            XCTAssertEqual(view.draftTarget(at: run.range.location), .reference(run.ref.id))
        }
        for hit in hits {
            XCTAssertEqual(view.draftTarget(at: display.displayRange(hit.range).location), .match(hit.id))
        }
        owner.locate(.match(hits[2].id))
        view.sync()
        XCTAssertEqual(owner.activeTarget, .match(hits[2].id))
        let storage = try XCTUnwrap(view.textStorage)
        func underline(_ hit: PromptMatch) -> Int? {
            storage.attribute(.underlineStyle, at: display.displayRange(hit.range).location, effectiveRange: nil) as? Int
        }
        XCTAssertEqual(underline(hits[0]), NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(underline(hits[2]), NSUnderlineStyle.thick.rawValue)
        owner.hoveredTarget = .match(hits[0].id)
        view.sync()
        XCTAssertEqual(underline(hits[0]), NSUnderlineStyle.thick.rawValue)
        XCTAssertEqual(underline(hits[2]), NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(owner.selection, original)
        XCTAssertEqual(view.selectedRange(), original)
        owner.resetDraft()
        owner.locate(.match(hits[2].id))
        XCTAssertNil(owner.activeTarget)
        XCTAssertTrue(owner.draftRows.isEmpty)
    }

    func testMatchRowsRefreshAfterTypingUndoRedoAndReset() async throws {
        let owner = try controller()
        owner.restore()
        defer { owner.stop() }
        let text = "请列出每个决定的理由"
        let item = PromptEntry(title: "理由", blocks: [.init(text: text)])
        owner.document = .init(entries: [item], draft: [.init(source: item.id)])
        let reference = try XCTUnwrap(owner.draftRows.first?.id)
        owner.type(text, range: .init(location: 0, length: 0))
        try await waitUntil { owner.draftRows.count == 2 }
        let hit = try XCTUnwrap(owner.matchesInDraft.first)
        XCTAssertEqual(owner.draftRows.map(\.id), [.match(hit.id), reference])
        owner.hoveredTarget = .match(hit.id)
        owner.undoDraft()
        XCTAssertNil(owner.activeTarget)
        XCTAssertEqual(owner.draftRows.map(\.id), [reference])
        owner.redoDraft()
        try await waitUntil { owner.matchesInDraft.first?.id == hit.id }
        XCTAssertEqual(owner.draftRows.map(\.id), [.match(hit.id), reference])
        owner.type("改", range: NSRange(location: 0, length: 1))
        owner.type(text, range: NSRange(location: 0, length: 1))
        owner.resetDraft()
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertTrue(owner.matchesInDraft.isEmpty)
        XCTAssertTrue(owner.draftRows.isEmpty)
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
        XCTAssertEqual(PromptDraftRow.ordered(refs, matches: []).map(\.id), refs.map { .reference($0.id) })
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
