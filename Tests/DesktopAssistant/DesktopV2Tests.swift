import AppKit
import XCTest

@testable import StatusBarCore

final class DesktopV2Tests: XCTestCase {
    private func folder(_ base: URL, _ name: String) throws -> URL {
        let dir = base.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }
    @discardableResult private func file(_ base: URL, _ name: String) throws -> URL {
        let url = base.appending(path: name)
        try Data("sample".utf8).write(to: url, options: .withoutOverwriting)
        return url
    }
    private func index(_ url: URL) throws -> DesktopIndex {
        try DesktopIndex.read(url, mounts: false, internalDisks: false)
    }

    func testMigrationAndBackupSurviveSecondSave() throws {
        let url = try temporaryDirectory().appending(path: "test.json")
        let raw = """
            {"version":1,"enabled":true,"showHidden":false,"showDisks":true,"internalDisks":false,
             "organization":{"groups":[{"id":"default","name":"默认分组","collapsed":false,"items":["f"]},
             {"id":"volumes","name":"挂载盘","collapsed":false,"items":[]}],"columns":[["default"],["volumes"]],
             "tags":[{"id":"t","name":"标签","color":0}],"labels":{"f":["t"]}}}
            """
        try Data(raw.utf8).write(to: url)
        let store = DesktopStore(url: url)
        var settings = try store.load()
        XCTAssertEqual(settings.version, 3)
        XCTAssertTrue(settings.organization.valid)
        XCTAssertEqual(settings.organization.labels["f"], ["t"])
        XCTAssertEqual(settings.organization.columns.count, 5)
        settings.needsInitialOrder = false
        try store.save(settings)
        try store.save(settings)
        XCTAssertEqual(try store.load(), settings)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("v1.bak")), Data(raw.utf8))
    }

    func testThreeDisplaysPreserveSlotWidthsAndBottomAlignment() {
        var state = DesktopOrganization()
        state.bottom = [DesktopGroup.inbox]
        let heights: [String: CGFloat] = [
            DesktopGroup.inbox: 260.0, DesktopGroup.disks: 140.0, DesktopGroup.search: 60, DesktopGroup.recent: 200,
        ]
        for width: CGFloat in [1654, 1920, 1280] {
            for zoom: CGFloat in [0.8, 1.0, 1.3, 1.8] {
                let box = CGRect(x: 22, y: 22, width: width / zoom - 44, height: 850)
                let (cols, contentWidth) = DesktopLayout.arrange(state, heights: heights, box: box, gap: 16)
                XCTAssertEqual(contentWidth, box.width)
                XCTAssertTrue(cols.allSatisfy { $0.frame.width >= 228 && $0.frame.maxX <= box.maxX + 0.01 })
                XCTAssertEqual(cols.first?.top, box.maxY - 260)
                XCTAssertEqual(Set(cols.flatMap(\.ids)), Set(heights.keys))
                if zoom == 1 { XCTAssertEqual(cols.count, 5) }
            }
        }
        XCTAssertEqual(state.columns.count, 5)
        state.resize(2)
        XCTAssertTrue(state.valid)
        state.resize(8)
        XCTAssertTrue(state.valid)
    }

    func testSectionsKeepNamedEmptyTargetsAndMerge() throws {
        var state = DesktopOrganization()
        state.reconcile(["a", "b", "c"])
        state.edit(DesktopGroup.inbox) {
            $0.split(before: "b", visualOrder: ["a", "b", "c"])
            $0.parts[1].title = "项目 B"
        }
        let p = try XCTUnwrap(state.group(DesktopGroup.inbox)?.parts.last)
        state.reconcile(["a"])
        XCTAssertEqual(state.group(DesktopGroup.inbox)?.parts.count, 2)
        state.put(["x"], in: DesktopGroup.inbox, part: p.id)
        XCTAssertEqual(state.group(DesktopGroup.inbox)?.parts.last?.items, ["x"])
        state.edit(DesktopGroup.inbox) { $0.merge(p.id) }
        XCTAssertEqual(state.group(DesktopGroup.inbox)?.items, ["a", "x"])
        XCTAssertTrue(state.valid)
    }

    @MainActor
    func testReadingAnchorSearchFreezeArrivalAndScreenReuse() throws {
        let base = try temporaryDirectory()
        let root = try folder(base, "Desktop")
        for i in 0..<30 { try file(root, "任务 \(i).txt") }
        let owner = makeTestDesktop(url: base.appending(path: "settings"), root: root)
        owner.setEnabled(true)
        defer { owner.setEnabled(false) }
        owner.apply(try index(root))
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let window = DesktopWindow(owner: owner, screen: screen)
        owner.surface = window
        let board = window.board
        func inbox() throws -> DesktopSection { try XCTUnwrap(board.sections.first { $0.group.id == DesktopGroup.inbox }) }
        XCTAssertTrue(try inbox().atBottom)
        try file(root, "截图.png")
        owner.receive(try index(root))
        XCTAssertTrue(try inbox().atBottom)
        XCTAssertEqual(try inbox().entries.last?.name, "截图.png")
        board.touch(DesktopGroup.inbox)
        board.scrollTo(try inbox(), value: 27)
        board.reload()
        let current = try inbox().entries[0].id
        try file(root, "新增.txt")
        owner.receive(try index(root))
        XCTAssertEqual(board.arrivals, 1)
        XCTAssertEqual(try inbox().offset, 27)
        XCTAssertEqual(try inbox().entries[0].id, current)
        let frames = board.sections.map(\.frame)
        board.search.stringValue = "新增"
        board.reload()
        XCTAssertEqual(board.sections.map(\.frame), frames)
        XCTAssertEqual(try inbox().entries.count, 1)
        board.finishSearch()
        XCTAssertEqual(try inbox().offset, 27)
        board.revealNew()
        XCTAssertTrue(try inbox().atBottom)
        XCTAssertEqual(board.arrivals, 0)
        let number = window.windowNumber
        window.configure(screen)
        XCTAssertEqual(window.windowNumber, number)
        owner.changeStyle { $0.zoom = 120 }
        XCTAssertEqual(board.bounds.width, screen.frame.width / 1.2, accuracy: 0.1)
        owner.groupsHidden = true
        owner.redraw()
        XCTAssertTrue(board.sections.isEmpty)
        XCTAssertTrue(board.search.isHidden)
    }

    @MainActor
    func testRecentTwelveHoursAndRenameDoesNotRefreshOrDuplicate() throws {
        let base = try temporaryDirectory()
        let root = try folder(base, "Desktop")
        let url = try file(root, "a.txt")
        let owner = makeTestDesktop(url: base.appending(path: "settings"), root: root)
        owner.setEnabled(true)
        defer { owner.setEnabled(false) }
        owner.apply(try index(root))
        let group = try XCTUnwrap(owner.organization.group(DesktopGroup.recent))
        let id = try XCTUnwrap(owner.items.keys.first)
        let start = try XCTUnwrap(owner.settings.arrivals[id])
        try FileManager.default.moveItem(at: url, to: root.appending(path: "b.txt"))
        owner.apply(try index(root))
        XCTAssertEqual(owner.settings.arrivals[id], start)
        XCTAssertEqual(owner.rows(group, query: "", filterTags: false, now: start.addingTimeInterval(43199)).entries.count, 1)
        XCTAssertEqual(owner.rows(group, query: "", filterTags: false, now: start.addingTimeInterval(43200)).entries.count, 0)
        let board = DesktopBoard(owner: owner, quick: false)
        board.reload()
        board.selection = [id]
        XCTAssertEqual(board.selected.count, 1)
    }

    @MainActor
    func testFolderPriorityAndBackgroundRendering() throws {
        let base = try temporaryDirectory()
        let root = try folder(base, "Desktop")
        for name in ["项目 A", "项目 B"] { _ = try folder(root, name) }
        for name in ["报价单.pdf", "合同.pdf"] { try file(root, name) }
        let owner = makeTestDesktop(url: base.appending(path: "settings"), root: root)
        owner.setEnabled(true)
        defer { owner.setEnabled(false) }
        owner.apply(try index(root))
        let ids = Dictionary(uniqueKeysWithValues: owner.items.values.map { ($0.name, $0.id) })
        owner.change { state in
            state.edit(DesktopGroup.inbox) {
                $0.directoriesFirst = true
                $0.parts = [
                    .init(items: [ids["报价单.pdf"]!, ids["项目 A"]!]),
                    .init(title: "项目 B", items: [ids["合同.pdf"]!, ids["项目 B"]!]),
                ]
            }
        }
        let board = DesktopBoard(owner: owner, quick: false)
        board.frame.size = CGSize(width: 1654, height: 600)
        board.appearance = NSAppearance(named: .darkAqua)
        board.reload()
        let s = try XCTUnwrap(board.sections.first)
        XCTAssertEqual(s.entries.map(\.name), ["项目 A", "报价单.pdf", "项目 B", "合同.pdf"])
        XCTAssertNil(s.index(at: CGPoint(x: s.body.midX, y: s.line(s.rows.dividers[0].top).midY)))
        let bitmap = try XCTUnwrap(board.bitmapImageRepForCachingDisplay(in: board.bounds))
        board.cacheDisplay(in: board.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        let screen = try XCTUnwrap(NSScreen.main)
        let panel = owner.panelContent
        let anchor = CGRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 18, height: 22)
        let window = try XCTUnwrap(panel.show(anchor, screen, false))
        defer { panel.close() }
        let view = try XCTUnwrap(window.contentView)
        let quick = try XCTUnwrap(owner.quickBoard)
        XCTAssertEqual(quick.sections.first?.group.id, DesktopGroup.recent)
        XCTAssertGreaterThan(quick.revealButton?.frame.width ?? 0, 40)
        let snap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: snap)
        XCTAssertGreaterThan(snap.pixelsWide, 0)
    }

    func testErasureStaysInsideRootAndDoesNotFollowLink() throws {
        let base = try temporaryDirectory()
        let dir = try folder(base, "desktop")
        let outside = try DesktopFile(file(base, "outside"))
        let nested = try folder(dir, "tree")
        try file(nested, "nested")
        try FileManager.default.createSymbolicLink(at: nested.appending(path: "link"), withDestinationURL: outside.url)
        let root = try DesktopFile(dir)
        let tree = try DesktopFile(nested)
        let engine = DesktopFileOperations(journal: base.appending(path: "journal"))
        XCTAssertThrowsError(try engine.erase(outside, desktop: root))
        try DesktopErasure.preflight([tree], desktop: root)
        try engine.erase(tree, desktop: root)
        XCTAssertNil(try DesktopFile.existing(nested))
        try outside.verify()
        XCTAssertNil(try engine.pending())
        let original = try DesktopFile(file(dir, "same"))
        try FileManager.default.moveItem(at: original.url, to: dir.appending(path: "saved"))
        let replacement = try DesktopFile(file(dir, "same"))
        XCTAssertThrowsError(try engine.erase(original, desktop: root))
        try replacement.verify()
    }

    func testCopyNameAndWallpaperHistory() throws {
        let base = try temporaryDirectory()
        let f = try DesktopFile(file(base, "作业.pdf"))
        try file(base, "作业 副本.pdf")
        XCTAssertEqual(try DesktopFileOperations.copyName(f), "作业 副本 2.pdf")
        var history = DesktopWallpaperStore.History()
        for i in 0...6 { history.add(.init(asset: String(i), output: "a", crop: .init()), to: "builtin") }
        history.add(.init(asset: "4", output: "b", crop: .init()), to: "external")
        XCTAssertEqual(history.recent, ["4", "6", "5", "3", "2"])
        XCTAssertEqual(history.displays["builtin"]?.asset, "6")
        let crop = DesktopCrop(zoom: 2, center: .init(x: 1, y: 0))
        let rect = crop.rect(image: .init(width: 600, height: 400), target: .init(width: 300, height: 200))
        XCTAssertEqual(rect, CGRect(x: 300, y: 0, width: 300, height: 200))
        let store = DesktopWallpaperStore(directory: base)
        let initial = try store.prepare(nil, crop: .init(), pixels: .init(width: 600, height: 400))
        let choice = try store.prepare(base.appending(path: initial.output), crop: crop, pixels: .init(width: 300, height: 200))
        let image = try XCTUnwrap(DesktopWallpaperStore.image(base.appending(path: choice.output), limit: 600))
        XCTAssertEqual(image.width, 300)
        XCTAssertEqual(image.height, 200)
    }

    func testFinderNegativeOriginCollisionAndReservedDisk() throws {
        let area = CGRect(x: -1920, y: -100, width: 1920, height: 1049)
        let stamp = try DesktopStamp(temporaryDirectory())
        let keys = (0..<60).map { String($0) }
        let stamps = Dictionary(uniqueKeysWithValues: keys.map { ($0, stamp) })
        let snap = FinderSnapshot(
            positions: ["disk": CGPoint(x: -1874, y: -54)], stamps: stamps, icon: 48, text: 15, right: true,
            topology: ["ext": area])
        let grid = FinderGrid(
            area: area, snapshot: snap, anchors: keys.map { .init(key: $0, point: area.origin, labelWidth: 300) })
        let plan = grid.plan(horizontal: 230, vertical: 16, margin: 22)
        XCTAssertEqual(plan.missing, 0)
        XCTAssertTrue(FinderGrid.check(plan.targets, in: snap, bounds: [area]))
        var conflict = plan.targets
        conflict["0"] = conflict["1"]
        XCTAssertFalse(FinderGrid.check(conflict, in: snap, bounds: [area]))
        XCTAssertGreaterThan(grid.plan(horizontal: 340, vertical: 96, margin: 60).missing, 0)
    }

    private func finderSnapshot(_ root: URL) throws -> FinderSnapshot {
        let stamp = try DesktopStamp(root)
        return FinderSnapshot(
            positions: ["a": .init(x: -900, y: 30), "b": .init(x: -750, y: 30), "disk": .init(x: -500, y: 30)],
            stamps: ["a": stamp, "b": stamp], icon: 48, text: 15, right: true,
            topology: ["screen": CGRect(x: -1000, y: -50, width: 1000, height: 900)])
    }

    @MainActor
    func testFinderIsReadOnlyDuringDesktopUseAndCancelledPreviews() async throws {
        let base = try temporaryDirectory()
        let root = try folder(base, "Desktop")
        let file = try file(root, "sample.txt")
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let frame = FinderDesktopLayout.coordinates(screen.visibleFrame)
        let key = file.absoluteString
        var live = FinderSnapshot(
            positions: [key: CGPoint(x: frame.midX.rounded(), y: frame.midY.rounded())],
            stamps: [key: try DesktopStamp(file)], icon: 48, text: 15, right: true, topology: ["primary": frame])
        let owner = makeTestDesktop(url: base.appending(path: "settings"), root: root)
        var reads = 0
        owner.finder.readOverride = { reads += 1; return live }
        owner.finder.moveOverride = { _, _, _ in XCTFail("Only Apply may write positions") }
        owner.setEnabled(true)
        owner.setAwake(true)
        defer { owner.setAwake(false); owner.setEnabled(false) }
        try await waitUntil { owner.rootIdentity != nil }
        owner.surface = DesktopWindow(owner: owner, screen: screen)
        for count in [3, 1, 3] {
            live.topology = ["primary": frame]
            for n in 1..<count { live.topology[String(n)] = frame.offsetBy(dx: frame.width * CGFloat(n), dy: 0) }
            owner.screensChanged()
            await owner.displayChange?.value
        }
        let custom = DesktopGroup(name: "整理中")
        owner.change {
            $0.groups.append(custom)
            $0.columns[1].append(custom.id)
        }
        XCTAssertEqual(owner.organization.group(custom.id), custom)
        XCTAssertEqual(try owner.store.load().organization.group(custom.id), custom)
        owner.changeStyle { $0.zoom = 90 }
        owner.toggleReveal()
        owner.toggleReveal()
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(owner.finder.hasBackup)
        var old = live
        old.positions[key]?.x += 70
        let original = try AppDataFile.write(old, to: owner.finder.backup)
        for restore in [false, true] {
            let preview = try owner.makeFinderPreview(restore: restore, screen: screen)
            preview.contentView?.layoutSubtreeIfNeeded()
            preview.close()
        }
        owner.setEnabled(false)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(try Data(contentsOf: owner.finder.backup), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owner.finder.recovery.path))
    }

    @MainActor
    func testFinderApplyAndRestoreMoveOccupantsFirstAndVerifyEveryStep() async throws {
        let root = try temporaryDirectory()
        let initial = try finderSnapshot(root)
        let plan = ["a": CGPoint(x: -750, y: 30), "b": CGPoint(x: -740, y: 230)]
        var live = initial
        var writes: [String] = []
        var verified = false
        var finder = FinderDesktopLayout(directory: root)
        let pending = finder.recovery
        finder.readOverride = { verified = true; return live }
        finder.moveOverride = { key, from, to in
            XCTAssertTrue(verified)
            verified = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
            XCTAssertEqual(live.positions[key], from)
            XCTAssertTrue(live.blockers(at: to, except: key).isEmpty)
            live.positions[key] = to
            writes.append(key)
        }
        try await finder.apply(plan, from: initial, action: .arrange)
        XCTAssertTrue(verified)
        XCTAssertEqual(writes, ["b", "a"])
        XCTAssertEqual(live.positions["disk"], initial.positions["disk"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        let saved = try JSONDecoder().decode(FinderSnapshot.self, from: Data(contentsOf: finder.backup))
        XCTAssertEqual(saved, initial)
        try await finder.apply(saved.positions.filter { saved.stamps[$0.key] != nil }, from: live, action: .restore)
        XCTAssertEqual(writes, ["b", "a", "a", "b"])
        XCTAssertEqual(live, initial)
        let script = try FinderDesktopLayout.script(key: root.absoluteString, from: .zero, to: CGPoint(x: -100, y: 200))
        var error: NSDictionary?
        XCTAssertTrue(NSAppleScript(source: script)?.compileAndReturnError(&error) == true)
        XCTAssertNil(error)
    }

    @MainActor
    func testFinderRejectsCycleAndStalePreviewBeforeBackup() async throws {
        let root = try temporaryDirectory()
        let initial = try finderSnapshot(root)
        var live = initial
        var finder = FinderDesktopLayout(directory: root)
        finder.readOverride = { live }
        finder.moveOverride = { _, _, _ in XCTFail("Preflight must not move icons") }
        var plan = ["a": CGPoint(x: -750, y: 30), "b": CGPoint(x: -900, y: 30)]
        for change in 0...4 {
            live = initial
            if change != 0 { plan["b"] = CGPoint(x: -740, y: 230) }
            switch change {
            case 1: live.icon = 64
            case 2: live.positions["disk"] = .zero
            case 3: live.text = 17
            case 4: live.right.toggle()
            default: break
            }
            do {
                try await finder.apply(plan, from: initial, action: .arrange)
                XCTFail("Expected an unsafe plan")
            } catch { XCTAssertFalse(finder.hasBackup) }
        }
    }

    @MainActor
    func testFinderRollbackOnlyRevertsConfirmedUnchangedMoves() async throws {
        enum Failure: CaseIterable { case first, second, display, manual, occupied, disk }
        for failure in Failure.allCases {
            let root = try temporaryDirectory()
            let initial = try finderSnapshot(root)
            let plan = ["a": CGPoint(x: -910, y: 150), "b": CGPoint(x: -740, y: 230)]
            var live = initial
            var writes: [String] = []
            var finder = FinderDesktopLayout(directory: root)
            finder.readOverride = { live }
            finder.moveOverride = { key, from, to in
                writes.append(key)
                if failure == .first || (failure == .second && key == "b") { throw DesktopError("模拟中断") }
                XCTAssertEqual(live.positions[key], from)
                live.positions[key] = to
                if writes.count == 1 {
                    switch failure {
                    case .display: live.topology["external"] = CGRect(x: 0, y: 0, width: 900, height: 900)
                    case .manual: live.positions[key] = CGPoint(x: -600, y: 400)
                    case .occupied: live.positions["disk"] = from
                    default: break
                    }
                } else if failure == .disk && writes.count == 2 { live.positions["disk"] = .zero }
            }
            do {
                try await finder.apply(plan, from: initial, action: .arrange)
                XCTFail("Expected interruption")
            } catch {
                switch failure {
                case .first, .second:
                    XCTAssertEqual(writes, failure == .first ? ["a"] : ["a", "b", "a"])
                    XCTAssertEqual(live, initial)
                    XCTAssertFalse(finder.hasBackup)
                case .display, .manual, .occupied, .disk:
                    XCTAssertEqual(writes, failure == .disk ? ["a", "b", "b", "a"] : ["a"])
                    XCTAssertEqual(try JSONDecoder().decode(FinderSnapshot.self, from: Data(contentsOf: finder.recovery)), initial)
                }
            }
        }
    }

    func testDesktopFinderRecordProtectedEvenWhenHiddenFilesAreShown() throws {
        let base = try temporaryDirectory()
        let root = try folder(base, "Desktop")
        let desktop = try DesktopFile(root)
        let record = try DesktopFile(file(root, ".DS_Store"))
        let other = try DesktopFile(file(root, ".hidden"))
        let incoming = try DesktopFile(file(base, ".DS_Store"))
        let engine = DesktopFileOperations(journal: base.appending(path: "journal"), desktopRoot: root) { _ in
            XCTFail("Should not trash Finder metadata")
            throw DesktopError("unexpected trash")
        }
        XCTAssertEqual(try index(root).entries.map(\.name), [".hidden"])
        XCTAssertThrowsError(try engine.discard(record))
        XCTAssertThrowsError(try engine.erase(record, desktop: desktop))
        XCTAssertThrowsError(try engine.transfer(record, into: desktop, name: "renamed", copy: false))
        XCTAssertThrowsError(try engine.transfer(incoming, into: desktop, name: ".DS_Store", copy: true, replacing: record))
        XCTAssertThrowsError(try engine.transfer(other, into: desktop, name: ".ds_store", copy: false))
        XCTAssertNil(try engine.pending())
        try record.verify()
        try other.verify()
        try incoming.verify()
        let subfolder = try DesktopFile(folder(root, "sub"))
        _ = try engine.transfer(incoming, into: subfolder, name: ".DS_Store", copy: true)
    }

    func testErasureRejectsNewNestedContentAfterPreflight() throws {
        let base = try temporaryDirectory()
        let folder = try folder(base, "folder")
        let nested = try self.folder(folder, "nested")
        let root = try DesktopFile(base)
        let item = try DesktopFile(folder)
        let checked = try DesktopErasure.preflight([item], desktop: root)
        let later = try DesktopFile(file(nested, "added.txt"))
        XCTAssertThrowsError(try DesktopErasure.walk(item, desktop: root, expected: checked))
        try later.verify()
    }

    @MainActor
    func testDuplicateKeepsSectionAndTag() async throws {
        let base = try temporaryDirectory()
        let root = try folder(base, "Desktop")
        try file(root, "a.txt")
        try file(root, "b.txt")
        let owner = makeTestDesktop(url: base.appending(path: "settings"), root: root)
        owner.setEnabled(true)
        owner.setAwake(true)
        defer {
            owner.setAwake(false)
            owner.setEnabled(false)
        }
        try await waitUntil { owner.rootIdentity != nil }
        let item = try XCTUnwrap(owner.items.values.first { $0.name == "b.txt" })
        let tag = DesktopTag(name: "待处理", color: 3)
        owner.change { state in
            state.tags = [tag]
            state.labels[item.id] = [tag.id]
            state.edit(DesktopGroup.inbox) {
                $0.parts[0].items.removeAll { $0 == item.id }
                $0.parts.append(.init(title: "项目 B", items: [item.id]))
            }
        }
        owner.duplicate([item])
        try await waitUntil { !owner.busy }
        let copy = try XCTUnwrap(owner.items.values.first { $0.name == "b 副本.txt" })
        XCTAssertEqual(owner.organization.group(DesktopGroup.inbox)?.parts.last?.items, [item.id, copy.id])
        XCTAssertEqual(owner.organization.labels[copy.id], [tag.id])
        XCTAssertEqual(owner.history.last?.1.first?.kind, .copy)
    }

    @MainActor
    func testLiveScreenGeometryUsesOneOffscreenWindow() throws {
        let base = try temporaryDirectory()
        let root = try folder(base, "Desktop")
        try file(root, "screen.txt")
        let owner = makeTestDesktop(url: base.appending(path: "settings"), root: root)
        owner.setEnabled(true)
        defer { owner.setEnabled(false) }
        owner.apply(try index(root))
        let first = try XCTUnwrap(NSScreen.screens.first)
        let window = DesktopWindow(owner: owner, screen: first)
        owner.surface = window
        let windowID = window.windowNumber
        let original = owner.organization
        for zoom in [100, 130, 180, 80] {
            owner.changeStyle { $0.zoom = zoom }
            for screen in NSScreen.screens + [first] {
                window.configure(screen)
                XCTAssertFalse(window.isVisible)
                XCTAssertEqual(window.windowNumber, windowID)
                XCTAssertEqual(window.frame, screen.frame)
                XCTAssertEqual(window.board.area.width * CGFloat(zoom) / 100, screen.visibleFrame.width, accuracy: 0.1)
                XCTAssertEqual(window.board.area.height * CGFloat(zoom) / 100, screen.visibleFrame.height, accuracy: 0.1)
                XCTAssertEqual(window.displayID, DesktopDisplay.id(screen))
                let box = window.board.boardBounds.insetBy(dx: -0.5, dy: -0.5)
                XCTAssertTrue(window.board.sections.allSatisfy { box.contains($0.frame) })
                XCTAssertEqual(owner.organization, original)
            }
        }
    }

    @MainActor
    func testStatusGlyphContrastsAgainstBothAppearances() throws {
        for appearance in [
            NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
        ] {
            let canvas = try XCTUnwrap(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 30, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0))
            canvas.size = CGSize(width: 18, height: 15)
            let mode = try XCTUnwrap(NSAppearance(named: appearance))
            mode.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
                StatusEntry.desktopGlyph().draw(in: CGRect(origin: .zero, size: canvas.size))
                NSGraphicsContext.restoreGraphicsState()
            }
            let color = try XCTUnwrap(canvas.colorAt(x: 28, y: 14))
            XCTAssertGreaterThan(color.alphaComponent, 0.9)
            if mode.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                XCTAssertGreaterThan(color.redComponent, 0.8)
            } else {
                XCTAssertLessThan(color.redComponent, 0.2)
            }
        }
    }
}
