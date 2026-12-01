@testable import StatusBarCore
import AppKit
import XCTest

final class LineCountFavoritesTests: XCTestCase {
    func testUnlimitedOrderedCollectionAndShortestDistinctTitles() throws {
        let root = try temporaryDirectory()
        let storeFile = root.appending(path: "favorites.json")
        var favorites = LineCountFavorites(file: storeFile)
        let paths = ["one/docs/README.md", "two/docs/README.md", "other/README.md",
                     "资料", "项目甲", "项目乙", "项目丙"]
        let entries = try paths.map { path in
            let url = root.appending(path: path)
            if url.pathExtension == "md" {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: url)
            } else {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
            return try LineCountFavorite(url: url)
        }
        for entry in entries { try favorites.store(entry) }
        XCTAssertEqual(LineCountFavorites(file: storeFile).entries, entries)
        let titles = LineCountFavorite.menuTitles(for: entries)
        XCTAssertEqual(entries.map { titles[$0.id] }, ["README.md — one/docs", "README.md — two/docs",
            "README.md — other", "资料", "项目甲", "项目乙", "项目丙"])
        try favorites.remove(entries[0].id)
        try favorites.store(entries[0])
        XCTAssertEqual(LineCountFavorites(file: storeFile).entries, Array(entries.dropFirst()) + [entries[0]])
    }

