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

    func testLocalChangeIsIsolatedAndUndoRestoresSelectionAndLink() throws {
        let edit = editor()
        let before = edit.layout.composition.raw
        let range = (before as NSString).range(of: "窄窗")
        edit.select(range)
        edit.replace(range, with: "小窗")
        XCTAssertNotNil(edit.pending)
        XCTAssertEqual(edit.layout.composition.raw, before)
        edit.resolve(shared: nil)
        XCTAssertEqual(edit.selection, range)
        XCTAssertFalse(edit.canUndo)
        edit.replace(range, with: "小窗")
        edit.resolve(shared: false)
        XCTAssertEqual(edit.layout.composition.raw, "🍎检查小窗口和{{尺寸}}。\n窄窗口和{{尺寸}}")
        XCTAssertEqual(edit.layout.references.count, 1)
        XCTAssertTrue(edit.shared.isEmpty)
        XCTAssertEqual(edit.graph.entries[edit.original.id]?.blocks.first(where: { !$0.enabled })?.text, "隐藏")
        edit.undo()
        XCTAssertEqual(edit.layout.composition.raw, before)
        XCTAssertEqual(edit.selection, range)
        XCTAssertEqual(edit.layout.references.count, 2)
        edit.undo(redo: true)
        XCTAssertEqual(edit.layout.references.count, 1)
        XCTAssertEqual(edit.graph.entries[source.id], source)
    }

    func testSharedChangesRetargetSecondOccurrenceAndSaveWithLiveDraft() throws {
        let edit = editor()
        let second = try XCTUnwrap(edit.layout.references.last)
        let here = NSRange(location: second.range.location + 1, length: 0)
        edit.select(here)
        edit.replace(here, with: "小")
        edit.resolve(shared: true)
        XCTAssertEqual(edit.selection.location, here.location + 2)
        edit.replace(edit.selection, with: "型")
        XCTAssertNil(edit.pending)
        XCTAssertEqual(edit.layout.composition.raw, "🍎检查窄小型窗口和{{尺寸}}。\n窄小型窗口和{{尺寸}}")
        let live = PromptDocument(entries: [edit.original, source], draft: [.init(text: "独立草稿")], values: ["尺寸": "新值"])
        let saved = try edit.merging(into: live, title: "改名", tags: [], newTags: [], groups: [])
        XCTAssertEqual(saved.draft, live.draft)
        XCTAssertEqual(saved.values, live.values)
        XCTAssertEqual(saved.entries[1].blocks.first?.text, "窄小型窗口和{{尺寸}}")
        XCTAssertEqual(saved.entries[0].sources, [source.id, source.id])
        XCTAssertThrowsError(try edit.merging(into: saved, title: "覆盖", tags: [], newTags: [], groups: []))
    }

    func testCrossBoundaryProtectedAndNarrowed() {
        let edit = editor()
        let original = edit.layout.composition.raw
        let range = (original as NSString).range(of: "检查窄窗口")
        edit.select(range)
        edit.replace(range, with: "改")
        XCTAssertNil(edit.pending)
        XCTAssertTrue(edit.crosses)
        XCTAssertFalse(edit.canUndo)
        XCTAssertEqual(edit.layout.composition.raw, original)
        edit.narrow(toReference: false)
        XCTAssertEqual(edit.selectedText, "检查")
        edit.select(range)
        edit.narrow(toReference: true)
        XCTAssertEqual(edit.selectedText, "窄窗口")
        edit.select(edit.layout.composition.full)
        edit.replace(edit.selection, with: "")
        XCTAssertTrue(edit.crosses)
        XCTAssertEqual(edit.layout.composition.raw, original)
    }

    func testEdgesAndDeletingLinkAreLocal() throws {
        let edit = editor()
        let link = try XCTUnwrap(edit.layout.references.first)
        edit.select(.init(location: link.range.location, length: 0))
        edit.replace(edit.selection, with: "所有")
        XCTAssertNil(edit.pending)
        XCTAssertEqual(edit.graph.entries[source.id], source)
        XCTAssertTrue(edit.removeAdjacent(backwards: false))
        XCTAssertEqual(edit.layout.references.count, 1)
        edit.undo()
        XCTAssertEqual(edit.layout.references.count, 2)
        let right = NSMaxRange(try XCTUnwrap(edit.layout.references.first).range)
        edit.select(.init(location: right, length: 0))
        XCTAssertTrue(edit.removeAdjacent(backwards: true))
        XCTAssertEqual(edit.graph.entries[source.id], source)
    }

    func testNestedLocalAndTransitiveImpact() throws {
        let sibling = PromptEntry(title: "环境", blocks: [.init(text: "macOS")])
        let parent = PromptEntry(title: "组合", blocks: [.init(source: source.id), .init(source: sibling.id)])
        let root = PromptEntry(title: "父级", blocks: [.init(source: parent.id)])
        let indirect = PromptEntry(title: "另一条", blocks: [.init(source: parent.id), .init(source: source.id)])
        let library = PromptLibrary([root, parent, sibling, source, indirect])
        let edit = PromptLibraryEdit(entry: root, library: library)
        edit.select(.init(location: 1, length: 0))
        edit.replace(edit.selection, with: "小")
        XCTAssertEqual(edit.pending?.reference.source, source.id)
        edit.resolve(shared: false)
        XCTAssertEqual(edit.graph.entries[root.id]?.sources, [sibling.id])
        XCTAssertEqual(edit.graph.entries[parent.id], parent)
        edit.undo()
        edit.replace(edit.selection, with: "大")
        edit.resolve(shared: true)
        XCTAssertEqual(Set(edit.affected.map(\.id)), [parent.id, indirect.id])
        XCTAssertEqual(edit.shared.map(\.id), [source.id])
    }

    func testExtractionCycleAndColorPersistence() throws {
        let root = PromptEntry(title: "测试", blocks: [.init(text: "甲乙丙")])
        let parent = PromptEntry(title: "上级", blocks: [.init(source: root.id)])
        let edit = PromptLibraryEdit(entry: root, library: PromptLibrary([root, parent]))
        edit.insert(parent.id)
        XCTAssertFalse(edit.canUndo)
        XCTAssertNotNil(edit.message)
        edit.select(.init(location: 1, length: 1))
        edit.extract("中间")
        let group = PromptGroup(name: "测试")
        let tag = PromptTag(group: group.id, name: "青", color: .teal)
        let saved = try edit.merging(into: .init(entries: [root,parent]), title: "测试",
                                     tags: [tag.id], newTags: [tag], groups: [group])
        XCTAssertEqual(saved.entries.count, 3)
        XCTAssertEqual(PromptLibrary(saved.entries).bodies[root.id], "甲乙丙")
        let copy = try JSONDecoder().decode(PromptDocument.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(copy.tags.first?.color, .teal)
        XCTAssertEqual(copy.entries.first?.tags, [tag.id])
    }

    func testNativeCaretAndIMECommitOnce() throws {
        let edit = editor()
        let view = PromptLibraryTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        view.configure(edit)
        let link = try XCTUnwrap(edit.layout.references.first)
        let start = link.range.location
        view.setSelectedRange(.init(location: start - 1, length: 0))
        view.moveRight(nil)
        view.moveRight(nil)
        XCTAssertEqual(view.selectedRange().location, start + 1)
        view.setMarkedText("x", selectedRange: .init(location: 1, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
        view.setMarkedText("xiao", selectedRange: .init(location: 4, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
        XCTAssertNil(edit.pending)
        view.insertText("小", replacementRange: .init(location: NSNotFound, length: 0))
        XCTAssertEqual(edit.pending?.change.parts.first?.text, "小")
        edit.resolve(shared: true)
        XCTAssertEqual(edit.graph.bodies[source.id], "窄小窗口和{{尺寸}}")
        edit.undo()
        XCTAssertFalse(edit.canUndo)
        XCTAssertEqual(edit.layout.references.count, 2)
        view.setSelectedRange(.init(location: start-1, length: 4))
        view.insertText("查改", replacementRange: .init(location: NSNotFound, length: 0))
        XCTAssertTrue(edit.crosses)
        XCTAssertNil(edit.pending)
    }
}
