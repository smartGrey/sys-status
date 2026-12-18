import AppKit
import SwiftUI
import XCTest

@testable import StatusBarCore

final class DesktopV3Tests: XCTestCase {
    @MainActor
    private func fixture(_ n: Int = 5, folders: Int = 0) throws -> DesktopAssistantController {
        let base = try temporaryDirectory()
        let root = base.appending(path: "Desktop")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for i in 0..<folders {
            try FileManager.default.createDirectory(at: root.appending(path: "文件夹 \(i)"), withIntermediateDirectories: false)
        }
        for i in 0..<n { try Data("test".utf8).write(to: root.appending(path: "记录 \(i).txt")) }
        let owner = DesktopAssistantController(url: base.appending(path: "settings"), root: root, presentDesktop: false)
        var settings = owner.settings
        settings.showDisks = false
        XCTAssertTrue(owner.persist(settings))
        owner.setEnabled(true)
        owner.apply(try DesktopIndex.read(root, mounts: false, internalDisks: false))
        owner.surface = DesktopWindow(owner: owner, screen: try XCTUnwrap(NSScreen.screens.first))
        return owner
    }

    func testV2UpgradeRetainsPositionAndOriginal() throws {
        let url = try temporaryDirectory().appending(path: "desktop.json")
        var settings = DesktopSettings()
        settings.organization.reconcile(["a", "b"])
        settings.organization.edit(DesktopGroup.inbox) { $0.split(before: "b", visualOrder: ["a", "b"]) }
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        obj["version"] = 2
        obj["recentHours"] = nil
        obj["panelSize"] = nil
        var org = try XCTUnwrap(obj["organization"] as? [String: Any])
        org["bottom"] = [4]
        obj["organization"] = org
        obj["style"] = ["density": 2, "gap": 24, "radius": 19, "zoom": 100, "margin": 22]
        let raw = try JSONSerialization.data(withJSONObject: obj)
        try raw.write(to: url)
        let store = DesktopStore(url: url)
        let v3 = try store.load()
        XCTAssertEqual(v3.recentHours, 12)
        XCTAssertEqual(v3.style.density, 82)
        XCTAssertEqual(v3.organization.bottom, Set(settings.organization.columns.last!))
        XCTAssertEqual(v3.organization.groups, settings.organization.groups)
        try store.save(v3)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("v2.bak")), raw)
        XCTAssertEqual(try store.load(), v3)
    }

    func testTwoStacksAndZeroGap() throws {
        var state = DesktopOrganization()
        state.place(DesktopGroup.disks, in: 0, before: nil, atBottom: true)
        let heights = [DesktopGroup.inbox: CGFloat(240), DesktopGroup.disks: 107]
        let box = CGRect(x: 0, y: 0, width: 1260, height: 700)
        let col = try XCTUnwrap(DesktopLayout.columns(state, heights: heights, box: box, gap: 0, horizontal: 0).first)
        XCTAssertEqual(col.bottomStart, 1)
        XCTAssertEqual(col.extraGap, 353)
        XCTAssertEqual(col.top + col.heights.reduce(0, +) + col.extraGap, box.maxY)
        state.resize(2)
        XCTAssertTrue(state.valid)
        XCTAssertEqual(state.bottom, [DesktopGroup.disks])
        XCTAssertTrue(DesktopStyle(zoom: 180, gap: 0, margin: 0, radius: 0, density: 25).valid)
    }

    @MainActor
    func testInlineSessionsAndFileRename() async throws {
        let owner = try fixture(2, folders: 1)
        owner.awake = true
        let board = try XCTUnwrap(owner.surface?.board)
        let group = DesktopGroup(name: "工作")
        owner.change {
            $0.groups.append(group)
            $0.columns[1].append(group.id)
        }
        let rect = CGRect(x: 100, y: 140, width: 200, height: 28)
        board.beginEdit(.group(group.id), text: group.name, frame: rect)
        XCTAssertFalse(board.editor.isHidden)
        XCTAssertNotNil(board.editor.currentEditor())
        board.editor.currentEditor()?.string = "工作记录"
        board.endEditing(commit: true)
        XCTAssertEqual(owner.organization.group(group.id)?.name, "工作记录")
        let ids = owner.organization.group(DesktopGroup.inbox)!.items
        owner.change { $0.edit(DesktopGroup.inbox) { $0.split(before: ids[1], visualOrder: ids) } }
        let part = owner.organization.group(DesktopGroup.inbox)!.parts.last!
        board.beginEdit(.part(DesktopGroup.inbox, part.id), text: "", frame: rect)
        board.editor.currentEditor()?.string = "第二段"
        XCTAssertTrue(board.window!.makeFirstResponder(board))
        XCTAssertEqual(owner.organization.group(DesktopGroup.inbox)?.parts.last?.title, "第二段")
        let dir = try XCTUnwrap(owner.items.values.first(where: \.folder))
        board.editFile(dir)
        XCTAssertEqual(board.editor.currentEditor()?.selectedRange.length, (dir.name as NSString).length)
        board.editor.currentEditor()?.string = ""
        board.endEditing(commit: true)
        XCTAssertFalse(board.editor.isHidden)
        board.editor.currentEditor()?.string = "新目录"
        board.endEditing(commit: true)
        for _ in 0..<60 where owner.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(owner.items[dir.id]?.name, "新目录")
        let file = try XCTUnwrap(owner.items.values.first { !$0.folder && !$0.volume })
        board.editFile(file)
        XCTAssertEqual(
            board.editor.currentEditor()?.selectedRange.length, (file.name as NSString).deletingPathExtension.utf16.count)
        board.editor.currentEditor()?.string = "改名.txt"
        board.endEditing(commit: true)
        for _ in 0..<60 where owner.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(owner.items[file.id]?.name, "改名.txt")
        XCTAssertTrue(board.editor.isHidden)
    }

    @MainActor
    func testSearchEditorKeepsButtonInsetsOnDesktopAndPanel() throws {
        let owner = try fixture()
        let screen = try XCTUnwrap(NSScreen.main)
        let anchor = CGRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 24, height: 22)
        let panel = try XCTUnwrap(owner.panelContent.show(anchor, screen, false))
        defer { owner.panelContent.close() }
        panel.contentView?.layoutSubtreeIfNeeded()
        for board in [try XCTUnwrap(owner.surface?.board), try XCTUnwrap(owner.quickBoard)] {
            board.focusSearch()
            let field = board.search
            XCTAssertGreaterThan(field.bounds.width, 0)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            for text in ["", "记录", String(repeating: "长文件名", count: 15)] {
                if !text.isEmpty { editor.insertText(text, replacementRange: editor.selectedRange()) }
                let frame = field.convert(editor.visibleRect, from: editor)
                XCTAssertGreaterThan(field.searchTextBounds.minX, field.searchButtonBounds.midX)
                XCTAssertEqual(frame.minX, field.searchTextBounds.minX, accuracy: 1)
                XCTAssertEqual(frame.maxX, field.searchTextBounds.maxX, accuracy: 1)
                XCTAssertEqual(board.filtering, !text.isEmpty)
            }
            let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
            try XCTUnwrap(cell.cancelButtonCell).performClick(field)
            XCTAssertFalse(board.filtering)
            board.finishSearch()
        }
    }

    @MainActor
    func testShowDesktopOnlyOnPlainWallpaperClick() throws {
        let owner = try fixture()
        let window = try XCTUnwrap(owner.surface)
        let board = window.board
        board.reload()
        let blank = CGPoint(x: board.boardBounds.midX, y: board.viewport.minY + 4)
        let group = try XCTUnwrap(board.sections.first { $0.group.id == DesktopGroup.inbox })
        let inside = CGPoint(x: group.frame.minX + 2, y: group.body.midY)
        let handle = try XCTUnwrap(board.handles.first?.1)
        var calls = 0
        board.toggleSystemDesktop = { calls += 1 }
        func mouse(_ kind: NSEvent.EventType, _ p: CGPoint, _ time: Double,
                   flags: NSEvent.ModifierFlags = [], count: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: kind, location: board.convert(p, to: nil), modifierFlags: flags, timestamp: time,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1))
        }
        func click(_ p: CGPoint, _ time: Double, flags: NSEvent.ModifierFlags = [], count: Int = 1) throws {
            board.mouseDown(with: try mouse(.leftMouseDown, p, time, flags: flags, count: count))
            board.mouseUp(with: try mouse(.leftMouseUp, p, time, flags: flags, count: count))
        }
        try click(blank, 1)
        try click(blank, 1.1)
        try click(blank, 1.5, count: 2)
        XCTAssertEqual(calls, 1)
        try click(blank, 2)
        XCTAssertEqual(calls, 2)
        try click(inside, 3)
        try click(CGPoint(x: handle.midX, y: handle.midY), 4)
        try click(blank, 5, flags: .option)
        board.mouseDown(with: try mouse(.leftMouseDown, blank, 6))
        board.mouseDragged(with: try mouse(.leftMouseDragged, inside, 6.1))
        XCTAssertNotNil(board.marquee)
        board.mouseUp(with: try mouse(.leftMouseUp, blank, 6.2))
        board.mouseDown(with: try mouse(.leftMouseDown, blank, 7))
        board.cancelTransient()
        board.mouseUp(with: try mouse(.leftMouseUp, blank, 7.1))
        board.focusSearch()
        XCTAssertNotNil(board.search.currentEditor())
        try click(blank, 7.5)
        XCTAssertEqual(calls, 2)

        // A right-hand Dock reserves a whole strip for layout, including both exposed ends.
        owner.changeStyle { $0.zoom = 110 }
        board.area = board.bounds
        board.area.size.width -= 64
        board.reload()
        let x = board.bounds.maxX - 32
        for (index, y) in [board.bounds.minY + 80, board.bounds.maxY - 80].enumerated() {
            let point = CGPoint(x: x, y: y)
            XCTAssertFalse(board.viewport.contains(point))
            XCTAssertTrue(board.hitTest(board.convert(point, to: board.superview)) === board)
            try click(point, 8 + Double(index))
        }
        XCTAssertEqual(calls, 4)
        let edge = CGPoint(x: board.bounds.maxX - 1, y: board.bounds.minY + 80)
        board.mouseDown(with: try mouse(.leftMouseDown, edge, 10))
        board.mouseUp(with: try mouse(.leftMouseUp, CGPoint(x: edge.x + 2, y: edge.y), 10.1))
        XCTAssertEqual(calls, 4)
        owner.groupsHidden = true
        board.reload()
        try click(inside, 11)
        XCTAssertEqual(calls, 5)
        XCTAssertNil(board.down)
    }

    @MainActor
    func testDesktopSearchMagnifierClickAndDrag() throws {
        let owner = try fixture()
        owner.changeStyle { $0.zoom = 110 }
        let window = try XCTUnwrap(owner.surface)
        let board = window.board
        let field = board.search
        let search = try XCTUnwrap(board.sections.first { $0.group.id == DesktopGroup.search })
        XCTAssertEqual(field.frame.midY, search.frame.midY, accuracy: 0.01)
        XCTAssertEqual(field.frame.midX, search.frame.midX, accuracy: 0.01)
        func center(_ rect: CGRect) -> CGPoint {
            field.convert(CGPoint(x: rect.midX, y: rect.midY), to: board)
        }
        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: board.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let icon = center(field.searchButtonBounds)
        XCTAssertTrue(board.hitTest(board.convert(icon, to: board.superview)) === board)
        XCTAssertTrue(board.hitTest(board.convert(center(field.searchTextBounds), to: board.superview)) === field)
        board.mouseDown(with: try mouse(.leftMouseDown, at: icon))
        board.mouseUp(with: try mouse(.leftMouseUp, at: icon))
        XCTAssertNotNil(field.currentEditor())
        field.stringValue = "记录"
        board.reload()
        XCTAssertFalse(board.searchDragRect.contains(center(field.cancelButtonBounds)))
        let target = CGPoint(x: board.columns[1].frame.midX, y: board.boardBounds.maxY - 15)
        board.mouseDown(with: try mouse(.leftMouseDown, at: icon))
        board.mouseDragged(with: try mouse(.leftMouseDragged, at: target))
        XCTAssertEqual(board.draggingGroup, DesktopGroup.search)
        board.mouseUp(with: try mouse(.leftMouseUp, at: target))
        XCTAssertTrue(owner.organization.columns[1].contains(DesktopGroup.search))
        XCTAssertTrue(owner.organization.bottom.contains(DesktopGroup.search))
        XCTAssertEqual(field.stringValue, "记录")
        XCTAssertFalse(field.isHidden)
        let landing = field.frame
        board.finishSearch()
        XCTAssertEqual(field.frame, landing)
    }

    @MainActor
    func testFractionalZoomDoesNotClipSearchIcons() throws {
        let owner = try fixture()
        owner.changeStyle { $0.zoom = 110 }
        let board = try XCTUnwrap(owner.surface?.board)
        board.layoutSubtreeIfNeeded()
        let field = board.search
        field.stringValue = "记录"
        // The native button frames were correct even when the rendered circles lost their top and bottom.
        for button in [field.searchButtonBounds, field.cancelButtonBounds] {
            let rect = field.convert(button.insetBy(dx: 2, dy: 0), to: board)
            let image = try XCTUnwrap(board.bitmapImageRepForCachingDisplay(in: rect))
            board.cacheDisplay(in: rect, to: image)
            var ink = CGRect.null
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    guard let color = image.colorAt(x: x, y: y), color.alphaComponent > 0.5, color.greenComponent > 0.55 else {
                        continue
                    }
                    ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            XCTAssertFalse(ink.isNull)
            XCTAssertGreaterThanOrEqual(ink.height, ink.width * 0.9)
        }
        board.reload()
        for zoom in [120, 130] {
            owner.changeStyle { $0.zoom = zoom }
            XCTAssertFalse(field.isHidden)
            XCTAssertTrue(board.boardBounds.contains(field.frame))
        }
    }

    @MainActor
    func testAccordionAndRecentThreshold() throws {
        let owner = try fixture()
        let board = DesktopBoard(owner: owner, quick: true)
        owner.quickBoard = board
        board.reload()
        XCTAssertEqual(board.accessible(board.sections[0]).count, 3)
        board.togglePanel(DesktopGroup.inbox)
        XCTAssertTrue(board.sections[0].group.collapsed)
        board.togglePanel(DesktopGroup.recent)
        XCTAssertEqual(board.accessible(board.sections[0]).count, 5)
        XCTAssertEqual(board.sections.filter { !$0.group.collapsed }.count, 1)
        board.search.stringValue = "记录"
        board.reload()
        XCTAssertFalse(board.sections.contains { $0.group.id == DesktopGroup.recent })
        board.finishSearch()
        XCTAssertEqual(owner.panelGroup, DesktopGroup.recent)
        board.togglePanel(DesktopGroup.recent)
        XCTAssertEqual(board.accessible(board.sections[0]).count, 3)
        var settings = owner.settings
        settings.recentHours = 1
        XCTAssertTrue(owner.persist(settings))
        let date = try XCTUnwrap(settings.arrivals.values.max())
        let recent = try XCTUnwrap(owner.organization.group(DesktopGroup.recent))
        XCTAssertEqual(owner.rows(recent, query: "", filterTags: false, now: date.addingTimeInterval(3600)).entries.count, 0)
    }

    @MainActor
    func testIdleFollowAndFoldedTarget() throws {
        let owner = try fixture(45)
        let b = owner.surface!.board
        let id = DesktopGroup.inbox
        b.touch(id)
        b.scrollTo(b.sections[0], value: 10)
        b.reload()
        func add(_ name: String) throws {
            try Data().write(to: owner.root.appending(path: name))
            owner.receive(try DesktopIndex.read(owner.root, mounts: false, internalDisks: false))
        }
        try add("新增.txt")
        let now = try XCTUnwrap(b.lastInteraction[id])
        b.followIfIdle(id, now: now + 9)
        XCTAssertEqual(b.sections[0].offset, 10)
        b.followIfIdle(id, now: now + 11)
        XCTAssertTrue(b.sections[0].atBottom)
        XCTAssertEqual(b.arrivals, 0)
        let keys = owner.organization.group(id)!.items
        owner.change {
            $0.edit(id) { g in
                g.split(before: keys[10], visualOrder: keys)
                g.parts[1].folded = true
            }
        }
        try add("最新.txt")
        XCTAssertEqual(b.arrivals, 1)
        XCTAssertEqual(b.sections[0].entries.count, 10)
        XCTAssertEqual(owner.rows(owner.organization.group(id)!, query: "最新", filterTags: false).entries.count, 1)
        b.revealNew()
        XCTAssertFalse(owner.organization.group(id)!.parts[1].folded)
        XCTAssertEqual(b.arrivals, 0)
    }

    func testMixedDropRespectsTypeBoundaryAndManualOrder() throws {
        var state = DesktopOrganization()
        let id = DesktopGroup.inbox
        let folders: Set<String> = ["dir", "newDir"]
        let manual = ["file", "dir", "other"]
        state.reconcile(manual)
        state.edit(id) { $0.directoriesFirst = true }
        state.put(["newFile", "newDir"], in: id, before: "file", folders: folders)
        let items = try XCTUnwrap(state.group(id)).items
        XCTAssertEqual(items.filter(folders.contains), ["dir", "newDir"])
        XCTAssertEqual(items.filter { !folders.contains($0) }, ["newFile", "file", "other"])
        XCTAssertEqual(items.filter(manual.contains), manual)
    }

    @MainActor
    func testDropRevealStaysAtTypeBoundary() throws {
        let owner = try fixture(20, folders: 32)
        owner.change { $0.edit(DesktopGroup.inbox) { $0.directoriesFirst = true } }
        let board = owner.surface!.board
        board.scrollTo(board.sections[0], value: 0)
        board.reload()
        let s = board.sections[0]
        let p = CGPoint(x: s.body.midX, y: s.body.minY + 24)
        let drop = try XCTUnwrap(board.destination(at: p, directories: false))
        XCTAssertGreaterThan(try XCTUnwrap(drop.actualY), s.body.maxY)
        board.dragPoint = p
        board.scheduleReveal(drop, at: p)
        board.revealDrop()
        XCTAssertEqual(board.lockedDrop?.target.before, s.entries[32].id)
        XCTAssertTrue(s.body.intersects(try XCTUnwrap(board.insertion)))
        XCTAssertNil(board.lockedDrop?.target.folder)
        XCTAssertGreaterThan(board.dragImage(for: s.entries[0], count: 3).size.width, 100)
        board.clearDrop()
        XCTAssertNil(board.lockedDrop)
    }

    @MainActor
    func testPanelSizeAndScreenPolicy() throws {
        let owner = try fixture()
        let screen = try XCTUnwrap(NSScreen.main)
        let panel = try XCTUnwrap(owner.panelContent.show(.zero, screen, false))
        XCTAssertTrue(panel.styleMask.contains(.resizable))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(owner.surface!.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(owner.surface!.canBecomeMain)
        panel.setContentSize(CGSize(width: 460, height: 498))
        panel.delegate?.windowDidEndLiveResize?(Notification(name: NSWindow.didEndLiveResizeNotification, object: panel))
        XCTAssertEqual(try owner.store.load().panelSize, CGSize(width: 460, height: 498))
        owner.panelContent.close()
    }
}

