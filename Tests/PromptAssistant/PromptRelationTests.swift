import SwiftUI
import XCTest
@testable import StatusBarCore

final class PromptRelationTests: XCTestCase {
    private func index(_ items: [PromptEntry]) -> PromptRelations {
        PromptRelations(PromptLibrary(items), order: items.map(\.id))
    }

    func testEmptyAndIndependentStatistics() {
        let empty = index([])
        XCTAssertTrue(empty.groups.isEmpty)
        XCTAssertTrue(empty.independent.isEmpty)
        let manual = PromptEntry(title: "格式", blocks: [.init(text: "{{格式=列表}}")], tags: [UUID()], allowsAIReference: false)
        let ignored = PromptEntry(title: "停用", blocks: [.init(source: manual.id, enabled: false)])
        let plain = PromptEntry(title: "独立", blocks: [.init(text: "普通文字")])
        let separate = index([plain, ignored, manual])
        XCTAssertTrue(separate.groups.isEmpty)
        XCTAssertEqual(separate.independent, [plain.id, ignored.id, manual.id])
        let parent = PromptEntry(title: "协作", blocks: [.init(source: manual.id), .init(source: manual.id)])
        let root = PromptEntry(title: "分析", blocks: [.init(source: parent.id)])
        let graph = index([manual, parent, root, ignored, plain])
        XCTAssertEqual(graph.members[.manual], [manual.id])
        XCTAssertEqual(graph.members[.automatic], [parent.id, root.id, ignored.id, plain.id])
        XCTAssertEqual(graph.members[.linked], [root.id, parent.id, manual.id])
        XCTAssertEqual(graph.members[.independent], [ignored.id, plain.id])
        XCTAssertEqual(graph.members[.untagged], [parent.id, root.id, ignored.id, plain.id])
        XCTAssertEqual(graph.counts[.init(from: parent.id, to: manual.id)], 2)
        XCTAssertEqual(graph.counts.count, 2)
        XCTAssertEqual(graph.summary(root.id), "引用 2 条（直接 1）  ·  被 0 条引用")
        XCTAssertEqual(graph.summary(manual.id), "引用 0 条  ·  被 2 条引用（直接 1）")
        XCTAssertEqual(graph.summary(parent.id), "引用 1 条  ·  被 1 条引用")
    }

    func testTraceSeparatesSiblingsAndBypassesFromRealPaths() {
        let leaf = PromptEntry(title: "格式")
        let left = PromptEntry(title: "协作", blocks: [.init(source: leaf.id)])
        let right = PromptEntry(title: "风格", blocks: [.init(source: leaf.id)])
        let top = PromptEntry(title: "分析", blocks: [.init(source: left.id), .init(source: right.id), .init(source: leaf.id)])
        let graph = index([top, left, right, leaf])
        XCTAssertEqual(graph.trace(leaf.id).users, [left.id, right.id, top.id])
        XCTAssertEqual(graph.trace(top.id).sources, [left.id, right.id, leaf.id])
        let trace = graph.trace(left.id)
        XCTAssertTrue(trace.contains(left.id))
        XCTAssertTrue(trace.contains(top.id))
        XCTAssertTrue(trace.contains(leaf.id))
        XCTAssertFalse(trace.contains(right.id))
        XCTAssertTrue(trace.contains(.init(from: top.id, to: left.id)))
        XCTAssertTrue(trace.contains(.init(from: left.id, to: leaf.id)))
        XCTAssertFalse(trace.contains(.init(from: top.id, to: right.id)))
        XCTAssertFalse(trace.contains(.init(from: top.id, to: leaf.id)))
        XCTAssertFalse(trace.contains(.init(from: right.id, to: leaf.id)))
        XCTAssertEqual(graph.summary(leaf.id), "引用 0 条  ·  被 3 条引用")
    }

    func testDistinctComponentsAndLayoutAvoidNodeOverlap() throws {
        let leaf = PromptEntry(title: "同名")
        let parent = PromptEntry(title: "同名", blocks: [.init(source: leaf.id)])
        let top = PromptEntry(title: "组合", blocks: [.init(source: parent.id), .init(source: leaf.id)])
        let extra = PromptEntry(title: "独立")
        let second = PromptEntry(title: "另一组")
        let usesSecond = PromptEntry(title: "引用", blocks: [.init(source: second.id)])
        let entries = [parent, second, leaf, extra, top, usesSecond]
        let graph = index(entries)
        XCTAssertEqual(graph.groups.count, 2)
        XCTAssertEqual(graph.independent, [extra.id])
        let group = try XCTUnwrap(graph.groups.first)
        XCTAssertEqual(Set(group.nodes), [top.id, parent.id, leaf.id])
        let layout = group.layout(width: 514)
        XCTAssertLessThanOrEqual(layout.size.width, 514)
        XCTAssertEqual(layout.nodes, index(entries).groups.first?.layout(width: 514).nodes)
        let lane = try XCTUnwrap(layout.lanes[.init(from: top.id, to: leaf.id)]?.first)
        XCTAssertFalse(layout.nodes.values.contains { $0.intersects(lane) })
        for edge in group.links {
            let start = try XCTUnwrap(layout.nodes[edge.from])
            let end = try XCTUnwrap(layout.nodes[edge.to])
            XCTAssertLessThan(start.maxX, end.minX)
            XCTAssertTrue(CGRect(origin: .zero, size: layout.size).contains(start))
        }
        let more = PromptEntry(title: "更多", blocks: [.init(source: top.id)])
        XCTAssertGreaterThan(index(entries + [more]).groups[0].layout(width: 514).size.width, 514)
    }

