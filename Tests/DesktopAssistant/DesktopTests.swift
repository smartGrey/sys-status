import AppKit
import XCTest
@testable import StatusBarCore

extension XCTestCase {
    @MainActor
    func makeTestDesktop(url: URL, root: URL, file: StaticString = #filePath, line: UInt = #line,
                     report: (@MainActor (Error) -> Void)? = nil) -> DesktopAssistantController {
        DesktopAssistantController(url: url, root: root, presentDesktop: false, report: report ?? { error in
            XCTFail(error.localizedDescription, file: file, line: line)
        })
    }
}

final class DesktopTests: XCTestCase {
    private func directory(_ name: String, in base: URL) throws -> URL {
        let url = base.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func write(_ name: String, in base: URL, value: String = "test") throws -> URL {
        let url = base.appending(path: name)
        try Data(value.utf8).write(to: url, options: .withoutOverwriting)
        return url
    }

    private func engine(_ base: URL) throws -> DesktopFileOperations {
        let bin = try directory("test-trash", in: base)
        return DesktopFileOperations(journal: base.appending(path: "operation.json")) { source in
            let dest = bin.appending(path: UUID().uuidString)
            try FileManager.default.moveItem(at: source, to: dest)
            return dest
        }
    }

    func testIndexOnlyReadsOneLevelAndTracksRenameWithoutFollowingLinks() throws {
        let base = try temporaryDirectory(), root = try directory("Desktop", in: base)
        let folder = try directory("folder", in: root)
        _ = try write("inside", in: folder)
        let current = try write("one.txt", in: root)
        _ = try write(".hidden", in: root)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: folder)
        let snapshot = try DesktopIndex.read(root, mounts: false, internalDisks: false)
        XCTAssertEqual(snapshot.entries.count, 4)
        XCTAssertEqual(snapshot.entries.filter(\.folder).map(\.name), ["folder"])
        XCTAssertEqual(snapshot.entries.filter(\.hidden).map(\.name), [".hidden"])
        let id = try XCTUnwrap(snapshot.entries.first { $0.name == "one.txt" }).id
        let old = try DesktopFile(current)
        try FileManager.default.moveItem(at: current, to: root.appending(path: "renamed"))
        _ = try write("one.txt", in: root)
        XCTAssertThrowsError(try old.verify())
        let renamed = try DesktopIndex.read(root, mounts: false, internalDisks: false)
        XCTAssertEqual(renamed.entries.first(where: { $0.name == "renamed" })?.id, id)
        XCTAssertNotEqual(renamed.entries.first(where: { $0.name == "one.txt" })?.id, id)
        try FileManager.default.linkItem(at: current, to: root.appending(path: "two.txt"))
        let links = try DesktopIndex.read(root, mounts: false, internalDisks: false)
        XCTAssertEqual(Set(links.entries.map(\.id)).count, 6)
    }