extension DesktopV3Tests {
    @MainActor
    func testDividerSearchHonorsFiltersAndRestoresFold() throws {
        let owner = try fixture()
        let id = DesktopGroup.inbox
        let ids = owner.organization.group(id)!.items
        let tag = DesktopTag(name: "工作", color: 2)
        owner.change {
            $0.tags = [tag]
            $0.labels[ids[3]] = [tag.id]
            $0.edit(id) { group in
                group.split(before: ids[2], visualOrder: ids)
                group.parts[1].title = "待归档 ABC"
                group.parts[1].folded = true
            }
        }
        let desktop = try XCTUnwrap(owner.surface?.board)
        let panel = DesktopBoard(owner: owner, quick: true)
        for board in [desktop, panel] {
            board.search.stringValue = "归档 abc"
            board.reload()
            let matches = try XCTUnwrap(board.sections.first { $0.group.id == id })
            XCTAssertEqual(matches.entries.map(\.id), Array(ids[2...]))
            XCTAssertEqual(matches.rows.dividers.first?.part.folded, false)
        }
        owner.filtering = tag.id
        desktop.reload()
        XCTAssertEqual(desktop.sections.first?.entries.map(\.id), [ids[3]])
        owner.filtering = nil
        desktop.finishSearch()
        XCTAssertEqual(desktop.sections.first?.entries.count, 2)
        XCTAssertTrue(owner.organization.group(id)!.parts[1].folded)
        desktop.area.size.width = DesktopLayout.minimum + 2 * owner.settings.style.margin
        desktop.reload()
        desktop.syncGlass()
        XCTAssertEqual(desktop.search.placeholderAttributedString?.string, "文件名、标签、分隔线")
        XCTAssertEqual(panel.search.placeholderString, "搜索文件名、标签、分隔线")
        owner.change { state in
            state.edit(id) { $0.parts.append(DesktopPart(title: "空白计划")) }
        }
        panel.search.stringValue = "空白计划"
        panel.reload()
        XCTAssertEqual(panel.sections.first?.rows.dividers.first?.part.title, "空白计划")
        XCTAssertTrue(panel.sections.first?.entries.isEmpty == true)
    }

