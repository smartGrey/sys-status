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
        let owner = makeTestDesktop(url: base.appending(path: "settings"), root: root)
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
    func testMarqueeEdgeScrollRetainsOffscreenRowsAndPausesAcrossGroups() throws {
        let owner = try fixture(64)
        let window = try XCTUnwrap(owner.surface)
        let board = window.board
        let other = DesktopGroup(name: "另一组")
        let ids = try XCTUnwrap(owner.organization.group(DesktopGroup.inbox)).items
        owner.change {
            $0.groups.append(other)
            $0.columns[1].append(other.id)
            $0.put(Array(ids.suffix(32)), in: other.id)
        }
        board.area = CGRect(x: 0, y: 0, width: 1400, height: 480)
        board.reload()
        board.scrollTo(board.sections[0], value: 0)
        board.scrollTo(board.sections[1], value: 0)
        board.reload()
        let a = board.sections[0]
        let b = board.sections[1]
        let start = CGPoint(x: a.body.minX - 3, y: a.body.minY + 8)
        let bottom = CGPoint(x: a.body.midX, y: a.body.maxY + 3)
        func mouse(_ kind: NSEvent.EventType, _ point: CGPoint, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: board.convert(point, to: nil),
                modifierFlags: flags, timestamp: 1, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
        }
        board.selection = [ids.last!]
        board.mouseDown(with: try mouse(.leftMouseDown, start))
        board.mouseDragged(with: try mouse(.leftMouseDragged, bottom))
        let since = try XCTUnwrap(board.marqueeSession?.edge).since
        let count = board.selection.count
        XCTAssertFalse(board.selection.contains(ids.last!))
        board.advanceMarquee(at: since + 0.15)
        XCTAssertEqual(board.sections[0].offset, 0)
        for i in 1...30 { board.advanceMarquee(at: since + 0.2 + Double(i) / 60) }
        XCTAssertGreaterThan(board.sections[0].offset, DesktopLayout.row)
        XCTAssertTrue(board.selection.contains(a.entries[0].id))
        XCTAssertGreaterThan(board.selection.count, count)
        let offset = board.sections[0].offset
        board.mouseDragged(with: try mouse(.leftMouseDragged, .init(x: b.body.midX, y: bottom.y)))
        XCTAssertTrue(board.selection.contains(b.entries[0].id))
        XCTAssertNil(board.edgeTimer)
        board.advanceMarquee(at: since + 1)
        XCTAssertEqual(board.sections[0].offset, offset)
        XCTAssertEqual(board.sections[1].offset, 0)
        board.mouseDragged(with: try mouse(.leftMouseDragged, bottom))
        let resumed = try XCTUnwrap(board.marqueeSession?.edge).since
        board.advanceMarquee(at: resumed + 0.1)
        XCTAssertEqual(board.sections[0].offset, offset)
        board.advanceMarquee(at: resumed + 0.3)
        XCTAssertGreaterThan(board.sections[0].offset, offset)
        XCTAssertFalse(board.selection.contains(b.entries[0].id))
        let top = CGPoint(x: a.body.midX, y: a.body.minY + 2)
        board.mouseDragged(with: try mouse(.leftMouseDragged, top))
        XCTAssertLessThan(board.selection.count, count)
        let reversing = try XCTUnwrap(board.marqueeSession?.edge).since
        for i in 1...8 { board.advanceMarquee(at: reversing + 0.2 + Double(i) / 60) }
        XCTAssertLessThanOrEqual(board.sections[0].offset, offset + 1)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 2, windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(board.handleKey(escape))
        XCTAssertEqual(board.selection, [ids.last!])
        XCTAssertNil(board.edgeTimer)
        board.mouseDown(with: try mouse(.leftMouseDown, start, flags: .command))
        board.mouseDragged(with: try mouse(.leftMouseDragged, bottom, flags: .command))
        board.mouseUp(with: try mouse(.leftMouseUp, bottom, flags: .command))
        XCTAssertTrue(board.selection.contains(ids.last!))
        XCTAssertGreaterThan(board.selection.count, 1)
        XCTAssertNil(board.edgeTimer)
        XCTAssertNil(board.marqueeSession)
    }

    @MainActor
    func testQuickMarqueeUsesPanelOffsetAndStopsAtEnd() throws {
        let owner = try fixture(25)
        owner.panelGroup = DesktopGroup.inbox
        let board = DesktopBoard(owner: owner, quick: true)
        board.reload()
        let s = try XCTUnwrap(board.sections.first { $0.group.id == DesktopGroup.inbox })
        board.down = CGPoint(x: s.body.minX - 2, y: s.body.minY + 2)
        board.marqueeSession = DesktopMarquee(board: board, additive: false)
        board.dragPoint = CGPoint(x: s.body.midX, y: board.boardBounds.maxY - 1)
        board.refreshMarquee(now: 0)
        XCTAssertNotNil(board.edgeTimer)
        for _ in 0..<180 { board.advanceMarquee(at: 1) }
        XCTAssertEqual(board.panelOffset, board.panelHeight - board.boardBounds.height)
        XCTAssertEqual(board.selection, Set(s.entries.map(\.id)))
        XCTAssertNil(board.edgeTimer)
        board.cancelTransient()
        XCTAssertNil(board.marquee)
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
        let handle = try XCTUnwrap(board.handles.first?.regions.first)
        var calls = 0
        board.wallpaper.read = { _ in .covered([10]) }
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
    func testColumnResizeNeedsAnAdjacentCardButShowsFullGuide() throws {
        let owner = try fixture()
        owner.change { $0.place(DesktopGroup.search, in: 1, before: nil, atBottom: true) }
        let window = try XCTUnwrap(owner.surface)
        let board = window.board
        board.area = CGRect(x: 0, y: 0, width: 1500, height: 900)
        board.reload()
        let box = board.boardBounds
        let handle = try XCTUnwrap(board.handles.first { $0.index == 0 })
        XCTAssertFalse(board.handles.contains { $0.index == 2 }) // Two empty columns.
        let top = CGPoint(x: handle.guide.midX, y: box.minY + 20)
        let middle = CGPoint(x: top.x, y: box.midY)
        let bottom = CGPoint(x: top.x, y: box.maxY - 20)
        for point in [top, bottom] {
            board.updateHover(point)
            XCTAssertEqual(board.resizeGuide?.height, box.height)
            XCTAssertTrue(board.backgroundCursor(at: point) === NSCursor.columnResize)
        }
        board.updateHover(middle)
        XCTAssertNil(board.resizeGuide)
        XCTAssertNil(board.backgroundCursor(at: middle))
        XCTAssertFalse(handle.regions.contains { $0.contains(middle) })
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: board.convert(point, to: nil), modifierFlags: [], timestamp: 1,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        var toggles = 0
        board.wallpaper.read = { _ in .covered([10]) }
        board.toggleSystemDesktop = { toggles += 1 }
        board.mouseDown(with: try mouse(.leftMouseDown, middle))
        XCTAssertNil(board.resize)
        board.mouseUp(with: try mouse(.leftMouseUp, middle))
        XCTAssertEqual(toggles, 1)

        board.mouseDown(with: try mouse(.leftMouseDown, top))
        let end = CGPoint(x: middle.x + 20, y: middle.y)
        board.mouseDragged(with: try mouse(.leftMouseDragged, end))
        XCTAssertEqual(board.resizeGuide?.midX, end.x)
        XCTAssertEqual(board.resizeGuide?.height, box.height)
        board.mouseUp(with: try mouse(.leftMouseUp, end))
        XCTAssertNil(board.resizeGuide)
        XCTAssertEqual(toggles, 1)
    }

    @MainActor
    func testAdjustableMaterialDrawsDuringGroupAndSearchDrag() throws {
        let owner = try fixture()
        owner.changeStyle { $0.material = .adjustable; $0.blur = 0 }
        let board = try XCTUnwrap(owner.surface?.board)
        XCTAssertFalse(board.usesNativeGlass)
        let bitmap = try XCTUnwrap(board.bitmapImageRepForCachingDisplay(in: board.bounds))
        for id in [DesktopGroup.inbox, DesktopGroup.search] {
            let title = try XCTUnwrap(board.sections.first { $0.group.id == id }?.title)
            board.downGroup = id
            board.down = CGPoint(x: title.minX + 20, y: title.midY)
            board.dragGroup(to: CGPoint(x: board.boardBounds.midX, y: board.boardBounds.maxY - 10))
            XCTAssertEqual(board.draggingGroup, id)
            XCTAssertNotNil(board.groupPreview)
            // Render mid-animation even when Reduce Motion disables the timer.
            board.ease = 0.5
            board.cacheDisplay(in: board.bounds, to: bitmap)
            board.resetPointer()
        }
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
        XCTAssertTrue(board.backgroundCursor(at: icon) === NSCursor.openHand)
        XCTAssertTrue(board.backgroundCursor(at: center(field.searchTextBounds)) === NSCursor.iBeam)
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
        owner.changeStyle { $0.material = .adjustable; $0.blur = 0 }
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
        // Moving the insertion marker animates the board without lifting a group.
        board.animateLayout()
        board.ease = 0.5
        let bitmap = try XCTUnwrap(board.bitmapImageRepForCachingDisplay(in: s.body))
        board.cacheDisplay(in: s.body, to: bitmap)
        board.clearDrop()
        XCTAssertNil(board.lockedDrop)
    }

    @MainActor
    func testPanelSizeAndScreenPolicy() throws {
        let owner = try fixture()
        let screen = try XCTUnwrap(NSScreen.main)
        let anchor = CGRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 20, height: 22)
        let panel = try XCTUnwrap(owner.panelContent.show(anchor, screen, false))
        XCTAssertTrue(panel.styleMask.contains(.resizable))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        let quick = try XCTUnwrap(owner.quickBoard)
        let field = quick.search
        let icon = field.searchButtonBounds
        XCTAssertNil(quick.backgroundCursor(at: field.convert(CGPoint(x: icon.midX, y: icon.midY), to: quick)))
        XCTAssertTrue(quick.backgroundCursor(at: CGPoint(x: field.frame.midX, y: field.frame.midY)) === NSCursor.iBeam)
        let chrome = try XCTUnwrap(panel.contentView as? PanelChrome)
        let header = try XCTUnwrap(chrome.subviews.compactMap { $0 as? TrackedPanelDragView }.first)
        XCTAssertTrue(header.backgroundCursor(at: CGPoint(x: 40, y: 20)) === NSCursor.openHand)
        let pin = chrome.pin.frame
        XCTAssertNil(header.backgroundCursor(at: header.convert(CGPoint(x: pin.midX, y: pin.midY), from: chrome)))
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
            let layout = DesktopPreviewLayout(preset: .roomy, group: group, screen: area, scale: 2)
            let rect = layout.placement(CGSize(width: 344, height: 280), group: group,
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
        let folderContent = try await source(folder).load(childLimit: 10)
        XCTAssertEqual(folderContent?.listing?.children.map(\.name), ["inner"])
        let original = try source(text)
        try Data(String(repeating: "中文", count: 10_000).utf8).write(to: text.url)
        let stale = await original.load(childLimit: 0)
        XCTAssertNil(stale)
        let content = try await source(text).load(childLimit: 0)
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
            let result = await source.load(childLimit: 0)
            let thumb = try XCTUnwrap(result?.image)
            XCTAssertLessThanOrEqual(thumb.width, 688)
            XCTAssertGreaterThan(thumb.width, thumb.height)
            XCTAssertTrue(result?.details.contains(item.url.pathExtension == "png" ? "900 × 600" : "2 页") == true)
        }
    }
}

