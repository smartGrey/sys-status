import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import StatusBarCore

final class LocalUpdateTests: XCTestCase {
    func testPackageActionsCompareSignedContentAndNumericBuild() {
        let current = LocalUpdatePackage(build: "13", hash: Data([1]))
        XCTAssertEqual(current.action(comparedTo: current), .alreadyInstalled)
        XCTAssertEqual(LocalUpdatePackage(build: "13", hash: Data([2])).action(comparedTo: current), .install)
        XCTAssertEqual(LocalUpdatePackage(build: "100", hash: Data([3])).action(comparedTo: current), .install)
        XCTAssertEqual(LocalUpdatePackage(build: "9", hash: Data([4])).action(comparedTo: current), .confirmDowngrade)
    }

    @MainActor func testRecentMenuReadsTheLatestFiveAbsolutePaths() throws {
        let folder = try temporaryDirectory()
        let history = RecentUpdatePackages(file: folder.appending(path: "recent.json"))
        let menu = LocalUpdateMenu(historyFile: history.file)
        let choices = try XCTUnwrap(menu.item.submenu)
        let choose = try XCTUnwrap(choices.items.first)
        XCTAssertEqual(choices.items.map(\.title), ["选择安装包"])
        let sources = (0..<6).map { folder.appending(path: "\($0)/打包/测试.app", directoryHint: .isDirectory) }
        for source in sources { try history.remember(source) }
        try history.remember(sources[2])
        let order = [2, 5, 4, 3, 1]
        menu.menuNeedsUpdate(choices)
        XCTAssertTrue(choices.items.first === choose)
        let visibleItems = choices.items
        menu.menuNeedsUpdate(choices)
        XCTAssertTrue(choices.items.elementsEqual(visibleItems, by: { $0 === $1 }))
        XCTAssertEqual(choices.items.dropFirst(2).map(\.title), order.map { sources[$0].path })
        XCTAssertEqual(choices.items.dropFirst(2).map(\.toolTip), order.map { sources[$0].path })
        XCTAssertEqual(choices.items.dropFirst(2).compactMap { ($0.representedObject as? URL)?.path },
                       order.map { sources[$0].path })
        XCTAssertTrue(choices.items[1].isSeparatorItem)
        XCTAssertFalse(choices.showsStateColumn)
        XCTAssertEqual(RecentUpdatePackages(file: history.file).paths, order.map { sources[$0].path })
    }