    @MainActor
    func testArrivalsRespectOriginalDeadlineAndNeverTouchGroup() throws {
        let owner = try fixture(48)
        let b = owner.surface!.board
        let id = DesktopGroup.inbox
        func add(_ n: Int) throws {
            try Data().write(to: owner.root.appending(path: "新增\(n).txt"))
            owner.receive(try DesktopIndex.read(owner.root, mounts: false, internalDisks: false))
        }
        b.scrollTo(b.sections[0], value: 0)
        b.reload()
        let last = ProcessInfo.processInfo.systemUptime - 7
        b.lastInteraction[id] = last
        try add(1)
        try add(2)
        XCTAssertEqual(b.lastInteraction[id], last)
        XCTAssertEqual(b.arrivals, 2)
        XCTAssertLessThanOrEqual(try XCTUnwrap(b.followTimers[id]).fireDate.timeIntervalSinceNow, 3.05)
        b.followIfIdle(id, now: last + 10)
        XCTAssertTrue(b.sections[0].atBottom)
        b.scrollTo(b.sections[0], value: 0)
        b.lastInteraction[id] = ProcessInfo.processInfo.systemUptime - 12
        try add(3)
        XCTAssertTrue(b.sections[0].atBottom)
        XCTAssertEqual(b.arrivals, 0)
        XCTAssertNil(b.followTimers[id])
    }