    @MainActor
    func testOptInWatchingSleepWakeAndStatusPanel() async throws {
        let base = try temporaryDirectory(), root = try directory("Desktop", in: base)
        let owner = makeTestDesktop(url: base.appending(path: "settings.json"), root: root)
        owner.restore()
        owner.setAwake(true)
        XCTAssertNil(owner.rootIdentity)
        var settings = owner.settings
        settings.showDisks = false
        XCTAssertTrue(owner.persist(settings))
        owner.setEnabled(true)
        defer { owner.setEnabled(false); owner.setAwake(false) }
        for _ in 0..<75 where owner.rootIdentity == nil { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertNotNil(owner.rootIdentity)
        _ = try write("new.txt", in: root)
        for _ in 0..<75 where owner.items.isEmpty { try await Task.sleep(for: .milliseconds(40)) }
        let item = try XCTUnwrap(owner.items.values.first)
        XCTAssertEqual(item.name, "new.txt")
        let group = DesktopGroup(name: "暂存")
        owner.change { state in
            state.groups.append(group)
            state.columns[1].append(group.id)
            state.put([item.id], in: group.id)
        }
        XCTAssertEqual(owner.organization.group(group.id)?.items, [item.id])
        owner.undo()
        XCTAssertNil(owner.organization.group(group.id))
        owner.setAwake(false)
        _ = try write("after.txt", in: root)
        owner.setAwake(true)
        for _ in 0..<75 where owner.items.count < 2 { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(owner.items.count, 2)
        let screen = try XCTUnwrap(NSScreen.main)
        let content = owner.panelContent
        let anchor = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 18, height: 22)
        let panel = try XCTUnwrap(content.show(anchor, screen, false))
        XCTAssertEqual(panel.frame.width, 400)
        let board = try XCTUnwrap(owner.quickBoard)
        XCTAssertEqual(board.frame.size, NSSize(width: 400, height: 510))
        XCTAssertEqual(board.sections.first?.entries.count, 2)
        XCTAssertEqual(board.sections.first?.group.id, DesktopGroup.recent)
        XCTAssertTrue(board.sections.filter { $0.group.ordinary }.allSatisfy { $0.group.collapsed })
        content.close()
        XCTAssertNil(owner.quickBoard)
        XCTAssertNil(owner.surface)
        owner.setEnabled(false)
        XCTAssertTrue(owner.items.isEmpty)
        XCTAssertFalse(try owner.store.load().enabled)
        XCTAssertEqual(StatusEntry.desktopGlyph().size, NSSize(width:18,height:15))
    }

    func testVirtualGroupsRemainExclusiveAndKeepTagsOnRemoval() {
        var state = DesktopOrganization()
        state.reconcile(["c", "b", "a"])
        let group = DesktopGroup(name: "项目")
        state.groups.append(group)
        state.columns[1].append(group.id)
        state.put(["b", "a"], in: group.id)
        state.put(["a"], in: group.id, before: "b")
        let label = DesktopTag(name: "待整理", color: 4)
        state.tags = [label]
        state.labels["b"] = [label.id]
        state.reconcile(["d", "a", "b", "c"])
        XCTAssertEqual(state.group(group.id)?.items, ["a", "b"])
        XCTAssertEqual(state.group(DesktopGroup.inbox)?.items, ["c", "d"])
        state.remove(DesktopGroup.disks)
        state.remove(DesktopGroup.inbox)
        state.put(["c"], in: DesktopGroup.disks)
        state.remove(group.id)
        XCTAssertEqual(state.group(DesktopGroup.inbox)?.items, ["c", "d", "a", "b"])
        XCTAssertEqual(state.labels["b"], [label.id])
        XCTAssertTrue(state.valid)
        state.reconcile(["a", "d", "c"])
        XCTAssertTrue(state.labels.isEmpty)
    }

    @MainActor
    func testRealImportVirtualGroupingAndUndoUseOnlyTestDirectory() async throws {
        let base = try temporaryDirectory(), root = try directory("Desktop", in: base)
        let owner = makeTestDesktop(url: base.appending(path: "settings.json"), root: root)
        let external = try DesktopFile(write("new.txt", in: base))
        let folder = try directory("素材", in: root)
        owner.setEnabled(true)
        defer { owner.setEnabled(false); owner.setAwake(false) }
        var settings = owner.settings
        settings.showDisks = false
        XCTAssertTrue(owner.persist(settings))
        owner.setAwake(true)
        for _ in 0..<100 where owner.rootIdentity == nil { try await Task.sleep(for: .milliseconds(30)) }
        let group = DesktopGroup(name: "手动")
        owner.change { state in state.groups.append(group); state.columns[1].append(group.id) }
        XCTAssertTrue(owner.accept([external], folder: nil, copy: false, group: group.id, before: nil))
        for _ in 0..<100 where owner.busy { try await Task.sleep(for: .milliseconds(30)) }
        let id = try XCTUnwrap(owner.organization.group(group.id)?.items.first)
        let desktop = try DesktopFile(root.appending(path: "new.txt"), expected: external.stamp)
        XCTAssertTrue(owner.accept([desktop], folder: nil, copy: false, group: DesktopGroup.inbox, before: nil))
        try desktop.verify()
        XCTAssertEqual(owner.organization.group(DesktopGroup.inbox)?.items.last, id)
        let target = try XCTUnwrap(owner.items.values.first(where: \.folder))
        XCTAssertTrue(owner.accept([desktop], folder: target, copy: false, group: nil, before: nil))
        for _ in 0..<100 where owner.busy { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertNil(owner.items[id])
        XCTAssertEqual(try DesktopStamp(folder.appending(path: "new.txt")), desktop.stamp)
        owner.undo()
        for _ in 0..<100 where owner.busy { try await Task.sleep(for: .milliseconds(30)) }
        try desktop.verify()
        XCTAssertEqual(owner.items[id]?.stamp, external.stamp)
        owner.undo()
        XCTAssertEqual(owner.organization.group(group.id)?.items, [id])
        owner.undo()
        for _ in 0..<100 where owner.busy { try await Task.sleep(for: .milliseconds(30)) }
        try external.verify()
        XCTAssertNil(owner.items[id])
    }

    @MainActor
    func testOffscreenDesktopLevelAndVisibleArrivals() throws {
        guard let screen = DesktopWindow.builtIn else { throw XCTSkip("没有可用的独立内置屏幕") }
        let base = try temporaryDirectory(), root = try directory("Desktop", in: base)
        let owner = makeTestDesktop(url: base.appending(path: "settings.json"), root: root)
        owner.setEnabled(true)
        defer { owner.setEnabled(false) }
        _ = try write("older.txt", in: root)
        let initial = try DesktopIndex.read(root, mounts: false, internalDisks: false)
        owner.apply(initial)
        let window = DesktopWindow(owner: owner, screen: screen)
        owner.surface = window
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.frame, screen.frame)
        XCTAssertEqual(window.board.bounds.size, screen.frame.size)
        XCTAssertGreaterThan(window.level.rawValue, Int(CGWindowLevelForKey(.desktopIconWindow)))
        XCTAssertLessThan(window.level.rawValue, NSWindow.Level.normal.rawValue)
        let board = window.board
        board.selection = [try XCTUnwrap(initial.entries.first).id]
        _ = try write("arrived.txt", in: root)
        owner.receive(try DesktopIndex.read(root, mounts: false, internalDisks: false))
        XCTAssertEqual(board.arrivals, 0)
        XCTAssertEqual(board.sections.first?.entries.count, 2)
        owner.flush(force: true)
        XCTAssertEqual(board.arrivals, 0)
        XCTAssertEqual(board.sections.first?.entries.count, 2)
        owner.change { $0.edit(DesktopGroup.inbox) { $0.collapsed = true } }
        XCTAssertTrue(board.selection.isEmpty)
        XCTAssertTrue(board.sections.first?.body.isEmpty == true)
        owner.toggleReveal()
        XCTAssertTrue(owner.revealed)
        XCTAssertFalse(window.isVisible)
        owner.toggleReveal()
        XCTAssertFalse(owner.revealed)
        XCTAssertTrue(owner.organization.group(DesktopGroup.inbox)?.collapsed == true)
        XCTAssertTrue(board.needsPanelToBecomeKey)
    }

    func testFixedColumnsShareHeightAndAllowEmptySlots() {
        var state = DesktopOrganization()
        let disk = DesktopGroup.disks, inbox = DesktopGroup.inbox
        state.place(disk, in:0, before:nil)
        XCTAssertEqual(state.columns[0], [inbox,disk])
        XCTAssertTrue(state.columns[1].isEmpty)
        let heights: [String: CGFloat] = [inbox:600,disk:260]
        let box = CGRect(x: 0, y: 0, width: 1610, height: 675)
        let cols = DesktopLayout.arrange(state, heights: heights, box: box, gap: 16).columns
        XCTAssertEqual(cols[0].heights,[399,260])
        state.place(disk,in:2,before:nil)
        XCTAssertEqual(state.columns[2],[disk])
        XCTAssertTrue(state.valid)
    }

    @MainActor
    func testInvalidDesktopEditIsReportedWithoutChangingStateOrFiles() throws {
        let base = try temporaryDirectory()
        var errors: [String] = []
        let owner = makeTestDesktop(url: base.appending(path: "settings"), root: try directory("Desktop", in: base)) {
            errors.append($0.localizedDescription)
        }
        owner.setEnabled(true)
        XCTAssertTrue(owner.changeStyle { $0.zoom = 90 })
        let saved = owner.settings
        let current = try Data(contentsOf: owner.store.url)
        let backup = try Data(contentsOf: owner.store.backup)
        owner.change { $0.edit(DesktopGroup.inbox) { $0.name = "整理中" } }
        XCTAssertEqual(errors, ["分组配置无效，本次更改未保存"])
        XCTAssertEqual(owner.settings, saved)
        XCTAssertTrue(owner.history.isEmpty)
        XCTAssertEqual(try Data(contentsOf: owner.store.url), current)
        XCTAssertEqual(try Data(contentsOf: owner.store.backup), backup)
    }

    func testSettingsOffByDefaultAndCorruptionDoesNotOverwriteBackup() throws {
        let base = try temporaryDirectory()
        let store = DesktopStore(url: base.appending(path: "settings.json"))
        var settings = try store.load()
        XCTAssertFalse(settings.enabled)
        try store.save(settings)
        settings.enabled = true
        try store.save(settings)
        XCTAssertTrue(try store.load().enabled)
        try Data("bad".utf8).write(to: store.url)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(settings))
        XCTAssertFalse(try store.read(store.backup).enabled)
        settings.organization.columns = []
        XCTAssertThrowsError(try store.save(settings))
    }

