@testable import StatusBarCore
import AppKit
import XCTest

final class LineCountFavoritesTests: XCTestCase {
    func testRestoringCheckboxesAfterPartialScanAndNewFiles() {
        let old = LineGroup("a.swift", path: "Tests/a.swift", lines: 4)
        let new = LineGroup("b.swift", path: "Tests/b.swift", lines: 3)
        let group = LineGroup("Tests", path: "Tests/", lines: 7, children: [old, new])
        let empty = LineGroup("Fixtures", path: "Fixtures/", lines: 0)
        let exclusions: Set<String> = ["Tests/a.swift", "Fixtures/", "unreadable.swift"]
        var selection = DirectorySelection(groups: [group, empty], restoring: exclusions, partial: true)
        XCTAssertEqual(selection.lines, 3)
        XCTAssertEqual(selection.state(of: group), .mixed)
        XCTAssertEqual(selection.state(of: empty), .off)
        selection.setAll(true)
        XCTAssertEqual(selection.excludedPaths, ["unreadable.swift"])
        selection.toggle(old)
        XCTAssertEqual(selection.excludedPaths, ["Tests/a.swift", "unreadable.swift"])
        let complete = DirectorySelection(groups: [group], restoring: exclusions)
        XCTAssertEqual(complete.excludedPaths, ["Tests/a.swift"])
        let added = LineGroup("first.txt", path: "Fixtures/first.txt", lines: 1)
        let filled = LineGroup("Fixtures", path: "Fixtures/", lines: 1, children: [added])
        XCTAssertEqual(DirectorySelection(groups: [filled], restoring: exclusions).state(of: filled), .on)
    }

    @MainActor func testUnlimitedOrderedCollectionAndShortestDistinctTitles() throws {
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
        let tools = FileToolsMenu(favoritesFile: storeFile)
        let menu = NSMenu()
        tools.add(to: menu)
        let locations = try XCTUnwrap(menu.items.first?.submenu)
        XCTAssertEqual(locations.items.dropFirst(2).map(\.title), entries.compactMap { titles[$0.id] })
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
        let tools = FileToolsMenu(favoritesFile: store, select: { _, _, _, _ in pickerCalls += 1; return selection })
        let menu = NSMenu()
        menu.autoenablesItems = false
        tools.add(to: menu)
        let parent = menu.items[0], locations = try XCTUnwrap(parent.submenu)
        XCTAssertEqual(locations.items.map(\.title), ["选择统计位置"])
        XCTAssertNil(menu.items[1].submenu)

        func open(_ index: Int, on screen: NSScreen? = nil) async throws -> FileToolResultPanel {
            let previousMenuScreen = OperationFeedback.menuScreen
            OperationFeedback.menuScreen = screen
            locations.performActionForItem(at: index)
            OperationFeedback.menuScreen = previousMenuScreen
            try await waitUntil { parent.isEnabled }
            let result = try XCTUnwrap(app.windows.compactMap { $0 as? FileToolResultPanel }.first(where: \.isVisible))
            if let screen {
                XCTAssertEqual(result.screen, screen)
                XCTAssertEqual(result.frame.midX, screen.visibleFrame.midX, accuracy: 1)
                XCTAssertEqual(result.frame.midY, screen.visibleFrame.midY, accuracy: 1)
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
                XCTAssertEqual(result.level, .normal)
            }
            return result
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
        func control(_ title: String, in panel: FileToolResultPanel) throws -> NSButton {
            try XCTUnwrap(view(try XCTUnwrap(panel.contentView)) { (b: NSButton) in b.title == title })
        }
        try control("目录详情", in: panel).performClick(nil)
        try control("取消全选", in: panel).performClick(nil)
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
        let visibleLocations = try XCTUnwrap(panel.locationChoices).items.dropFirst()
        XCTAssertEqual(visibleLocations.map(\.title), ["选择统计位置"])

        XCTAssertEqual(LineCountFavorites(file: store).entries.first?.excludedPaths, ["a.swift"])

        let moved = root.appending(path: String(repeating: "改名后的长项目名", count: 9), directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: project, to: moved)
        try Data("first\nsecond\nthird".utf8).write(to: moved.appending(path: "a.swift"))
        let nested = moved.appending(path: "Tests")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data("new".utf8).write(to: nested.appending(path: "a.swift"))
        let menuScreen = try XCTUnwrap(NSScreen.screens.first { $0 != panel.screen } ?? panel.screen)
        panel = try await open(2, on: menuScreen)
        XCTAssertEqual(pickerCalls, 1)
        XCTAssertEqual(locations.items[2].title, moved.lastPathComponent)
        XCTAssertEqual(locations.items[2].representedObject as? UUID, savedID)
        let content = try XCTUnwrap(panel.contentView)
        XCTAssertNotNil(view(content) { (t: NSTextField) in t.stringValue == "1" })
        XCTAssertNotNil(view(content) { (t: NSTextField) in t.stringValue == "已选行数" })
        XCTAssertEqual(LineCountFavorites(file: store).entries.first?.excludedPaths, ["a.swift"])
        try control("目录详情", in: panel).performClick(nil)
        // A failed autosave keeps the visible selection and can be retried without changing it.
        let original = try Data(contentsOf: store)
        try Data("invalid".utf8).write(to: store)
        try control("全选", in: panel).performClick(nil)
        XCTAssertNotNil(view(content) { (t: NSTextField) in t.stringValue == "4" })
        let retry = try control("重试", in: panel)
        XCTAssertFalse(retry.isHidden)
        XCTAssertEqual(try Data(contentsOf: store), Data("invalid".utf8))
        try original.write(to: store)
        retry.performClick(nil)
        XCTAssertTrue(retry.isHidden)
        XCTAssertNil(LineCountFavorites(file: store).entries.first?.excludedPaths)
        try control("取消全选", in: panel).performClick(nil)
        XCTAssertEqual(LineCountFavorites(file: store).entries.first?.excludedPaths, ["Tests/a.swift", "a.swift"])

        content.layoutSubtreeIfNeeded()
        let longName = try XCTUnwrap(view(content) { (t: NSPopUpButton) in t.item(at: 0)?.title == moved.lastPathComponent })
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
        XCTAssertNotNil(view(try XCTUnwrap(panel.contentView)) { (t: NSTextField) in t.stringValue == "0" })
        XCTAssertEqual(locations.items.map(\.title).last, selection.lastPathComponent)
        XCTAssertEqual(locations.numberOfItems, 3)
        XCTAssertEqual(LineCountFavorites(file: store).entries.map(\.id), [savedID])

        let removed = selection.appending(path: "a.swift")
        try FileManager.default.removeItem(at: removed)
        panel = try await open(2)
        XCTAssertEqual(LineCountFavorites(file: store).entries.first?.excludedPaths, ["Tests/a.swift"])
        try Data("replacement".utf8).write(to: removed)
        panel = try await open(2)
        XCTAssertNotNil(view(try XCTUnwrap(panel.contentView)) { (t: NSTextField) in t.stringValue == "1" })

        try FileManager.default.removeItem(at: selection)
        panel = try await open(2, on: menuScreen)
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
        let tools = FileToolsMenu(favoritesFile: store, select: { _, _, _, _ in target })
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