    @MainActor
    func testImportRevealsActualInsertionWithoutWaitingForIdle() async throws {
        let owner = try fixture(50)
        owner.awake = true
        let board = owner.surface!.board
        let id = DesktopGroup.inbox
        let before = board.sections[0].entries[32]
        board.scrollTo(board.sections[0], value: 0)
        board.reload()
        board.touch(id)
        let url = owner.root.deletingLastPathComponent().appending(path: "外部.txt")
        try Data().write(to: url)
        XCTAssertTrue(owner.accept([try DesktopFile(url)], folder: nil, copy: true, group: id, before: before.id))
        for _ in 0..<100 where owner.busy { try await Task.sleep(for: .milliseconds(20)) }
        let s = board.sections[0]
        let i = try XCTUnwrap(s.entries.firstIndex { $0.name == "外部.txt" })
        XCTAssertEqual(s.entries[i + 1].id, before.id)
        XCTAssertTrue(s.body.contains(s.rect(i)))
        XCTAssertTrue(board.highlighted.contains(s.entries[i].id))
        XCTAssertFalse(s.atBottom)
        XCTAssertNil(board.followTimers[id])
    }

    @MainActor
    func testTagOrderingRenameAndColors() throws {
        let owner = try fixture()
        let tags = [DesktopTag(name: "待归档", color: 0), DesktopTag(name: "已确认", color: 1)]
        let key = try XCTUnwrap(owner.items.keys.first)
        owner.change {
            $0.tags = tags
            $0.labels[key] = tags.map(\.id)
            $0.reorderTags(IndexSet(integer: 0), to: 2)
            XCTAssertFalse($0.renameTag(tags[1].id, to: " 待归档 "))
            XCTAssertFalse($0.renameTag(tags[1].id, to: " "))
            XCTAssertTrue($0.renameTag(tags[1].id, to: " 完成 "))
        }
        let menu = owner.surface!.board.tagMenu(owner, ids: [key])
        XCTAssertEqual(menu.items.first?.title, "完成")
        XCTAssertEqual(menu.items.first?.image?.isTemplate, false)
        if #available(macOS 27, *) { XCTAssertEqual(menu.items.first?.preferredImageVisibility, .visible) }
        let state = try owner.store.load().organization
        XCTAssertEqual(state.tagsForDisplay(key).map(\.id), tags.reversed().map(\.id))
        XCTAssertEqual(state.labels[key], tags.map(\.id))
        XCTAssertNotEqual(DesktopTagStyle().tint(0), DesktopTagStyle(palette: .system).tint(0))
    }