extension DesktopV3Tests {
    func testExposureRequiresLocalWindowAndCorroboratesShowDesktop() {
        let screen = CGRect(x: -1652, y: -1083, width: 1652, height: 1083)
        func window(_ id: Int, _ frame: CGRect, pid: Int = 1, layer: Int = 0, alpha: Double = 1,
                    visible: Bool = true) -> [String: Any] {
            [kCGWindowNumber as String: NSNumber(value: id), kCGWindowOwnerPID as String: NSNumber(value: pid),
             kCGWindowLayer as String: layer, kCGWindowBounds as String: frame.dictionaryRepresentation,
             kCGWindowAlpha as String: alpha, kCGWindowIsOnscreen as String: visible]
        }
        func resolve(_ list: [[String: Any]]) -> DesktopExposure {
            .classify(list, display: screen, ownPID: 2, manager: 3)
        }
        let app = window(10, screen)
        let moved = window(10, screen.offsetBy(dx: -1640, dy: 22))
        let border = window(30, screen, pid: 3, layer: 18)
        let elsewhere = screen.offsetBy(dx: screen.width, dy: screen.height)
        XCTAssertEqual(resolve([app]), .covered([10]))
        XCTAssertEqual(resolve([moved]), .clear)
        XCTAssertEqual(resolve([border]), .clear)
        XCTAssertEqual(resolve([border, moved]), .revealed([10]))
        XCTAssertEqual(resolve([border, app]), .unknown)
        XCTAssertEqual(resolve([window(30, elsewhere, pid: 3, layer: 18), moved]), .clear)
        XCTAssertEqual(resolve([window(30, screen, layer: 18), moved]), .clear)
        XCTAssertEqual(resolve([window(1, screen, pid: 2), window(2, elsewhere), window(3, screen, alpha: 0),
                                window(4, screen, layer: 3), window(5, screen, visible: false),
                                window(6, CGRect(x: -300, y: -300, width: 64, height: 64))]), .clear)
        XCTAssertEqual(resolve([window(20, screen.offsetBy(dx: screen.width - 130, dy: 0)), app]), .covered([10, 20]))
    }

