@testable import StatusBarCore
import AppKit
import XCTest

@MainActor
private final class OpenedResultMenu: NSObject, NSMenuDelegate {
    private(set) var firstVisibleTitle: String?
    private weak var openedMenu: NSMenu?

    func menuWillOpen(_ menu: NSMenu) {
        firstVisibleTitle = menu.items.first { !$0.isHidden && !$0.isSeparatorItem }?.title
        openedMenu = menu
        RunLoop.main.perform(inModes: [.eventTracking]) { [weak self] in
            MainActor.assumeIsolated { self?.openedMenu?.cancelTrackingWithoutAnimation() }
        }
    }
}

final class GitLineTrendTests: XCTestCase {
    private func git(_ root: URL, _ arguments: String..., input: String? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=Trend Test", "-c", "user.email=trend@example.invalid",
                             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments
        process.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        if input != nil { process.standardInput = pipe }
        try process.run()
        if let input {
            try pipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try pipe.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
    }

    private func write(_ text: String, to path: String, in root: URL) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func currentTrend(in root: URL) throws -> GitLineTrend? {
        let repository = try GitLineTrend.inspect(root)
        guard let branch = repository.checkedOut else { return nil }
        return try GitLineTrend.load(in: repository, branch: branch)
    }

    @MainActor
    private func verifyRightClickOpens(_ button: NSPopUpButton, firstTitle: String) throws {
        let menu = try XCTUnwrap(button.menu)
        let before = menu.delegate
        let delegate = OpenedResultMenu()
        menu.delegate = delegate
        defer { menu.delegate = before }
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown,
                                                     location: button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil),
                                                     modifierFlags: [], timestamp: 0, windowNumber: button.window?.windowNumber ?? 0,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        button.rightMouseDown(with: event)
        XCTAssertEqual(delegate.firstVisibleTitle, firstTitle)
    }

    func testFirstParentTrendMatchesSnapshotsAcrossMergeRenameAndBranchSwitch() throws {
        let root = try temporaryDirectory()
        try git(root, "init", "-q", "-b", "main")
        XCTAssertNil(try currentTrend(in: root))
        try write("one\ntwo\n", to: "app.swift", in: root)
        try write("one\ntwo\nthree", to: "scripts/工具\n旧名", in: root)
        try write("// @generated\none\ntwo", to: "generated.swift", in: root)
        try git(root, "add", "-A")
        try git(root, "commit", "-qm", "Root")
        let base = try ProjectLineCount.count(root).lines
        XCTAssertEqual(base, 5)

        try git(root, "switch", "-qc", "feature/reporting")
        try write("a", to: "feature.swift", in: root)
        try git(root, "add", "-A")
        try git(root, "commit", "-qm", "Feature begins")
        let featureInitial = try ProjectLineCount.count(root).lines
        try write("a\nb\nc", to: "feature.swift", in: root)
        try git(root, "commit", "-qam", "Feature ready")
        let featureFinal = try ProjectLineCount.count(root).lines
        let feature = try XCTUnwrap(currentTrend(in: root))
        XCTAssertEqual(feature.branch, "feature/reporting")
        XCTAssertEqual(feature.points.map(\.lines), [featureFinal, featureInitial, base])

        try git(root, "switch", "-q", "main")
        try git(root, "mv", "scripts/工具\n旧名", "other.unknown")
        try git(root, "commit", "-qm", "Move script data out of scripts")
        let beforeMerge = try ProjectLineCount.count(root).lines
        try git(root, "merge", "-q", "--no-ff", "-m", "Merge feature", "feature/reporting")
        let merged = try ProjectLineCount.count(root).lines
        try git(root, "commit", "-qm", "No content changes", "--allow-empty")
        try write("uncommitted", to: "untracked.swift", in: root)

        let main = try XCTUnwrap(currentTrend(in: root))
        XCTAssertEqual(main.branch, "main")
        XCTAssertEqual(main.points.map(\.lines), [merged, merged, beforeMerge, base])
        XCTAssertEqual(main.points.map(\.delta), [0, merged - beforeMerge, beforeMerge - base, base])
        XCTAssertEqual(main.commitCount, 4)
        XCTAssertFalse(main.isIncomplete)
        XCTAssertEqual(try ProjectLineCount.count(root).lines, merged + 1)
        XCTAssertEqual(try ProjectLineCount.count(root).repositoryRoot?.path, root.path)
        XCTAssertNil(try ProjectLineCount.count(root.appending(path: "app.swift")).repositoryRoot)

        let clone = try temporaryDirectory()
        try git(clone, "clone", "-q", "--depth=2", root.absoluteURL.absoluteString, ".")
        let shallow = try XCTUnwrap(currentTrend(in: clone))
        XCTAssertEqual(shallow.points.map(\.lines), [merged, merged])
        XCTAssertEqual(shallow.points.map(\.delta), [0, nil])
        XCTAssertTrue(shallow.isIncomplete)
        XCTAssertTrue(shallow.isShallow)
        XCTAssertEqual(shallow.commitCount, 2)
    }