    func testWallpaperContrastMapAndBlurExtremes() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 128, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 64, y: 0, width: 64, height: 64))
        let source = try XCTUnwrap(context.makeImage())
        let tones = try XCTUnwrap(DesktopTones(source))
        let box = CGRect(x: 0, y: 0, width: 128, height: 64)
        XCTAssertLessThan(tones.average(CGRect(x: 0, y: 0, width: 32, height: 64), in: box), 0.05)
        XCTAssertGreaterThan(tones.average(CGRect(x: 94, y: 0, width: 32, height: 64), in: box), 0.95)
        let sharp = try XCTUnwrap(DesktopWallpaperStore.blur(source, points: 0, width: 128))
        let soft = try XCTUnwrap(DesktopWallpaperStore.blur(source, points: 48, width: 128))
        XCTAssertEqual(sharp.width, source.width)
        XCTAssertLessThan(soft.width, sharp.width)
    }

    func testLocalInkAcrossMaterialsAndScrollThresholds() {
        var style = DesktopStyle()
        let dark = DesktopLight(low: 0.12, mean: 0.13, high: 0.15)
        let bright = DesktopLight(low: 0.92, mean: 0.93, high: 0.95)
        func ink(_ light: DesktopLight, prior: Bool? = nil, scrolling: Bool = false) -> DesktopInk {
            DesktopInk.resolve(light, previous: prior, scrolling: scrolling, contrast: false)
        }
        XCTAssertTrue(ink(dark.surface(style, lightGlass: true)).dark)
        style.glass = .clear
        XCTAssertFalse(ink(dark.surface(style, lightGlass: true)).dark)
        XCTAssertTrue(ink(bright.surface(style, lightGlass: true)).dark)
        style.material = .adjustable
        style.transparency = 100
        XCTAssertEqual(ink(bright.surface(style, lightGlass: false)).shadow, 0)
        style.transparency = 0
        XCTAssertFalse(ink(bright.surface(style, lightGlass: false)).dark)
        let middle = DesktopLight(low: 0.51, mean: 0.51, high: 0.51)
        XCTAssertFalse(ink(middle, prior: false, scrolling: true).dark)
        XCTAssertTrue(ink(middle, prior: false).dark)
        for prior in [true, false] {
            let mixed = ink(.init(low: 0, mean: 0.47, high: 1), prior: prior)
            XCTAssertEqual(mixed.dark, prior)
            XCTAssertLessThanOrEqual(mixed.shadow, 0.25)
            XCTAssertGreaterThan(mixed.backing, 0)
        }
    }

    @MainActor
    func testLocalInkFollowsPositionAndFreezesDuringDrag() throws {
        let owner = try fixture()
        let board = try XCTUnwrap(owner.surface?.board)
        owner.changeStyle { $0.material = .adjustable; $0.transparency = 100; $0.blur = 0 }
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 128, height: 80, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 40, width: 128, height: 40))
        board.backdrop?.tones = try DesktopTones(XCTUnwrap(ctx.makeImage()))
        let top = board.bounds.divided(atDistance: 24, from: .minYEdge).slice
        let bottom = board.bounds.divided(atDistance: 24, from: .maxYEdge).slice
        let group = DesktopGroup.inbox
        let light = board.localInk(group, .file("a"), in: top)
        XCTAssertEqual(light.dark, !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        XCTAssertFalse(board.localInk(group, .file("b"), in: bottom).dark)
        board.draggingGroup = group
        XCTAssertEqual(board.localInk(group, .file("a"), in: bottom), light)
        board.draggingGroup = nil
        XCTAssertFalse(board.localInk(group, .file("a"), in: bottom).dark)
        XCTAssertFalse(board.ink(light, over: .black).dark)
        let panel = DesktopBoard(owner: owner, quick: true)
        XCTAssertEqual(panel.localInk(group, .header, in: top), .panel)
    }

    @MainActor
    func testMaterialMigrationPreviewAndSwitching() throws {
        let owner = try fixture()
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(owner.settings)) as? [String: Any])
        obj["tagAppearance"] = nil
        obj["style"] = ["density": 25, "gap": 0, "radius": 19, "zoom": 110, "margin": 22]
        let old = try JSONDecoder().decode(DesktopSettings.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(old.style.material, .native)
        XCTAssertEqual(old.style.glass, .regular)
        XCTAssertEqual(old.style.transparency, 75)
        XCTAssertEqual(old.style.blur, 28)
        XCTAssertEqual(old.tagStyle.palette, .system)
        let window = try XCTUnwrap(owner.surface)
        let board = window.board
        owner.changeStyle { $0 = old.style }
        let glass = try XCTUnwrap(board.backdrop?.glass)
        if board.usesNativeGlass {
            for s in board.sections where s.frame.intersects(board.boardBounds) {
                let view = try XCTUnwrap(glass.cards[s.group.id])
                XCTAssertEqual(view.frame, s.frame)
                XCTAssertNil(glass.hitTest(s.frame.origin))
            }
        }
        owner.changeStyle { $0.material = .adjustable }
        XCTAssertTrue(glass.cards.isEmpty)
        owner.previewMaterial(\.blur, value: 0)
        XCTAssertEqual(owner.displayStyle.blur, 0)
        XCTAssertEqual(try owner.store.load().style.blur, 28)
        owner.commitMaterial()
        owner.changeStyle { $0.material = .native; $0.glass = .clear }
        let saved = try owner.store.load()
        XCTAssertEqual(saved.style.blur, 0)
        XCTAssertEqual(saved.style.glass, .clear)
        XCTAssertTrue(owner.surface === window)
    }
}