    @MainActor func testFilteringOutsideSelectionAndLiveEdits() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let tag = UUID()
        let a = PromptEntry(title: "背景", blocks: [.init(text: "项目说明")], tags: [tag], allowsAIReference: false)
        let b = PromptEntry(title: "审查", blocks: [.init(source: a.id)])
        let c = PromptEntry(title: "其他", blocks: [.init(text: "项目")], allowsAIReference: false)
        owner.document = PromptDocument(entries: [a, b, c], groups: [.init(name: "分组")])
        owner.document.tags = [.init(id: tag, group: owner.document.groups[0].id, name: "测试")]
        let browser = owner.browser
        browser.query = "项目"
        browser.filters = [tag]
        browser.toggleRelations(owner)
        browser.filter(.manual)
        XCTAssertEqual(browser.rows(owner), [a])
        XCTAssertEqual(owner.relations.members[.manual]?.count, 2)
        browser.hovering(b.id, over: true, owner: owner, from: .graph)
        XCTAssertEqual(browser.rows(owner), [a])
        browser.select(b.id, owner, from: .graph)
        XCTAssertEqual(browser.rows(owner), [b,a])
        XCTAssertEqual(browser.results(owner), [a])
        browser.move(1, owner)
        XCTAssertEqual(browser.active, a.id)
        XCTAssertEqual(browser.rows(owner), [a])
        browser.filter(.manual)
        XCTAssertNil(browser.statistic)
        browser.filter(.independent)
        XCTAssertTrue(browser.rows(owner).isEmpty)
        browser.select(b.id, owner, from: .graph)
        browser.toggleRelations(owner)
        XCTAssertNil(browser.statistic)
        XCTAssertNil(browser.active)
        XCTAssertEqual(browser.query, "项目")
        XCTAssertEqual(browser.filters, [tag])
        XCTAssertEqual(browser.rows(owner), [a])
        owner.document.remove(a)
        XCTAssertTrue(owner.relations.groups.isEmpty)
        XCTAssertEqual(owner.relations.independent, [b.id, c.id])
        owner.document.save(a)
        owner.document.save(b)
        XCTAssertEqual(owner.relations.users[a.id], [b.id])
    }

    @MainActor func testPanelAnchorsPreviewAndDraftSurviveRoundTrip() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let a = PromptEntry(title: "第一层", blocks: [.init(text: "原文")])
        let b = PromptEntry(title: "第二层", blocks: [.init(source: a.id)])
        let c = PromptEntry(title: "第三层", blocks: [.init(source: b.id)])
        let d = PromptEntry(title: "第四层", blocks: [.init(source: c.id)])
        let extras = (1...65).map { PromptEntry(title: "其他独立提示词 \($0)", blocks: [.init(text: "内容")]) }
        owner.document = PromptDocument(enabled: true, size: CGSize(width: 760, height: 525),
                                        entries: [a,b,c,d] + extras, draft: [.init(text: String(repeating: "草稿\n", count: 60))])
        let panel = try XCTUnwrap(owner.panelContent.show(.init(x: 400, y: screen.visibleFrame.maxY, width: 26, height: 20), screen, false))
        // This test drives hover explicitly. Keep the physical pointer from
        // selecting unrelated rows while the two surfaces scroll underneath it.
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        let host = try XCTUnwrap(panel.contentView)
        let browser = owner.browser
        try await waitUntil { owner.textView?.window === panel }
        let draft = try XCTUnwrap(owner.textView)
        let selection = NSRange(location: 150, length: 2)
        owner.select(selection)
        draft.sync()
        let scroll = try XCTUnwrap(draft.enclosingScrollView)
        let before = scroll.contentView.bounds.origin
        let undo = owner.history.back.count
        XCTAssertTrue(panel.makeFirstResponder(draft))
        browser.toggleRelations(owner)
        func node(_ entry: PromptEntry) -> NSView? { browser.graphAnchors.object(forKey: entry.id as NSUUID) }
        func visible(_ entry: PromptEntry) -> Bool {
            guard let view = node(entry), view.window === panel else { return false }
            return view.visibleRect.contains(view.bounds) && view.bounds.width > 0
        }
        try await waitUntil { visible(d) && panel.firstResponder !== draft }
        let header = try XCTUnwrap(host.subviews.first { $0 is NSHostingView<PromptHeader> })
        XCTAssertGreaterThanOrEqual(header.frame.width, header.intrinsicContentSize.width)
        XCTAssertLessThan(header.frame.maxX, host.frame.maxX - 65)
        XCTAssertFalse(visible(a))
        browser.hovering(d.id, over: true, owner: owner, from: .graph)
        try await waitUntil { browser.shown == d.id }
        XCTAssertNil(browser.active)
        browser.select(d.id, owner, from: .graph)
        try await waitUntil { browser.anchors.object(forKey: d.id as NSUUID)?.window === panel }
        browser.hovering(c.id, over: true, owner: owner, from: .graph)
        browser.hovering(c.id, over: false, owner: owner)
        XCTAssertEqual(browser.previewTarget, c.id)
        browser.hovering(c.id, over: false, owner: owner, from: .graph)
        XCTAssertEqual(browser.previewTarget, d.id)
        browser.select(a.id, owner)
        try await waitUntil { visible(a) && browser.shown == a.id }
        let last = try XCTUnwrap(extras.last)
        browser.select(last.id, owner)
        try await waitUntil { visible(last) }
        browser.select(b.id, owner)
        try await waitUntil { visible(b) && browser.shown == b.id }
        XCTAssertTrue(browser.escape(owner))
        XCTAssertEqual(browser.active, b.id)
        XCTAssertNil(browser.previewTarget)
        XCTAssertTrue(browser.escape(owner))
        XCTAssertTrue(browser.showsRelations)
        XCTAssertNil(browser.active)
        XCTAssertTrue(browser.escape(owner))
        XCTAssertFalse(browser.showsRelations)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(owner.textView === draft)
        XCTAssertEqual(owner.selection, selection)
        XCTAssertEqual(owner.history.back.count, undo)
        XCTAssertEqual(scroll.contentView.bounds.origin, before)
        browser.toggleRelations(owner)
        browser.filter(.linked)
        browser.insert(b, owner)
        XCTAssertFalse(browser.showsRelations)
        XCTAssertNil(browser.statistic)
        XCTAssertTrue(owner.document.composition.raw.contains("原文"))
        XCTAssertEqual(owner.selection.location, selection.location + 2)
    }

    @MainActor func testClickKeyboardResizeAndTallGroup() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let leaf = PromptEntry(title: "输出格式", blocks: [.init(text: "按列表输出")])
        let middle = PromptEntry(title: "协作规则", blocks: [.init(source: leaf.id)])
        let parent = PromptEntry(title: "工作流程", blocks: [.init(source: middle.id)])
        let roots = (1...14).map { PromptEntry(title: "使用者 \($0)", blocks: [.init(source: parent.id)]) }
        owner.document = PromptDocument(enabled: true, size: CGSize(width: 1080, height: 700),
                                        sort: .title, entries: [leaf, middle, parent] + roots)
        let panel = try XCTUnwrap(owner.panelContent.show(.init(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY,
                                                               width: 24, height: 20), screen, false))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        let browser = owner.browser
        try await waitUntil { owner.textView?.window === panel }
        browser.toggleRelations(owner)
        func anchor(_ item: PromptEntry) -> NSView? { browser.graphAnchors.object(forKey: item.id as NSUUID) }
        func visible(_ item: PromptEntry) -> Bool {
            guard let view = anchor(item), view.window === panel, !view.bounds.isEmpty else { return false }
            var parent = view.enclosingScrollView
            while let scroll = parent, let doc = scroll.documentView {
                if !scroll.documentVisibleRect.contains(doc.convert(view.bounds, from: view)) { return false }
                parent = scroll.enclosingScrollView
            }
            return true
        }
        try await waitUntil { visible(roots[0]) }
        try await waitUntil { browser.listFocused }
        let first = try XCTUnwrap(anchor(roots[0]))
        let click = first.convert(.init(x: first.bounds.midX, y: first.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: click, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            panel.sendEvent(event)
        }
        try await waitUntil { browser.active == roots[0].id && browser.shown == roots[0].id }
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125))
        panel.sendEvent(down)
        try await waitUntil { browser.active == roots[1].id && browser.shown == roots[1].id }
        panel.setContentSize(CGSize(width: 760, height: 525))
        browser.select(leaf.id, owner)
        try await waitUntil { visible(leaf) && browser.shown == leaf.id }
        let bottom = try XCTUnwrap(roots.last)
        browser.select(bottom.id, owner)
        try await waitUntil { visible(bottom) }
        browser.filter(.linked)
        owner.document.entries = [leaf]
        try await waitUntil { visible(leaf) && browser.rows(owner).isEmpty }
        browser.select(leaf.id, owner, from: .graph)
        try await waitUntil { browser.shown == leaf.id && browser.rows(owner) == [leaf] }
    }
}