    func testTrendLoadsAllCommitsAcrossBatchBoundaries() throws {
        let root = try temporaryDirectory()
        try git(root, "init", "-q", "-b", "main")
        try write("root\n", to: "app.swift", in: root)
        try git(root, "add", "-A")
        try git(root, "commit", "-qm", "Root")
        let updates = (1...101).map { index in
            let parent = index == 1 ? "from refs/heads/main^0\n" : ""
            return "commit refs/heads/main\ncommitter Trend Test <trend@example.invalid> \(1_800_000_000 + index) +0000\ndata 1\nx\n\(parent)\n"
        }.joined()
        try git(root, "fast-import", "--quiet", input: updates)
        let trend = try XCTUnwrap(currentTrend(in: root))
        XCTAssertEqual(trend.branch, "main")
        XCTAssertEqual(trend.points.map(\.lines), Array(repeating: 1, count: 102))
        XCTAssertEqual(trend.commitCount, 102)
        XCTAssertEqual(trend.points.last?.delta, 1)
    }

    @MainActor
    func testFavoriteSubdirectoryUsesNearestRepositoryTrendAndKeepsDirectoryDetails() async throws {
        let app = NSApplication.shared
        let parent = try temporaryDirectory()
        try git(parent, "init", "-q", "-b", "outer")
        let root = parent.appending(path: "inner", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try git(root, "init", "-q", "-b", "feature/reporting-with-a-long-branch-name")
        try write("a\nb\nc", to: "src/a.swift", in: root)
        try write("one", to: "docs/notes.md", in: root)
        try git(root, "add", "-A")
        try git(root, "commit", "-qm", "Root")
        try git(root, "switch", "-qc", "review")
        try write("one\ntwo\nthree", to: "docs/notes.md", in: root)
        try git(root, "commit", "-qam", "More notes")
        try git(root, "commit", "-qm", "Same line count", "--allow-empty")
        try git(root, "update-ref", "refs/remotes/origin/remote-only", "HEAD")
        try git(root, "switch", "-q", "feature/reporting-with-a-long-branch-name")
        let selected = root.appending(path: "src", directoryHint: .isDirectory)
        let store = parent.appending(path: "favorites.json")
        var favorites = LineCountFavorites(file: store)
        try favorites.store(LineCountFavorite(url: selected))
        var docs = try LineCountFavorite(url: root.appending(path: "docs", directoryHint: .isDirectory))
        docs.setExclusions(["notes.md"])
        try favorites.store(docs)
        let tools = FileToolsMenu(favoritesFile: store)
        let menu = NSMenu()
        menu.autoenablesItems = false
        tools.add(to: menu)
        let locations = try XCTUnwrap(menu.items.first?.submenu)
        let itemIndex = try XCTUnwrap(locations.items.firstIndex(where: { $0.title == "src" }))
        locations.performActionForItem(at: itemIndex)
        try await waitUntil { menu.items[0].isEnabled }
        let panel = try XCTUnwrap(app.windows.compactMap { $0 as? FileToolResultPanel }.first(where: \.isVisible))
        defer { panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        XCTAssertNotNil(view(content) { (label: NSTextField) in label.stringValue == "3" })
        let details = try XCTUnwrap(view(content) { (button: NSButton) in button.title == "目录详情" })
        details.performClick(nil)
        let clear = try XCTUnwrap(view(content) { (button: NSButton) in button.title == "取消全选" })
        clear.performClick(nil)
        try await waitUntil {
            self.view(content) { (label: NSTextField) in label.stringValue == "· 共 1 次提交" && !label.isHidden } != nil
        }
        content.layoutSubtreeIfNeeded()
        let note = try XCTUnwrap(view(content) { (label: NSTextField) in label.stringValue.hasPrefix("统计代码、脚本") })
        let plot = try XCTUnwrap(view(content) { (_: LineTrendView) in true })
        XCTAssertNotNil(view(content) { (label: NSTextField) in label.stringValue == "inner" })
        let checkedOut = "feature/reporting-with-a-long-branch-name"
        let branchMenu = try XCTUnwrap(view(content) { (menu: NSPopUpButton) in menu.item(at: 0)?.title == checkedOut })
        XCTAssertEqual(branchMenu.item(at: 0)?.title, checkedOut)
        XCTAssertEqual(branchMenu.itemArray.dropFirst().compactMap { $0.representedObject as? String }, [checkedOut, "review"])
        try verifyRightClickOpens(branchMenu, firstTitle: "\(checkedOut)（当前检出）")
        XCTAssertLessThan(plot.convert(plot.bounds, to: nil).maxY, note.convert(note.bounds, to: nil).minY)
        XCTAssertGreaterThanOrEqual(plot.convert(plot.bounds, to: content).minY, 0)
        XCTAssertEqual(details.state, .on)
        XCTAssertFalse(clear.isEnabled)
        XCTAssertNil(plot.accessibilityValue())
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                   timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                   characters: right, charactersIgnoringModifiers: right,
                                                   isARepeat: false, keyCode: 124))
        plot.keyDown(with: event)
        XCTAssertTrue((plot.accessibilityValue() as? String)?.contains(" · 4 行 · +4 行") == true)

        let choices = try XCTUnwrap(branchMenu.menu)
        choices.performActionForItem(at: 2)
        choices.performActionForItem(at: 1)
        choices.performActionForItem(at: 2)
        try await waitUntil {
            self.view(content) { (label: NSTextField) in label.stringValue == "· 共 3 次提交" } != nil
        }
        XCTAssertEqual(branchMenu.item(at: 0)?.title, "review")
        XCTAssertEqual(branchMenu.item(at: 2)?.state, .on)
        XCTAssertEqual(try GitLineTrend.inspect(root).checkedOut, checkedOut)
        XCTAssertEqual(details.state, .on)
        XCTAssertFalse(clear.isEnabled)
        plot.keyDown(with: event)
        XCTAssertTrue((plot.accessibilityValue() as? String)?.contains(" · 6 行 · 0 行") == true)
        details.performClick(nil)
        content.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(plot.convert(plot.bounds, to: content).minY, 0)

        let position = panel.frame
        let location = try XCTUnwrap(view(content) { (menu: NSPopUpButton) in menu.item(at: 0)?.title == "src" })
        let favoriteMenu = try XCTUnwrap(location.menu)
        try verifyRightClickOpens(location, firstTitle: "选择统计位置")
        XCTAssertFalse(locations.showsStateColumn)
        XCTAssertFalse(favoriteMenu.showsStateColumn)
        XCTAssertEqual(location.item(at: 1)?.title, locations.item(at: 0)?.title)
        XCTAssertEqual(location.numberOfItems, 4)
        XCTAssertTrue(location.item(at: 2)?.isSeparatorItem == true)
        XCTAssertNotNil(locations.item(withTitle: "src"))
        XCTAssertFalse(favoriteMenu.items.dropFirst().contains { $0.title == "src" || $0.state != .off })
        let docsIndex = location.indexOfItem(withRepresentedObject: docs.id)
        XCTAssertEqual(docsIndex, 3)
        favoriteMenu.performActionForItem(at: docsIndex)
        try await waitUntil { menu.items[0].isEnabled && !panel.isVisible }
        let next = try XCTUnwrap(app.windows.compactMap { $0 as? FileToolResultPanel }.first(where: \.isVisible))
        defer { next.close() }
        XCTAssertEqual(next.excludedPaths, ["notes.md"])
        XCTAssertEqual(next.frame.width, position.width, accuracy: 1)
        XCTAssertEqual(next.frame.minX, position.minX, accuracy: 1)
        XCTAssertEqual(next.frame.maxY, position.maxY, accuracy: 1)
        let locationButton = try XCTUnwrap(view(try XCTUnwrap(next.contentView)) { (_: ResultLocationButton) in true })
        XCTAssertEqual(locationButton.item(at: 0)?.title, "docs")
        XCTAssertEqual(locationButton.item(at: 3)?.title, "src")
        XCTAssertFalse(locationButton.itemArray.dropFirst().contains { $0.title == "docs" || $0.state != .off })
        let absolutePath = try docs.resolve().url.path
        XCTAssertEqual(locationButton.absolutePath, absolutePath)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(locationButton.copyPath(to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), absolutePath)
    }
}