extension DesktopV3Tests {
    func testMaterialLevelsAndHoverDefaults() throws {
        var settings = DesktopSettings()
        XCTAssertEqual(settings.hover.milliseconds(continuing: true), 110)
        XCTAssertEqual(settings.hover.milliseconds(continuing: false), 380)
        settings.hover.accelerate = false
        settings.hover.delay = 150
        XCTAssertEqual(settings.hover.milliseconds(continuing: true), 150)
        settings.style.brightness = -40
        settings.style.material = .adjustable
        settings.style.transparency = 100
        settings.style.blur = 64
        XCTAssertTrue(settings.valid)
        XCTAssertEqual(settings.style.brightness, 0)
        XCTAssertTrue(DesktopTones.darkText(0.9, style: settings.style, previous: false))
        XCTAssertFalse(DesktopTones.darkText(0.2, style: settings.style, previous: true))
        for prior in [true, false] {
            XCTAssertEqual(DesktopTones.darkText(0.51, style: settings.style, previous: prior), prior)
        }
        settings.style.brightness = 40
        settings.style.enhancedEdges = true
        settings.style.material = .native
        XCTAssertEqual(settings.style.brightness, -40)
        XCTAssertEqual(try JSONDecoder().decode(DesktopSettings.self, from: JSONEncoder().encode(settings)), settings)
        settings.hover.delay = 1001
        XCTAssertFalse(settings.valid)
    }