    @MainActor func testSubmenuClicksOpenAndRetrieveAppPicker() async throws {
        let app = NSApplication.shared
        let folder = try temporaryDirectory()
        let history = RecentUpdatePackages(file: folder.appending(path: "recent.json"))
        let source = folder.appending(path: "已移走.app", directoryHint: .isDirectory)
        try history.remember(source)
        let menu = LocalUpdateMenu(historyFile: history.file)
        let commands = NSMenu()
        commands.addItem(menu.item)
        let panel = StatusCommandPanel(menu: commands)
        panel.dismiss = { [weak panel] in panel?.hide() }
        defer { panel.hide() }
        let screen = try XCTUnwrap(NSScreen.main)
        let area = screen.visibleFrame
        let anchor = NSRect(x: area.maxX - 40, y: area.maxY, width: 40, height: 20)

        func openSubmenu() throws -> NSView {
            panel.present(under: anchor, on: screen)
            let parent = try XCTUnwrap(view(try XCTUnwrap(panel.contentView)) { (row: NSButton) in row.title == menu.item.title })
            let hover = parent.convert(NSPoint(x: parent.bounds.midX, y: parent.bounds.midY), to: nil)
            panel.trackPointer(at: panel.convertPoint(toScreen: hover))
            return try XCTUnwrap(panel.childWindows?.first(where: \.isVisible)?.contentView)
        }
        _ = try openSubmenu()
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\u{f701}",
            charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125))
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        panel.keyDown(with: down)
        panel.keyDown(with: enter)
        XCTAssertFalse(panel.isVisible)
        try await waitUntil(timeout: .seconds(5)) { app.windows.contains { $0 is NSOpenPanel && $0.isVisible } }
        let picker = try XCTUnwrap(app.windows.first { $0 is NSOpenPanel && $0.isVisible } as? NSOpenPanel)
        defer { if picker.isVisible { picker.cancel(nil) } }
        XCTAssertEqual(picker.title, "从本地安装包升级")
        XCTAssertEqual(picker.allowedContentTypes, [.applicationBundle])
        XCTAssertTrue(picker.canChooseFiles)
        XCTAssertFalse(picker.canChooseDirectories)
        XCTAssertFalse(picker.treatsFilePackagesAsDirectories)
        XCTAssertFalse(picker.hidesOnDeactivate)
        XCTAssertTrue(menu.item.isEnabled)
        let shownLevel = picker.level
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        XCTAssertTrue(picker.isVisible)
        XCTAssertEqual(picker.level, shownLevel)

        // Follow the same command again after the picker has been moved aside.
        picker.setFrameOrigin(NSPoint(x: picker.frame.minX + 20, y: picker.frame.minY))
        let moved = picker.frame.origin
        let choices = try openSubmenu()
        let choose = try XCTUnwrap(view(choices) { (button: NSButton) in button.title == "选择安装包" })
        choose.performClick(nil)
        XCTAssertFalse(panel.isVisible)
        try await waitUntil { picker.frame.origin != moved }
        XCTAssertEqual(app.windows.filter { $0 is NSOpenPanel && $0.isVisible }, [picker])

        picker.cancel(nil)
        try await waitUntil { !picker.isVisible && menu.item.isEnabled }
        XCTAssertEqual(history.paths, [source.standardizedFileURL.path])
    }

    @MainActor func testLongRecentPathCanUseMoreThanTheDefaultMenuWidth() throws {
        _ = NSApplication.shared
        let folder = try temporaryDirectory()
        let history = RecentUpdatePackages(file: folder.appending(path: "recent.json"))
        let package = folder.appending(path: String(repeating: "versioned-build-directory/", count: 10) + "测试.app")
        try history.remember(package)
        let updates = LocalUpdateMenu(historyFile: history.file)
        let commands = NSMenu()
        commands.addItem(updates.item)
        let panel = StatusCommandPanel(menu: commands)
        defer { panel.hide() }
        let screen = try XCTUnwrap(NSScreen.main)
        let area = screen.visibleFrame
        panel.present(under: NSRect(x: area.maxX - 40, y: area.maxY, width: 40, height: 20), on: screen)
        let parent = try XCTUnwrap(view(try XCTUnwrap(panel.contentView)) { (button: NSButton) in
            button.title == updates.item.title
        })
        XCTAssertTrue(parent.accessibilityPerformPress())
        let child = try XCTUnwrap(panel.childWindows?.first(where: \.isVisible))
        XCTAssertTrue(area.contains(child.frame))
        if panel.frame.minX - area.minX > 400 {
            XCTAssertGreaterThan(child.frame.width, 400)
        }
        let row = try XCTUnwrap(view(try XCTUnwrap(child.contentView)) { (button: NSButton) in button.title == package.path })
        XCTAssertEqual(row.toolTip, package.path)
    }

    func testLocalUpdateLaunchArgumentsAreExplicitAndBoundToWorkspace() {
        let workspace = UpdateWorkspace(destination: URL(fileURLWithPath: "/Applications/Test.app"), id: UUID())
        let arguments = ["Test"] + workspace.launchArguments
        XCTAssertEqual(UpdateWorkspace.launchedUpdate(in: arguments), workspace.id)
        XCTAssertNil(UpdateWorkspace.launchedUpdate(in: Array(arguments.dropLast())))
        XCTAssertNil(UpdateWorkspace.launchedUpdate(in: ["Test", workspace.id.uuidString]))
        XCTAssertNil(UpdateWorkspace.launchedUpdate(in: Array(arguments.dropLast()) + ["bad"]))
    }

    @MainActor func testInstallOpensNewBundleAtOriginalPathAndCleansStaging() async throws {
        let workspace = try makeWorkspace()
        try await workspace.install { url in
            XCTAssertEqual(url, workspace.destination)
            XCTAssertEqual(try self.marker(url), "new")
            XCTAssertEqual(try self.marker(workspace.staged), "old")
        }
        XCTAssertEqual(try marker(workspace.destination), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.directory.path))
    }

    @MainActor func testFailedLaunchRestoresAndReopensOldBundle() async throws {
        let workspace = try makeWorkspace()
        var versions: [String] = []
        do {
            try await workspace.install { url in
                XCTAssertEqual(url, workspace.destination)
                versions.append(try self.marker(url))
                if versions.count == 1 { throw CocoaError(.executableNotLoadable) }
            }
            XCTFail("Expected a launch failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已重新打开原版本"))
        }
        XCTAssertEqual(versions, ["new", "old"])
        XCTAssertEqual(try marker(workspace.destination), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.directory.path))
    }

    @MainActor func testFailedExchangeLeavesOriginalInPlaceAndReopensIt() async throws {
        let workspace = try makeWorkspace()
        try FileManager.default.removeItem(at: workspace.staged)
        var launches = 0
        do {
            try await workspace.install { url in
                launches += 1
                XCTAssertEqual(try self.marker(url), "old")
            }
            XCTFail("Expected an exchange failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已重新打开原版本"))
        }
        XCTAssertEqual(launches, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.directory.path))
    }

    private func makeWorkspace() throws -> UpdateWorkspace {
        let destination = try temporaryDirectory().appending(path: "测试.app", directoryHint: .isDirectory)
        let workspace = UpdateWorkspace(destination: destination, id: UUID())
        for (url, version) in [(destination, "old"), (workspace.staged, "new")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(version.utf8).write(to: url.appending(path: "marker"))
        }
        return workspace
    }

    private func marker(_ url: URL) throws -> String {
        try String(contentsOf: url.appending(path: "marker"), encoding: .utf8)
    }
}