    @MainActor func testFavoriteThroughResultPanelAndNativeMenu() async throws {
        let app = NSApplication.shared
        let root = try temporaryDirectory()
        let store = root.appending(path: "favorites.json")
        let project = root.appending(path: "原名", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try Data("first\n".utf8).write(to: project.appending(path: "a.swift"))
        var selection = project
        var pickerCalls = 0
        let tools = FileToolsMenu(favoritesFile: store, select: { _, _ in pickerCalls += 1; return selection })
        let menu = NSMenu()
        menu.autoenablesItems = false
        tools.add(to: menu)
        let parent = menu.items[0], locations = try XCTUnwrap(parent.submenu)
        XCTAssertEqual(locations.items.map(\.title), ["选择统计位置"])
        XCTAssertNil(menu.items[1].submenu)

        func open(_ index: Int) async throws -> FileToolResultPanel {
            locations.performActionForItem(at: index)
            try await waitUntil { parent.isEnabled }
            return try XCTUnwrap(app.windows.compactMap { $0 as? FileToolResultPanel }.first(where: \.isVisible))
        }
        func star(_ panel: FileToolResultPanel, _ tip: String) throws -> NSButton {
            try XCTUnwrap(view(try XCTUnwrap(panel.contentView)) { (b: NSButton) in b.toolTip == tip && !b.isHidden })
        }
        var panel = try await open(0)
        defer { panel.close() }
        let previousFeedback = OperationFeedback.deliver
        defer { OperationFeedback.deliver = previousFeedback }
        var notices: [(String, NSScreen)] = []
        OperationFeedback.deliver = { notices.append(($0, $1)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.path))
        let button = try star(panel, "收藏此位置")
        let favoriteScreen = try XCTUnwrap(panel.screen)
        button.performClick(nil)
        try await waitUntil { locations.numberOfItems == 3 && button.toolTip == "取消收藏" }
        XCTAssertEqual(notices.map { $0.0 }, ["已收藏"])
        XCTAssertEqual(notices.last?.1, favoriteScreen)
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(locations.items[1].isSeparatorItem)
        XCTAssertEqual(locations.items[2].title, "原名")
        let savedID = try XCTUnwrap(locations.items[2].representedObject as? UUID)

        let moved = root.appending(path: String(repeating: "改名后的长项目名", count: 9), directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: project, to: moved)
        try Data("first\nsecond\nthird".utf8).write(to: moved.appending(path: "a.swift"))
        panel = try await open(2)
        XCTAssertEqual(pickerCalls, 1)
        XCTAssertEqual(locations.items[2].title, moved.lastPathComponent)
        XCTAssertEqual(locations.items[2].representedObject as? UUID, savedID)
        let content = try XCTUnwrap(panel.contentView)
        XCTAssertNotNil(view(content) { (t: NSTextField) in t.stringValue == "3" })
        content.layoutSubtreeIfNeeded()
        let longName = try XCTUnwrap(view(content) { (t: NSTextField) in t.stringValue == moved.lastPathComponent })
        let savedStar = try star(panel, "取消收藏")
        let frame = savedStar.convert(savedStar.bounds, to: content)
        XCTAssertGreaterThan(frame.width, 10)
        XCTAssertTrue(content.bounds.contains(frame))
        XCTAssertLessThanOrEqual(longName.convert(longName.bounds, to: content).maxX, frame.minX + 1)

        // Re-selecting a favorite after another rename must still find the original entry.
        selection = root.appending(path: "再次改名", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: moved, to: selection)
        panel = try await open(0)
        _ = try star(panel, "取消收藏")
        XCTAssertEqual(locations.items.map(\.title).last, selection.lastPathComponent)
        XCTAssertEqual(locations.numberOfItems, 3)
        XCTAssertEqual(LineCountFavorites(file: store).entries.map(\.id), [savedID])

        try FileManager.default.removeItem(at: selection)
        panel = try await open(2)
        XCTAssertEqual(pickerCalls, 2)
        let failedContent = try XCTUnwrap(panel.contentView)
        XCTAssertNotNil(view(failedContent) { (t: NSTextField) in t.stringValue == "无法统计行数" })
        let remove = try star(panel, "取消收藏")
        let removalScreen = try XCTUnwrap(panel.screen)
        remove.performClick(nil)
        try await waitUntil { locations.numberOfItems == 1 && remove.isHidden }
        XCTAssertEqual(notices.map { $0.0 }, ["已收藏", "已取消收藏"])
        XCTAssertEqual(notices.last?.1, removalScreen)
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(LineCountFavorites(file: store).entries.isEmpty)
    }

    @MainActor func testFavoriteWriteFailureCanBeRetriedInPlace() async throws {
        let app = NSApplication.shared
        let root = try temporaryDirectory()
        let store = root.appending(path: "favorites.json")
        let target = root.appending(path: "sample.txt")
        try Data("sample".utf8).write(to: target)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let tools = FileToolsMenu(favoritesFile: store, select: { _, _ in target })
        tools.add(to: menu)
        let locations = try XCTUnwrap(menu.items[0].submenu)
        locations.performActionForItem(at: 0)
        try await waitUntil { menu.items[0].isEnabled }
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? FileToolResultPanel }.first(where: \.isVisible))
        defer { panel.close() }
        let previousFeedback = OperationFeedback.deliver
        defer { OperationFeedback.deliver = previousFeedback }
        var notices: [String] = []
        OperationFeedback.deliver = { message, _ in notices.append(message) }
        let content = try XCTUnwrap(panel.contentView)
        let star = try XCTUnwrap(view(content) { (b: NSButton) in b.toolTip == "收藏此位置" })
        let invalid = Data("invalid".utf8)
        try invalid.write(to: store)
        star.performClick(nil)
        try await waitUntil { self.view(content) { (t: NSTextField) in t.stringValue == "收藏保存失败" && !t.isHidden } != nil }
        XCTAssertEqual(try Data(contentsOf: store), invalid)
        XCTAssertEqual(star.toolTip, "收藏此位置")
        XCTAssertEqual(locations.numberOfItems, 1)
        XCTAssertTrue(notices.isEmpty)
        try FileManager.default.removeItem(at: store)
        star.performClick(nil)
        try await waitUntil { star.toolTip == "取消收藏" }
        XCTAssertEqual(notices, ["已收藏"])
        XCTAssertEqual(locations.items.last?.title, "sample.txt")
        XCTAssertEqual(LineCountFavorites(file: store).entries.count, 1)
        XCTAssertTrue(panel.isVisible)
    }
}