    @MainActor
    func testZoomUsesOperationFeedback() throws {
        let owner = try fixture()
        let window = try XCTUnwrap(owner.surface)
        let previous = OperationFeedback.deliver
        defer { OperationFeedback.deliver = previous }
        var messages: [String] = []
        OperationFeedback.deliver = { message, screen in
            XCTAssertEqual(screen, window.screen)
            messages.append(message)
        }
        owner.changeStyle { $0.zoom = 180 }
        for key in ["=", "0", "-"] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
            XCTAssertTrue(window.board.handleKey(event))
        }
        XCTAssertEqual(messages, ["桌面缩放 180%", "桌面缩放 100%", "桌面缩放 90%"])
    }

    @MainActor
    func testHoverPlacementOnSecondaryScreen() {
        let area = CGRect(x: -1280, y: 130, width: 1280, height: 710)
        for x in [-1280, -300] {
            let group = CGRect(x: x, y: 150, width: 300, height: 614)
            let pointer = CGPoint(x: group.midX, y: 160)
            let rect = DesktopHoverPreview.placement(CGSize(width: 344, height: 280), group: group,
                pointer: pointer, anchor: pointer.y, in: area)
            XCTAssertTrue(area.contains(rect))
            XCTAssertFalse(rect.intersects(group))
        }
    }

    @MainActor
    func testPreviewReadsOnlyLocalChildrenAndBoundedText() async throws {
        let owner = try fixture(1, folders: 1)
        let folder = try XCTUnwrap(owner.items.values.first(where: \.folder))
        let text = try XCTUnwrap(owner.items.values.first(where: { !$0.folder }))
        let dir = folder.url
        try Data().write(to: dir.appending(path: ".hidden"))
        try FileManager.default.createDirectory(at: dir.appending(path: "inner"), withIntermediateDirectories: false)
        try Data().write(to: dir.appending(path: "inner/secret"))
        func source(_ item: DesktopItem) throws -> DesktopPreviewSource {
            try XCTUnwrap(DesktopPreviewSource(item, root: owner.root, identity: owner.rootIdentity, showHidden: false, scale: 2))
        }
        let folderContent = try await source(folder).load()
        XCTAssertEqual(folderContent?.children?.map(\.name), ["inner"])
        let original = try source(text)
        try Data(String(repeating: "中文", count: 10_000).utf8).write(to: text.url)
        let stale = await original.load()
        XCTAssertNil(stale)
        let content = try await source(text).load()
        XCTAssertEqual(content?.text?.count, 1500)
        try FileManager.default.removeItem(at: text.url)
        try FileManager.default.createSymbolicLink(at: text.url, withDestinationURL: dir)
        XCTAssertNil(DesktopPreviewSource(text, root: owner.root, identity: owner.rootIdentity, showHidden: false, scale: 2))
    }
}