    @MainActor
    func testWallpaperPreservesSelectionUntilReleaseAndAcrossWindowToggles() throws {
        let owner = try fixture()
        let window = try XCTUnwrap(owner.surface)
        let board = window.board
        board.reload()
        let group = try XCTUnwrap(board.sections.first { $0.group.id == DesktopGroup.inbox })
        let first = group.entries[0].id
        let second = group.entries[1].id
        let blank = CGPoint(x: board.boardBounds.midX, y: board.viewport.minY + 2)
        var toggles = 0
        board.wallpaper.read = { _ in .covered([11]) }
        board.toggleSystemDesktop = { toggles += 1 }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, _ time: Double) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: board.convert(point, to: nil), modifierFlags: [], timestamp: time,
                windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        }
        func click(_ time: Double, _ point: CGPoint? = nil) throws {
            board.mouseDown(with: try mouse(.leftMouseDown, point ?? blank, time))
            board.mouseUp(with: try mouse(.leftMouseUp, point ?? blank, time + 0.02))
        }
        board.selection = [first, second]
        board.anchor = first
        board.selectionGroup = group.group.id
        try click(1)
        XCTAssertEqual(toggles, 1)
        XCTAssertEqual(board.selection, [first, second])
        XCTAssertEqual(board.anchor, first)

        board.wallpaper.read = { _ in .revealed([11]) }
        try click(1.15)
        XCTAssertEqual(toggles, 1)
        XCTAssertEqual(board.selection, [first, second])
        try click(1.4, CGPoint(x: group.body.midX, y: group.rect(1).midY))
        XCTAssertEqual(board.selection, [second])
        try click(1.7)
        XCTAssertEqual(toggles, 2)
        XCTAssertEqual(board.selection, [second])

        board.wallpaper.read = { _ in .clear }
        board.mouseDown(with: try mouse(.leftMouseDown, blank, 1.8))
        XCTAssertEqual(board.selection, [second])
        board.mouseUp(with: try mouse(.leftMouseUp, blank, 1.85))
        XCTAssertTrue(board.selection.isEmpty)
        XCTAssertNil(board.anchor)
        XCTAssertNil(board.selectionGroup)
        try click(1.92)
        XCTAssertEqual(toggles, 2)

        board.selection = [first]
        board.wallpaper.read = { _ in .unknown }
        try click(3)
        XCTAssertEqual(board.selection, [first])
        board.wallpaper.read = { _ in .covered([11]) }
        board.mouseDown(with: try mouse(.leftMouseDown, blank, 4))
        board.wallpaper.read = { _ in .revealed([11]) }
        board.mouseUp(with: try mouse(.leftMouseUp, blank, 4.1))
        XCTAssertEqual(toggles, 2)
        XCTAssertEqual(board.selection, [first])

        let dismissal = try mouse(.leftMouseDown, blank, 5)
        board.dismissingPress = dismissal
        board.mouseDown(with: dismissal)
        board.mouseUp(with: try mouse(.leftMouseUp, blank, 5.1))
        XCTAssertEqual(toggles, 2)
        XCTAssertEqual(board.selection, [first])
        try click(5.3)
        XCTAssertEqual(toggles, 3)
        try click(6, CGPoint(x: group.frame.minX + 2, y: group.body.midY))
        XCTAssertTrue(board.selection.isEmpty)
        XCTAssertEqual(toggles, 3)
    }

    @MainActor
    func testMarqueeAcrossHeaderAndDistantWallpaperKeepsDwellAndStopsOnOtherCard() throws {
        let owner = try fixture(60)
        let board = try XCTUnwrap(owner.surface?.board)
        owner.changeStyle { $0.zoom = 110; $0.margin = 26; $0.gap = 16 }
        board.area = CGRect(x: 0, y: 32, width: 1420, height: 540)
        board.reload()
        let section = try XCTUnwrap(board.sections.first { $0.group.id == DesktopGroup.inbox })
        board.scrollTo(section, value: 300)
        board.reload()
        let list = try XCTUnwrap(board.sections.first { $0.group.id == DesktopGroup.inbox })
        let top = CGPoint(x: list.body.midX, y: list.body.minY + 6)
        let title = CGPoint(x: list.title.midX, y: list.title.minY + 1)
        // Cross the empty middle columns without intersecting the recent-files list.
        let far = CGPoint(x: board.viewport.midX, y: board.viewport.minY + 2)
        let bottom = CGPoint(x: far.x, y: board.viewport.maxY - 2)
        let initial = list.offset
        XCTAssertGreaterThan(initial, 0)
        board.down = CGPoint(x: list.body.midX, y: list.body.midY)
        board.marqueeSession = DesktopMarquee(board: board, additive: false)
        func drag(_ point: CGPoint, _ time: TimeInterval) {
            board.dragPoint = point
            board.refreshMarquee(now: time)
        }
        drag(top, 1)
        let near = try XCTUnwrap(board.marqueeSession?.edge).velocity
        XCTAssertLessThan(near, 0)
        drag(title, 1.1)
        let overTitle = try XCTUnwrap(board.marqueeSession?.edge).velocity
        XCTAssertLessThan(overTitle, near)
        drag(far, 1.18)
        XCTAssertEqual(board.marqueeSession?.edge?.since, 1)
        let overWallpaper = try XCTUnwrap(board.marqueeSession?.edge).velocity
        XCTAssertLessThan(overWallpaper, overTitle)
        board.advanceMarquee(at: 1.21)
        XCTAssertEqual(try XCTUnwrap(board.sections.first { $0.group.id == list.group.id }).offset,
                       initial + overWallpaper * 0.01, accuracy: 0.001)
        let other = try XCTUnwrap(board.sections.first { $0.frame.minX > list.frame.maxX })
        drag(CGPoint(x: other.title.midX, y: other.title.midY), 1.3)
        XCTAssertNil(board.edgeTimer)
        drag(far, 1.4)
        XCTAssertEqual(board.marqueeSession?.edge?.since, 1.4)
        drag(bottom, 1.5)
        XCTAssertEqual(board.marqueeSession?.edge?.since, 1.5)
        XCTAssertGreaterThan(try XCTUnwrap(board.marqueeSession?.edge).velocity, 0)
        drag(CGPoint(x: board.bounds.maxX + 1, y: bottom.y), 1.6)
        XCTAssertNil(board.edgeTimer)
        drag(CGPoint(x: far.x, y: board.viewport.minY - 1), 1.7)
        XCTAssertLessThan(try XCTUnwrap(board.marqueeSession?.edge).velocity, overWallpaper)
        drag(CGPoint(x: far.x, y: board.bounds.minY - 1), 1.8)
        XCTAssertNil(board.edgeTimer)
        board.resetPointer()
    }

    @MainActor
    func testMarqueePushAcrossMenuBarAndDock() throws {
        let owner = try fixture(100)
        let board = try XCTUnwrap(owner.surface?.board)
        for zoom in stride(from: 80, through: 180, by: 10) {
            owner.changeStyle { $0.zoom = zoom }
            board.area = board.bounds.insetBy(dx: 20, dy: 36)
            board.reload()
            board.scrollTo(board.sections[0], value: 1200)
            board.reload()
            let list = board.sections[0]
            board.down = CGPoint(x: list.body.midX, y: list.body.midY)
            board.marqueeSession = DesktopMarquee(board: board, additive: false)
            func drag(_ y: CGFloat, _ delta: CGFloat, _ time: TimeInterval) {
                board.dragPoint = CGPoint(x: list.body.midX, y: y)
                board.refreshMarquee(delta: delta, now: time)
            }
            drag(0, -300, 1)
            let top = try XCTUnwrap(board.marqueeSession?.edge)
            XCTAssertEqual(top.push, 0)
            drag(0, -400, 1.1)
            let faster = try XCTUnwrap(board.marqueeSession?.edge)
            XCTAssertEqual(faster.push, 100)
            XCTAssertLessThan(faster.velocity, top.velocity)
            XCTAssertEqual(faster.since, 1)
            board.advanceMarquee(at: 1.3)
            let held = board.sections[0].offset
            XCTAssertEqual(held, list.offset + faster.velocity * 0.05, accuracy: 0.001)
            board.advanceMarquee(at: 1.3)
            XCTAssertEqual(board.sections[0].offset, held)
            XCTAssertEqual(board.marqueeSession?.edge?.velocity, faster.velocity)
            drag(7, 7, 1.4)
            XCTAssertLessThan(try XCTUnwrap(board.marqueeSession?.edge).push, 35)
            drag(14, 7, 1.5)
            XCTAssertEqual(board.marqueeSession?.edge?.push, 0)
            let location = CGPoint(x: board.convert(try XCTUnwrap(board.down), to: nil).x, y: 1)
            let bottom = board.convert(location, from: nil).y
            func pushBottom() throws {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: location,
                    modifierFlags: [], timestamp: 1, windowNumber: try XCTUnwrap(board.window).windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                let cg = try XCTUnwrap(event.cgEvent)
                cg.setIntegerValueField(.mouseEventDeltaY, value: 3000)
                board.mouseDragged(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
            }
            try pushBottom()
            let reverse = try XCTUnwrap(board.marqueeSession?.edge).since
            try pushBottom()
            XCTAssertEqual(board.marqueeSession?.edge?.push, 4 * DesktopLayout.row)
            XCTAssertEqual(board.marqueeSession?.edge?.since, reverse)
            XCTAssertGreaterThan(try XCTUnwrap(board.marqueeSession?.edge).velocity, 0)
            drag(board.bounds.maxY, 1, 1.8)
            XCTAssertNil(board.edgeTimer)
            drag(bottom, 200, 1.9)
            XCTAssertEqual(board.marqueeSession?.edge?.push, 0)
            drag(list.body.midY, -200, 2)
            XCTAssertNil(board.edgeTimer)
            board.resetPointer()
        }
    }

    @MainActor
    func testMarqueeElapsedTimeAndScreenChanges() throws {
        let owner = try fixture(100)
        let board = try XCTUnwrap(owner.surface?.board)
        var offsets: [CGFloat] = []
        for hz in [30, 60, 120] {
            board.scrollTo(board.sections[0], value: 0)
            board.reload()
            let list = board.sections[0]
            board.down = CGPoint(x: list.body.midX, y: list.body.midY)
            board.marqueeSession = DesktopMarquee(board: board, additive: false)
            board.dragPoint = CGPoint(x: list.body.midX, y: list.body.maxY + 10)
            board.refreshMarquee(delta: 1, now: 0)
            for i in 1...hz { board.advanceMarquee(at: 0.2 + Double(i) / Double(hz)) }
            offsets.append(board.sections[0].offset)
            board.resetPointer()
        }
        XCTAssertGreaterThan(offsets[0], 0)
        for offset in offsets { XCTAssertEqual(offset, offsets[0], accuracy: 0.001) }
        var settings = owner.settings
        settings.display = DesktopDisplay.id(try XCTUnwrap(NSScreen.screens.first))
        XCTAssertTrue(owner.persist(settings))
        owner.awake = true
        defer { owner.setAwake(false) }
        board.marqueeSession = DesktopMarquee(board: board, additive: false)
        owner.screensChanged()
        XCTAssertNotNil(board.marqueeSession)
        owner.screensChanged(spaceChanged: true)
        XCTAssertNil(board.marqueeSession)
    }

    @MainActor
    func testMarqueeStartingAboveListScrollsBackToOriginalRowWithoutOvershoot() throws {
        let owner = try fixture(60)
        let window = try XCTUnwrap(owner.surface)
        let board = window.board
        board.area = CGRect(x: 0, y: 0, width: 1400, height: 510)
        board.reload()
        let list = try XCTUnwrap(board.sections.first { $0.group.id == DesktopGroup.inbox })
        board.scrollTo(list, value: 73)
        board.reload()
        let origin = CGPoint(x: list.body.midX, y: board.viewport.minY + 2)
        let lower = CGPoint(x: board.viewport.midX, y: board.viewport.maxY - 3)
        let upper = CGPoint(x: board.viewport.midX, y: board.viewport.minY + 4)
        func mouse(_ kind: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: board.convert(p, to: nil), modifierFlags: [],
                timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        board.wallpaper.read = { _ in .covered([10]) }
        board.toggleSystemDesktop = { XCTFail("Dragging back must never toggle windows") }
        board.mouseDown(with: try mouse(.leftMouseDown, origin))
        board.mouseDragged(with: try mouse(.leftMouseDragged, upper))
        XCTAssertNil(board.edgeTimer)
        board.mouseDragged(with: try mouse(.leftMouseDragged, lower))
        let start = try XCTUnwrap(board.marqueeSession?.edge).since
        for i in 1...10 { board.advanceMarquee(at: start + 0.2 + Double(i) / 60) }
        XCTAssertGreaterThan(try XCTUnwrap(board.sections.first).offset, 73)
        board.mouseDragged(with: try mouse(.leftMouseDragged, upper))
        let reverse = try XCTUnwrap(board.marqueeSession?.edge).since
        XCTAssertFalse(board.selection.isEmpty)
        for i in 1...24 { board.advanceMarquee(at: reverse + 0.2 + Double(i) / 60) }
        XCTAssertEqual(board.sections.first?.offset, 73)
        XCTAssertTrue(board.selection.isEmpty)
        XCTAssertNil(board.edgeTimer)
        board.mouseUp(with: try mouse(.leftMouseUp, origin))
        XCTAssertNil(board.marqueeSession)
    }
}

extension DesktopV3Tests {
    @MainActor
    func testFolderPreviewRanksAllDirectChildrenBeforeTrimming() async throws {
        let owner = try fixture(0, folders: 1)
        let folder = try XCTUnwrap(owner.items.values.first)
        let dir = folder.url
        let manager = FileManager.default
        for name in ["File 10.txt", "File 2.txt", ".hidden", ".DS_Store"] {
            try Data().write(to: dir.appending(path: name))
        }
        for name in ["Dir 10", "Dir 2", "App.app"] {
            let child = dir.appending(path: name)
            try manager.createDirectory(at: child, withIntermediateDirectories: false)
            try Data().write(to: child.appending(path: "nested"))
        }
        try manager.createSymbolicLink(at: dir.appending(path: "Alias"), withDestinationURL: dir.appending(path: "Dir 2"))
        func read(_ limit: Int, hidden: Bool = false) async throws -> DesktopPreviewListing {
            let source = try XCTUnwrap(DesktopPreviewSource(folder, root: owner.root, identity: owner.rootIdentity,
                                                           showHidden: hidden, scale: 2))
            let result = await source.load(childLimit: limit)
            return try XCTUnwrap(result?.listing)
        }
        let all = try await read(30)
        XCTAssertEqual(all.children.map(\.name), ["Dir 2", "Dir 10", "Alias", "App.app", "File 2.txt", "File 10.txt"])
        XCTAssertEqual(all.children.filter(\.folder).map(\.name), ["Dir 2", "Dir 10"])
        let limited = try await read(2)
        XCTAssertEqual(limited.count, 6)
        XCTAssertEqual(limited.children.map(\.name), ["Dir 2", "Dir 10"])
        let hidden = try await read(30, hidden: true)
        XCTAssertEqual(hidden.count, 7)
        XCTAssertTrue(hidden.children.contains { $0.name == ".hidden" })
        XCTAssertFalse(hidden.children.contains { $0.name == ".DS_Store" })
    }

    func testFolderPreviewBoundedPrefixIsIndependentOfEnumerationOrder() {
        let input = (1...1500).map { DesktopPreviewChild(name: "项目 \($0)", folder: $0.isMultiple(of: 3)) }
        var forward = DesktopPreviewListing(limit: 32)
        var backward = DesktopPreviewListing(limit: 32)
        for child in input { forward.insert(child) }
        for child in input.reversed() { backward.insert(child) }
        XCTAssertEqual(forward.count, 1500)
        XCTAssertEqual(backward.children.map(\.name), forward.children.map(\.name))
        XCTAssertEqual(forward.children.map(\.name), (1...32).map { "项目 \($0 * 3)" })
    }

    @MainActor
    func testFolderPreviewUsesFullHeightBeforeReservingRemainder() throws {
        let owner = try fixture(0, folders: 1)
        let item = try XCTUnwrap(owner.items.values.first)
        let layout = DesktopPreviewLayout(preset: .roomy, group: .zero,
            screen: CGRect(x: -1651, y: 0, width: 1651, height: 1083), scale: 2)
        let height = layout.maxHeight
        XCTAssertEqual(height, 758)
        func card(_ count: Int, item: DesktopItem) -> DesktopHoverCard {
            var listing = DesktopPreviewListing(limit: DesktopHoverCard.candidateLimit(height: height))
            for i in 0..<count { listing.insert(.init(name: "File \(i)", folder: false)) }
            return DesktopHoverCard(item: item, content: .init(details: ["文件夹"], listing: listing),
                                    icon: NSWorkspace.shared.icon(for: .folder), layout: layout)
        }
        let empty = card(0, item: item).fittedHost(maxHeight: height)
        XCTAssertEqual(empty.rootView.visibleCount, 0)
        let full = card(29, item: item)
        let exact = NSHostingView(rootView: full).fittingSize.height
        XCTAssertEqual(full.fittedHost(maxHeight: exact).rootView.visibleCount, 29)
        let extra = card(30, item: item).fittedHost(maxHeight: exact)
        XCTAssertLessThan(extra.rootView.visibleCount, 29)
        XCTAssertLessThanOrEqual(extra.fittingSize.height, exact)
        let long = DesktopItem(id: item.id, url: owner.root.appending(path: String(repeating: "目录名称", count: 12)),
                               stamp: item.stamp, folder: true, hidden: false, added: item.added, modified: item.modified)
        let large = card(500, item: long)
        let shortScreen = large.fittedHost(maxHeight: 340)
        let tallScreen = large.fittedHost(maxHeight: height)
        XCTAssertGreaterThan(shortScreen.rootView.visibleCount, 0)
        XCTAssertLessThan(shortScreen.rootView.visibleCount, tallScreen.rootView.visibleCount)
        XCTAssertLessThanOrEqual(shortScreen.fittingSize.height, 340)
        XCTAssertLessThanOrEqual(tallScreen.fittingSize.height, height)
        XCTAssertEqual(tallScreen.rootView.remainingCount, 500 - tallScreen.rootView.visibleCount)
    }

    @MainActor
    func testHoverMaterialMaskKeepsAllCornersTransparentOnResize() throws {
        let panel = HoverPanel()
        let material = try XCTUnwrap(panel.contentView as? NSVisualEffectView)
        XCTAssertTrue(panel.hasShadow)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertTrue(material.layer?.masksToBounds == true)
        let mask = try XCTUnwrap(material.maskImage)
        XCTAssertGreaterThanOrEqual(mask.capInsets.left, try XCTUnwrap(material.layer?.cornerRadius))
        for size in [CGSize(width: 284, height: 758), CGSize(width: 344, height: 120)] {
            panel.setContentSize(size)
            let image = NSImage(size: size, flipped: false) { bounds in
                mask.draw(in: bounds)
                return true
            }
            let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            for x in [1, rep.pixelsWide - 2] {
                for y in [1, rep.pixelsHigh - 2] {
                    XCTAssertEqual(rep.colorAt(x: x, y: y)?.alphaComponent, 0)
                }
            }
            XCTAssertEqual(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.alphaComponent, 1)
        }
    }
}
