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
    private func git(_ root: URL, _ arguments: String..., input: String? = nil, date: String? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=Trend Test", "-c", "user.email=trend@example.invalid",
                             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments
        if let date {
            var environment = ProcessInfo.processInfo.environment
            environment["GIT_COMMITTER_DATE"] = date
            environment["GIT_AUTHOR_DATE"] = date
            process.environment = environment
        }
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
        XCTAssertEqual(main.points.map(\.edits?.added), [0, 3, 0, 5])
        XCTAssertEqual(main.points.map(\.edits?.removed), [0, 0, 3, 0])
        XCTAssertEqual(main.points[1].subject, "Merge feature")
        XCTAssertEqual(main.points[1].author, "Trend Test")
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

    func testSeparateEditsIncludeReplacementsRenamesAndNonGitTextFormats() throws {
        let root = try temporaryDirectory()
        try git(root, "init", "-q", "-b", "main")
        try write("a\nb\nc\n", to: "before.swift", in: root)
        try write("left\rkeep\rright", to: "mac.txt", in: root)
        func wide(_ text: String) throws {
            try (Data([0xff, 0xfe]) + XCTUnwrap(text.data(using: .utf16LittleEndian))).write(to: root.appending(path: "wide.txt"))
        }
        try wide("one\ntwo")
        try write("// @generated\none", to: "generated.swift", in: root)
        try git(root, "add", "-A")
        try git(root, "commit", "-qm", "Root")
        try git(root, "mv", "before.swift", "new\tname.swift")
        try git(root, "commit", "-qm", "Rename")
        try write("a\nB\nc\n", to: "new\tname.swift", in: root)
        try write("LEFT\rkeep\rRIGHT", to: "mac.txt", in: root)
        try wide("one\nTWO")
        try write("// @generated\nnew\ncontent", to: "generated.swift", in: root)
        try git(root, "commit", "-qam", "Replace")
        let points = try XCTUnwrap(currentTrend(in: root)).points
        XCTAssertEqual(points.map(\.edits?.added), [4, 0, 8])
        XCTAssertEqual(points.map(\.edits?.removed), [4, 0, 0])
        XCTAssertEqual(points.map(\.lines), [8, 8, 8])
    }

    func testWebCommitRoutesAndLocalRemoteSelection() throws {
        for (remote, page) in [
            ("ssh://git@ssh.github.com:443/team/app.git", "https://github.com/team/app/commit/"),
            ("git@gitlab.com:team/sub/app.git", "https://gitlab.com/team/sub/app/-/commit/"),
            ("https://test@bitbucket.org/team/app.git/", "https://bitbucket.org/team/app/commits/"),
            ("https://gitee.com/team/app.git", "https://gitee.com/team/app/commit/")
        ] {
            XCTAssertEqual(GitCommitLinks(remote: remote)?.url(for: "abc").absoluteString, page + "abc")
        }
        for remote in ["git@example.org:team/app.git", "/local/repo.git", "https://github.com/app.git"] {
            XCTAssertNil(GitCommitLinks(remote: remote))
        }
        let root = try temporaryDirectory()
        try git(root, "init", "-q", "-b", "main")
        try git(root, "commit", "--allow-empty", "-qm", "First")
        func host() throws -> String? { try currentTrend(in: root)?.commitLinks?.url(for: "abc").host }
        XCTAssertNil(try host())
        try git(root, "remote", "add", "mirror", "git@gitee.com:team/app.git")
        XCTAssertEqual(try host(), "gitee.com")
        try git(root, "remote", "add", "second", "git@gitlab.com:team/app.git")
        XCTAssertNil(try host())
        try git(root, "remote", "add", "origin", "https://github.com/team/app.git")
        XCTAssertEqual(try host(), "github.com")
        try git(root, "config", "branch.main.remote", "second")
        XCTAssertEqual(try host(), "gitlab.com")
    }

    @MainActor
    func testNetChangeColorsAndUnlinkedLocalDetail() throws {
        let edits: [GitLineTrend.Edits?] = [.init(added: 2, removed: 0), .init(added: 0, removed: 2),
                                            .init(added: 1, removed: 1), nil]
        let points = edits.map { GitLineTrend.Point(id: "abc123def", author: "测试", subject: "abc123de 🔧",
                                                    date: Date(timeIntervalSince1970: 0), lines: 3, edits: $0) }
        let timeline = try XCTUnwrap(TrendTimeline(branch: "main", newestFirst: points))
        let history = CommitHistoryView(frame: .zero)
        history.show(timeline, window: timeline.window(0...0), initial: true)
        let table = try XCTUnwrap(view(history) { (_: NSTableView) in true })
        let incomplete = try XCTUnwrap(history.tableView(table, viewFor: nil, row: 0))
        XCTAssertEqual(incomplete.subviews.compactMap { ($0 as? NSTextField)?.stringValue }.suffix(3), ["—", "—", "—"])
        XCTAssertNotNil(incomplete.toolTip)
        let column = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "delta" })
        let colors: [NSColor] = [.systemGreen, .systemRed, .secondaryLabelColor, .secondaryLabelColor]
        for (index, color) in colors.enumerated() {
            let cell = history.tableView(table, viewFor: column, row: index + 1) as? NSTableCellView
            XCTAssertEqual(cell?.textField?.textColor, color)
        }
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let detail = try XCTUnwrap(view(history) { (text: NSTextView) in text.string.contains("abc123de") })
        let storage = try XCTUnwrap(detail.textStorage)
        let idRange = (detail.string as NSString).range(of: "abc123de", options: .backwards)
        XCTAssertTrue(detail.isSelectable)
        XCTAssertNil(storage.attribute(.link, at: idRange.location, effectiveRange: nil))
        history.commitLinks = GitCommitLinks(remote: "git@github.com:team/app.git")
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        XCTAssertNil(storage.attribute(.link, at: 0, effectiveRange: nil))
        XCTAssertEqual((storage.attribute(.link, at: idRange.location, effectiveRange: nil) as? URL)?.lastPathComponent, "abc123def")
    }

    @MainActor
    func testFittedAxisIncludesCarriedValueAndOnlyExpandsDuringDrag() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = Date(timeIntervalSince1970: 12 * 3600)
        let points = [80_000, 90_000, 113_000, 113_000].enumerated().map { index, lines in
            GitLineTrend.Point(id: String(index), author: "", subject: "",
                               date: start.addingTimeInterval(Double(index * 2 * 86400)), lines: lines, edits: nil)
        }
        let timeline = try XCTUnwrap(TrendTimeline(branch: "main", newestFirst: points.reversed(), calendar: calendar))
        let plot = LineTrendView()
        func show(_ days: ClosedRange<Int>, dragging: Bool = false) {
            plot.show(timeline, window: timeline.window(days), fullHistory: days == 0...6, dragging: dragging)
        }
        show(0...6)
        XCTAssertEqual(plot.lineRange, 0...118_650)
        show(2...2, dragging: true)
        XCTAssertEqual(plot.lineRange, 0...118_650)
        show(2...2)
        XCTAssertEqual(plot.lineRange, 79_500...90_500)
        show(4...4, dragging: true)
        XCTAssertEqual(plot.lineRange, 79_500...114_150)
        show(4...4)
        XCTAssertEqual(plot.lineRange, 88_850...114_150)
        show(5...5)
        XCTAssertEqual(plot.lineRange, 111_870...114_130)
    }

    func testDateWindowUsesLocalCalendarAcrossDSTAndKeepsSameTimeCommits() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 14)))
        let end = try XCTUnwrap(calendar.date(byAdding: .day, value: 3, to: start))
        let dates = [end, end, start]
        let points = dates.enumerated().map { index, date in
            GitLineTrend.Point(id: String(index), author: "", subject: "", date: date, lines: index + 1, edits: nil)
        }
        let timeline = try XCTUnwrap(TrendTimeline(branch: "main", newestFirst: points, calendar: calendar))
        XCTAssertEqual(timeline.lastDayOffset, 3)
        XCTAssertEqual(timeline.window(1...1).dates.duration, 23 * 3600)
        XCTAssertEqual(timeline.window(1...2).commits, 1..<1)
        XCTAssertTrue(timeline.window(1...2).rows.isEmpty)
        XCTAssertEqual(timeline.window(3...3).commits, 1..<3)
        XCTAssertEqual(timeline.window(3...3).rows.count, 3)
        XCTAssertEqual(timeline.window(0...3).rows.count, 5)
        let skewed = try XCTUnwrap(TrendTimeline(branch: "main", newestFirst: [points[2], points[1], points[0]], calendar: calendar))
        XCTAssertTrue(skewed.hasClockSkew)
        XCTAssertEqual(skewed.points[skewed.window(0...0).commits].map(\.id), ["2"])
        XCTAssertEqual(skewed.points[skewed.window(3...3).commits].map(\.id), ["0", "1"])
    }

    @MainActor
    func testDateDragFiltersChartAndGroupedRecordsWithoutResizingWindow() async throws {
        let root = try temporaryDirectory()
        try git(root, "init", "-q", "-b", "main")
        let dates = ["2025-12-28", "2025-12-29", "2025-12-31", "2026-01-01", "2026-01-01",
                     "2026-01-04", "2026-01-04", "2026-01-07", "2026-01-07", "2026-01-07"]
        for (index, day) in dates.enumerated() {
            try write((0...index).map { "line \($0)\n" }.joined(), to: "app.swift", in: root)
            try git(root, "add", "-A")
            try git(root, "commit", "-qm", "调整结果窗口 \(index)", date: "\(day)T12:\(10 + index):00+0800")
        }
        try git(root, "branch", "earlier", "HEAD~7")
        try git(root, "remote", "add", "origin", "git@gitlab.com:example/team/app.git")
        let panel = FileToolResultPanel(FileTool.count.run(at: root), isFavorite: false, screen: .main,
                                        excludedPaths: [], saveSelection: { _ in }, toggleFavorite: { true }, reselect: {})
        panel.center()
        panel.orderFront(nil)
        defer { panel.close() }
        panel.loadTrend(in: root)
        let content = try XCTUnwrap(panel.contentView)
        try await waitUntil(timeout: .seconds(15)) {
            self.view(content) { (label: NSTextField) in label.stringValue == "选中时段 10 次" } != nil
        }
        content.layoutSubtreeIfNeeded()
        let control = try XCTUnwrap(view(content) { (_: TrendDateRangeControl) in true })
        let plot = try XCTUnwrap(view(content) { (_: LineTrendView) in true })
        let history = try XCTUnwrap(view(content) { (_: CommitHistoryView) in true })
        let table = try XCTUnwrap(view(history) { (_: NSTableView) in true })
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let height = panel.frame.height
        XCTAssertEqual(table.numberOfRows, 16)
        let dayCell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let dayFields = dayCell.subviews.compactMap { $0 as? NSTextField }
        XCTAssertTrue(dayFields.first?.stringValue.contains("3 次提交") == true)
        XCTAssertEqual(dayFields.dropFirst().map(\.stringValue), ["+3", "0", "+3"])
        for (column, field) in zip(2...4, dayFields.dropFirst()) {
            let commit = try XCTUnwrap(table.view(atColumn: column, row: 1, makeIfNecessary: true) as? NSTableCellView)
            let number = try XCTUnwrap(commit.textField)
            XCTAssertEqual(field.convert(field.bounds, to: table).maxX, number.convert(number.bounds, to: table).maxX, accuracy: 1)
        }
        XCTAssertEqual(plot.frame.height, 180, accuracy: 1)
        XCTAssertEqual(control.frame.minY, plot.frame.maxY, accuracy: 1)
        XCTAssertGreaterThanOrEqual(table.visibleRect.maxY + 1, table.rect(ofRow: 9).maxY) // 7 commits and 3 headings.
        XCTAssertLessThan(table.visibleRect.maxY, table.rect(ofRow: 11).maxY)
        XCTAssertGreaterThanOrEqual(history.convert(history.bounds, to: content).minY, 0)
        XCTAssertLessThanOrEqual(panel.frame.height, try XCTUnwrap(panel.screen).visibleFrame.height + 1)

        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let selectedDetail = try XCTUnwrap(view(history) { (detail: NSTextView) in detail.string.contains("调整结果窗口 9") })
        XCTAssertTrue(selectedDetail.string.contains("Trend Test"))
        XCTAssertTrue(selectedDetail.string.contains("10 行"))
        let storage = try XCTUnwrap(selectedDetail.textStorage)
        var links: [URL] = []
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let url = value as? URL else { return }
            links.append(url)
            XCTAssertEqual((storage.string as NSString).substring(with: range), String(url.lastPathComponent.prefix(8)))
        }
        let link = try XCTUnwrap(links.first)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(link.absoluteString, "https://gitlab.com/example/team/app/-/commit/" + link.lastPathComponent)
        XCTAssertEqual(link.lastPathComponent.count, 40)
        table.deselectAll(nil)
        content.layoutSubtreeIfNeeded()

        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            let point = control.convert(NSPoint(x: x, y: control.bounds.midY), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let lowerX = try XCTUnwrap(control.subviews.first).frame.midX
        let step = (control.bounds.width - 38) / 11
        control.mouseDown(with: try mouse(.leftMouseDown, lowerX))
        control.mouseDragged(with: try mouse(.leftMouseDragged, lowerX + 7 * step))
        XCTAssertEqual(plot.lineRange, 0...11)
        control.mouseUp(with: try mouse(.leftMouseUp, lowerX + 7 * step))
        XCTAssertEqual(plot.lineRange, 4...11)
        XCTAssertEqual(control.selection, 7...10)
        XCTAssertEqual(table.numberOfRows, 7)
        XCTAssertEqual(panel.frame.height, height)
        XCTAssertTrue((plot.accessibilityLabel() ?? "").contains("5 次提交"))
        control.select(0...0)
        XCTAssertEqual(plot.lineRange, 0...2)
        control.select(5...6)
        XCTAssertEqual(table.numberOfRows, 0)
        XCTAssertNotNil(view(history) { (label: NSTextField) in label.stringValue == "所选日期没有提交" && !label.isHidden })
        XCTAssertTrue((plot.accessibilityHelp() ?? "").contains("5 行"))
        control.layoutSubtreeIfNeeded()
        let middle = (control.subviews[0].frame.maxX + control.subviews[1].frame.minX) / 2
        control.mouseDown(with: try mouse(.leftMouseDown, middle))
        control.mouseDragged(with: try mouse(.leftMouseDragged, middle + 3 * step))
        control.mouseUp(with: try mouse(.leftMouseUp, middle + 3 * step))
        XCTAssertEqual(control.selection, 8...9)
        XCTAssertTrue(control.subviews[1].accessibilityPerformIncrement())
        XCTAssertEqual(control.selection, 8...10)

        try XCTUnwrap(view(content) { (b: NSButton) in b.title == "全部日期" }).performClick(nil)
        XCTAssertEqual(control.selection, 0...10)
        table.scrollRowToVisible(15)
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)
        let previousHeight = scroll.frame.height
        panel.setContentSize(NSSize(width: content.bounds.width, height: content.bounds.height + 45))
        content.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(scroll.frame.height, previousHeight)
        control.select(5...6)
        let branch = try XCTUnwrap(view(content) { (menu: NSPopUpButton) in menu.item(at: 0)?.title == "main" })
        try XCTUnwrap(branch.menu).performActionForItem(at: branch.indexOfItem(withRepresentedObject: "earlier"))
        try await waitUntil { branch.item(at: 0)?.title == "earlier" }
        XCTAssertEqual(control.selection, 0...3)
        XCTAssertEqual(table.numberOfRows, 6)

        // Exercise the same overflow layout used when a screen's visible area
        // is shorter than the graph, both lists and the result summary together.
        let outer = try XCTUnwrap(content.subviews.compactMap { $0 as? NSScrollView }.first)
        panel.contentMinSize.height = 300
        panel.setContentSize(NSSize(width: content.bounds.width, height: 300))
        content.layoutSubtreeIfNeeded()
        let document = try XCTUnwrap(outer.documentView)
        try await waitUntil { outer.contentView.bounds.height <= 301 }
        XCTAssertGreaterThan(document.frame.height, outer.contentView.bounds.height)
        document.scrollToVisible(history.convert(history.bounds, to: document))
        XCTAssertGreaterThan(outer.contentView.bounds.minY, 0)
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
        let nextContent = try XCTUnwrap(next.contentView)
        try await waitUntil { self.view(nextContent) { (l: NSTextField) in l.stringValue == "· 共 1 次提交" } != nil }
        try XCTUnwrap(view(nextContent) { (b: NSButton) in b.title == "目录详情" }).performClick(nil)
        try git(root, "switch", "-q", "review")
        try write("four\nfive", to: "docs/new.md", in: root)
        try git(root, "add", "docs/new.md")
        try git(root, "commit", "-qm", "New file")
        let refresh = try XCTUnwrap(next.titlebarAccessoryViewControllers.compactMap {
            view($0.view) { (b: NSButton) in b.accessibilityLabel() == "刷新统计" }
        }.first)
        refresh.performClick(nil)
        XCTAssertFalse(refresh.isEnabled)
        try await waitUntil { menu.items[0].isEnabled && !next.isVisible }
        let updated = try XCTUnwrap(app.windows.compactMap { $0 as? FileToolResultPanel }.first(where: \.isVisible))
        defer { updated.close() }
        let updatedContent = try XCTUnwrap(updated.contentView)
        try await waitUntil { self.view(updatedContent) { (l: NSTextField) in l.stringValue == "选中时段 4 次" } != nil }
        XCTAssertNotNil(view(updatedContent) { (b: NSPopUpButton) in b.item(at: 0)?.title == "review" })
        XCTAssertEqual(updated.excludedPaths, ["notes.md"])
        XCTAssertNotNil(view(updatedContent) { (b: NSButton) in b.title == "目录详情" && b.state == .on })
        XCTAssertNotNil(view(updatedContent) { (l: NSTextField) in l.stringValue == "2" })
    }
}