    func testReplaceAndUndoRestoreBothOriginals() throws {
        let base = try temporaryDirectory(), engine = try engine(base)
        let root = try directory("desktop", in: base), file = try DesktopFile(write("a.txt", in: base))
        let old = try DesktopFile(write("a.txt", in: root, value: "previous"))
        XCTAssertThrowsError(try engine.transfer(file, into: DesktopFile(root), name: "a.txt", copy: false))
        let change = try engine.transfer(file, into: DesktopFile(root), name: "a.txt", copy: false, replacing: old)
        XCTAssertEqual(try String(contentsOf: old.url, encoding: .utf8), "test")
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(change.previous).url, encoding: .utf8), "previous")
        XCTAssertNil(try engine.pending())
        try engine.undo(change)
        try old.verify()
        try file.verify()
        XCTAssertNil(try engine.pending())
    }

    func testReplaceFailureRollsBackWithoutDeletingAnything() throws {
        let base = try temporaryDirectory(), root = try directory("desktop", in: base)
        let engine = DesktopFileOperations(journal: base.appending(path: "journal")) { _ in throw DesktopError("denied") }
        let file = try DesktopFile(write("file", in: base))
        let old = try DesktopFile(write("file", in: root, value: "previous"))
        XCTAssertThrowsError(try engine.transfer(file, into: DesktopFile(root), name: "file", copy: false, replacing: old))
        try old.verify()
        try file.verify()
        XCTAssertNil(try engine.pending())
    }

    func testCopyUndoAndTrashUndoUseIsolatedBin() throws {
        let base = try temporaryDirectory(), engine = try engine(base)
        let root = try directory("desktop", in: base), file = try DesktopFile(write("report.txt", in: base))
        let copied = try engine.transfer(file, into: DesktopFile(root), name: "report.txt", copy: true)
        XCTAssertNotEqual(copied.result.stamp, file.stamp)
        try file.verify()
        XCTAssertEqual(try DesktopFileOperations.suggest(copied.result.url, folder: false).lastPathComponent, "report 2.txt")
        try engine.undo(copied)
        try file.verify()
        XCTAssertNil(try DesktopFile.existing(copied.result.url))
        let trashed = try engine.discard(file)
        XCTAssertNil(try DesktopFile.existing(file.url))
        try engine.undo(trashed)
        try file.verify()
    }

    func testCannotUndoIfCopyWasEditedAndCannotOverwriteAChangedDestination() throws {
        let base = try temporaryDirectory(), engine = try engine(base)
        let root = try directory("desktop", in: base), file = try DesktopFile(write("a.txt", in: base))
        let copied = try engine.transfer(file, into: DesktopFile(root), name: "a.txt", copy: true)
        let result = copied.result
        let changed = Date(timeIntervalSinceNow: 100)
        try FileManager.default.setAttributes([.modificationDate: changed], ofItemAtPath: result.url.path)
        XCTAssertThrowsError(try engine.undo(copied))
        XCTAssertEqual(try DesktopStamp(result.url), result.stamp)
        let edited = try DesktopFile(result.url)
        try FileManager.default.moveItem(at: result.url, to: root.appending(path: "kept.txt"))
        let new = try DesktopFile(write("a.txt", in: root, value: "changed"))
        XCTAssertThrowsError(try engine.transfer(file, into: DesktopFile(root), name: "a.txt", copy: false, replacing: edited))
        try new.verify()
        try file.verify()
        XCTAssertNil(try engine.pending())
    }

    func testStaleUndoAndUnfinishedJournalBlockFurtherChanges() throws {
        let base = try temporaryDirectory(), engine = try engine(base)
        let root = try directory("desktop", in: base), file = try DesktopFile(write("report", in: base))
        let moved = try engine.transfer(file, into: DesktopFile(root), name: "report", copy: false)
        let replacement = try DesktopFile(write("report", in: base))
        XCTAssertThrowsError(try engine.undo(moved))
        try replacement.verify()
        try moved.result.verify()
        let record = DesktopJournal(action: "移动", source: replacement.url, destination: moved.result.url)
        try AppDataFile.write(record, to: engine.journal)
        XCTAssertThrowsError(try engine.discard(replacement))
        XCTAssertEqual(try engine.pending()?.locations.count, 2)
        try replacement.verify()
        try moved.result.verify()
    }

    func testRejectsTraversalNonemptyFolderUndoAndFolderCycles() throws {
        let base = try temporaryDirectory(), engine = try engine(base)
        for name in ["", ".", "..", "../x", "a/b", "a:b", "a\u{0}b"] {
            XCTAssertThrowsError(try DesktopFileOperations.validate(name))
        }
        let folder = try engine.makeFolder(named: "folder", in: DesktopFile(base))
        let nested = try directory("nested", in: folder.result.url)
        XCTAssertThrowsError(try engine.undo(folder))
        XCTAssertThrowsError(try engine.transfer(folder.result, into: DesktopFile(nested), name: "test", copy: true))
        XCTAssertNil(try engine.pending())
    }

    @MainActor
    func testBoardFilteringSelectionAndOnlyRealFolderIconMovesFiles() throws {
        let base = try temporaryDirectory(), root = try directory("desktop", in: base)
        _ = try directory("素材", in: root)
        _ = try write("工作备忘 · 需要保留扩展名的长文件名和版本记录-2026.12.18.txt", in: root)
        _ = try write(".hidden", in: root)
        let owner = makeTestDesktop(url: base.appending(path: "model.json"), root: root)
        owner.restore()
        owner.setEnabled(true)
        defer { owner.setEnabled(false) }
        let index = try DesktopIndex.read(root, mounts: false, internalDisks: false)
        owner.apply(index)
        let board = DesktopBoard(owner: owner, quick: false)
        board.frame.size = NSSize(width: 850, height: 510)
        let folder = try XCTUnwrap(index.entries.first(where: \.folder))
        let tag = DesktopTag(name: "待归档", color: 1)
        owner.change { $0.tags.append(tag) }
        owner.setTag(tag.id, on: [folder.id])
        board.reload()
        let section = try XCTUnwrap(board.sections.first)
        XCTAssertEqual(section.entries.count, 2)
        let i = try XCTUnwrap(section.entries.firstIndex(of: folder))
        let row = section.rect(i), icon = section.icon(i)
        XCTAssertEqual(board.destination(at: .init(x: icon.midX, y: icon.midY))?.folder?.id, folder.id)
        let drop = try XCTUnwrap(board.destination(at: .init(x: row.midX, y: row.midY)))
        XCTAssertNil(drop.folder)
        XCTAssertEqual(drop.group, DesktopGroup.inbox)
        let disk = try XCTUnwrap(board.sections.first(where: { $0.group.id == DesktopGroup.disks }))
        XCTAssertNil(board.destination(at: .init(x:disk.frame.midX, y:disk.frame.midY)))
        XCTAssertEqual(section.visible(in: row), i..<(i + 1))
        let outside = NSRect(x: 650, y: 350, width: 40, height: 20)
        XCTAssertTrue(section.visible(in: outside).isEmpty)
        let bitmap = try XCTUnwrap(board.bitmapImageRepForCachingDisplay(in: board.bounds))
        board.cacheDisplay(in: board.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        let parts = DesktopBoard.filenameLines("文档 👩‍💻 2026-12-18-01.txt", width: 87, font: .systemFont(ofSize: 15))
        XCTAssertFalse(parts.0.isEmpty)
        XCTAssertTrue(parts.1.hasSuffix(".txt"))
        XCTAssertEqual(parts.0 + parts.1, "文档 👩‍💻 2026-12-18-01.txt")
        owner.filtering = tag.id
        board.reload()
        XCTAssertEqual(board.sections.first?.entries, [folder])
        owner.filtering = nil
        var settings = owner.settings
        settings.showHidden = true
        XCTAssertTrue(owner.persist(settings))
        board.reload()
        XCTAssertEqual(board.sections.first?.entries.count, 3)
        XCTAssertNil(owner.surface)
    }
}