extension DesktopV3Tests {
    @MainActor
    func testApplyKeepsWallpaperPickerAndCropWithoutChangingSystem() async throws {
        let owner = try fixture()
        let screen = try XCTUnwrap(NSScreen.screens.first)
        var settings = owner.settings
        settings.display = DesktopDisplay.id(screen)
        XCTAssertTrue(owner.persist(settings))
        let picker = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 120, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        picker.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        picker.ignoresMouseEvents = true
        owner.settingsWindow = picker
        owner.preferencesTab = 2
        picker.orderFrontRegardless()
        defer { owner.wallpaperSession = UUID(); picker.orderOut(nil) }
        let crop = DesktopCrop(zoom: 1.2)
        var result: URL?
        try await owner.applyWallpaper(nil, crop: crop, to: screen) { url, target in
            XCTAssertEqual(screen, target)
            result = url
        }
        XCTAssertNotNil(result)
        XCTAssertEqual(owner.wallpapers.current(settings.display), result)
        XCTAssertEqual(try owner.wallpapers.history().displays[settings.display]?.crop.zoom, 1.2)
        XCTAssertTrue(picker.isVisible)
        XCTAssertEqual(owner.preferencesTab, 2)
    }

    @MainActor
    func testHoverSwitchingCancellationAndEscape() async throws {
        let owner = try fixture(4)
        var settings = owner.settings
        settings.hover.delay = 150
        XCTAssertTrue(owner.persist(settings))
        let window = try XCTUnwrap(owner.surface)
        window.ignoresMouseEvents = true
        window.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.orderFrontRegardless()
        defer { owner.hoverPreview.reset(); window.orderOut(nil) }
        let board = window.board
        board.reload()
        let section = try XCTUnwrap(board.sections.first { $0.group.id == DesktopGroup.inbox })
        func move(_ index: Int) {
            let r = section.rect(index)
            board.updateHover(CGPoint(x: r.midX, y: r.midY))
        }
        move(0)
        move(1)
        XCTAssertNil(owner.hoverPreview.presentedID)
        for _ in 0..<50 where owner.hoverPreview.presentedID == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(owner.hoverPreview.presentedID, section.entries[1].id)
        let card = try XCTUnwrap(window.childWindows?.first)
        XCTAssertGreaterThan(card.frame.width, 200)
        XCTAssertGreaterThan(card.frame.height, 40)
        XCTAssertFalse(card.canBecomeKey)
        XCTAssertTrue(card.ignoresMouseEvents)
        move(2)
        for _ in 0..<50 where owner.hoverPreview.presentedID != section.entries[2].id {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(owner.hoverPreview.presentedID, section.entries[2].id)
        XCTAssertTrue(owner.hoverPreview.escape())
        move(2)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(owner.hoverPreview.presentedID)
        move(3)
        board.cancelTransient()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(owner.hoverPreview.presentedID)
    }
}

extension DesktopV3Tests {
    @MainActor
    func testImageAndPDFPreviewsUseBoundedThumbnails() async throws {
        let owner = try fixture(0)
        var box = CGRect(x: 0, y: 0, width: 900, height: 600)
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 900, height: 600, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.fill(box)
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(bitmap.makeImage()))
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: owner.root.appending(path: "sample.png"))
        let pdf = try XCTUnwrap(CGContext(owner.root.appending(path: "sample.pdf") as CFURL, mediaBox: &box, nil))
        for _ in 0..<2 {
            pdf.beginPDFPage(nil)
            pdf.fill(box)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let index = try DesktopIndex.read(owner.root, mounts: false, internalDisks: false)
        XCTAssertEqual(index.entries.count, 2)
        for item in index.entries {
            let source = try XCTUnwrap(DesktopPreviewSource(item, root: owner.root, identity: index.identity,
                                                           showHidden: false, scale: 2))
            let result = await source.load()
            let thumb = try XCTUnwrap(result?.image)
            XCTAssertLessThanOrEqual(thumb.width, 688)
            XCTAssertGreaterThan(thumb.width, thumb.height)
            XCTAssertTrue(result?.details.contains(item.url.pathExtension == "png" ? "900 × 600" : "2 页") == true)
        }
    }
}
