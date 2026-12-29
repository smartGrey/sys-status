import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
final class DesktopInteractionTests: XCTestCase {
    private func fixture(_ count: Int = 8, onError: (@MainActor (Error) -> Void)? = nil) throws -> DesktopAssistantController {
        let base = try temporaryDirectory()
        let root = base.appending(path: "Desktop")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for i in 0..<count { try Data("file \(i)".utf8).write(to: root.appending(path: "row-\(i).txt")) }
        let operations = DesktopFileOperations(journal: base.appending(path: "journal"), desktopRoot: root) { source in
            let url = base.appending(path: UUID().uuidString)
            try FileManager.default.moveItem(at: source, to: url)
            return url
        }
        let owner = DesktopAssistantController(
            url: base.appending(path: "settings"), root: root, presentDesktop: false, operations: operations
        ) { error in
            if let onError { onError(error) } else { XCTFail(error.localizedDescription) }
        }
        var settings = owner.settings
        settings.showDisks = false
        settings.hover.delay = 150
        XCTAssertTrue(owner.persist(settings))
        owner.setEnabled(true)
        owner.apply(try DesktopIndex.read(root, mounts: false, internalDisks: false))
        let window = DesktopWindow(owner: owner, screen: try XCTUnwrap(NSScreen.screens.first))
        owner.surface = window
        window.board.area = CGRect(x: 0, y: 0, width: 1600, height: 900)
        window.board.reload()
        return owner
    }

    private func mouse(_ type: NSEvent.EventType, _ board: DesktopBoard, _ point: CGPoint,
                       flags: NSEvent.ModifierFlags = [], clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: board.convert(point, to: nil), modifierFlags: flags, timestamp: 1,
            windowNumber: board.window?.windowNumber ?? 0, context: nil, eventNumber: 1, clickCount: clicks, pressure: 1))
    }

    private func click(_ board: DesktopBoard, _ point: CGPoint, flags: NSEvent.ModifierFlags = [], clicks: Int = 1) throws {
        board.mouseDown(with: try mouse(.leftMouseDown, board, point, flags: flags, clicks: clicks))
        board.mouseUp(with: try mouse(.leftMouseUp, board, point, flags: flags, clicks: clicks))
    }

    private func key(_ board: DesktopBoard, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 2, windowNumber: board.window?.windowNumber ?? 0,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        if board.controller?.hoverPreview.consume(event) != true { XCTAssertTrue(board.handleKey(event)) }
    }

    private func section(_ board: DesktopBoard, _ id: String = DesktopGroup.inbox) throws -> DesktopSection {
        try XCTUnwrap(board.sections.first { $0.group.id == id })
    }

    func testHorizontalScrollingOnlyForOverflowColumns() throws {
        let owner = try fixture()
        let board = try XCTUnwrap(owner.surface?.board)
        owner.changeStyle { $0.margin = 12; $0.gap = 10 }
        board.area = CGRect(x: 0, y: 34, width: 1663, height: 1083)
        board.reload()
        XCTAssertEqual(board.columns.count, 5)
        XCTAssertEqual(board.width, board.boardBounds.width)

        // A short viewport forces the search and recent groups into separate columns.
        board.area.size.height = 110
        board.horizontal = 10_000
        board.reload()
        XCTAssertEqual(board.columns.count, 6)
        XCTAssertGreaterThan(board.horizontal, 0)
        let last = try XCTUnwrap(board.columns.last)
        XCTAssertEqual(last.frame.maxX - board.horizontal, board.boardBounds.maxX, accuracy: 0.001)

        board.area.size.height = 1083
        board.reload()
        XCTAssertEqual(board.horizontal, 0)
        XCTAssertEqual(board.width, board.boardBounds.width)
    }

    func testScrollThumbStaysBetweenRowsAndRoundedCardEdge() throws {
        let owner = try fixture(60)
        let board = try XCTUnwrap(owner.surface?.board)
        for zoom in [80, 100, 130, 180] {
            owner.changeStyle { $0.zoom = zoom }
            var s = try section(board)
            s.frame.size.height = 320
            for radius: CGFloat in [0, 22, 36] {
                s.offset = 0
                let top = try XCTUnwrap(s.scrollThumb(cornerRadius: radius))
                XCTAssertEqual(top.minY, s.body.minY, accuracy: 0.01)
                XCTAssertGreaterThan(top.minX, s.rect(0).maxX)
                XCTAssertEqual(top.minX - s.body.maxX, s.frame.maxX - top.maxX, accuracy: 0.01)
                s.offset = s.maxOffset
                let bottom = try XCTUnwrap(s.scrollThumb(cornerRadius: radius))
                XCTAssertEqual(bottom.maxY, min(s.body.maxY, s.frame.maxY - radius), accuracy: 0.01)
                XCTAssertEqual(bottom.width, top.width)
                XCTAssertGreaterThan(bottom.minY, top.minY)
            }
            s.frame.size.height = s.rows.height + DesktopLayout.header + 9
            XCTAssertNil(s.scrollThumb(cornerRadius: 22))
        }
    }

    func testTitleSeparatesTextCountBlankAndDrag() throws {
        let owner = try fixture()
        let board = try XCTUnwrap(owner.surface?.board)
        let group = DesktopGroup(name: "工作")
        owner.change { $0.groups.append(group); $0.columns[1].append(group.id) }
        let s = try section(board, group.id)
        let name = board.editableName(s)
        let label = CGPoint(x: name.midX, y: name.midY)
        let count = CGPoint(x: name.maxX + 10, y: name.midY)
        let blank = CGPoint(x: s.controlsX - 6, y: name.midY)
        XCTAssertTrue(board.backgroundCursor(at: label) === NSCursor.iBeam)
        XCTAssertTrue(board.backgroundCursor(at: count) === NSCursor.pointingHand)
        try click(board, blank)
        XCTAssertNil(board.editing)
        XCTAssertTrue(try section(board, group.id).group.collapsed)
        try click(board, count)
        XCTAssertFalse(try section(board, group.id).group.collapsed)
        try click(board, label)
        XCTAssertNotNil(board.editing)
        board.endEditing(commit: false)
        board.mouseDown(with: try mouse(.leftMouseDown, board, blank))
        board.mouseDragged(with: try mouse(.leftMouseDragged, board, CGPoint(x: blank.x, y: blank.y + 8)))
        XCTAssertEqual(board.draggingGroup, group.id)
        board.mouseUp(with: try mouse(.leftMouseUp, board, blank))
        XCTAssertNil(board.editing)
        XCTAssertFalse(try section(board, group.id).group.collapsed)

        owner.changeStyle { $0.zoom = 130 }
        owner.change { $0.edit(group.id) { $0.name = String(repeating: "很长的名称", count: 12) } }
        let long = try section(board, group.id)
        XCTAssertEqual(board.editableName(long).maxX, long.controlsX - 34, accuracy: 0.01)
        let recent = try section(board, DesktopGroup.recent)
        try click(board, CGPoint(x: recent.title.midX, y: recent.title.midY))
        XCTAssertTrue(board.recentExpanded)
        try click(board, CGPoint(x: recent.title.midX, y: recent.title.midY))
        XCTAssertFalse(board.recentExpanded)
    }

    func testArrowsUseDisplayedColumnsSkipClosedGroupsAndKeepHorizontalAim() throws {
        let owner = try fixture(13)
        let board = try XCTUnwrap(owner.surface?.board)
        let ids = try section(board).entries.map(\.id)
        let bottom = DesktopGroup(name: "底部"), short = DesktopGroup(name: "短列"), right = DesktopGroup(name: "右列")
        var closed = DesktopGroup(name: "收起")
        closed.collapsed = true
        owner.change {
            $0.groups += [bottom, short, right, closed]
            $0.columns[0] += [closed.id, bottom.id]
            $0.columns[2] = [short.id]
            $0.columns[3] = [right.id]
            $0.put([ids[4]], in: closed.id)
            $0.put([ids[5], ids[6]], in: bottom.id)
            $0.put([ids[7]], in: short.id)
            $0.put(Array(ids[8...]), in: right.id)
        }
        try key(board, 125)
        XCTAssertEqual(board.anchor, ids[0])
        try key(board, 126)
        XCTAssertEqual(board.anchor, ids[0])
        for _ in 0..<3 { try key(board, 125) }
        XCTAssertEqual(board.anchor, ids[3])
        try key(board, 124)
        XCTAssertEqual(board.anchor, ids[7])
        try key(board, 124)
        XCTAssertEqual(board.anchor, ids[11])
        try key(board, 123)
        try key(board, 123)
        XCTAssertEqual(board.anchor, ids[3])
        try key(board, 125)
        XCTAssertEqual(board.anchor, ids[5])
        XCTAssertEqual(board.selectionGroup, bottom.id)
        try key(board, 125)
        try key(board, 125)
        XCTAssertEqual(board.anchor, ids[6])
        try key(board, 126)
        try key(board, 126)
        XCTAssertEqual(board.anchor, ids[3])
        XCTAssertTrue(try section(board, closed.id).group.collapsed)
    }

    func testRecentIsItsOwnLocationAndShiftSelectionContracts() throws {
        let owner = try fixture()
        let board = try XCTUnwrap(owner.surface?.board)
        let recent = try section(board, DesktopGroup.recent)
        let ids = recent.entries.map(\.id)
        board.selectRow(DesktopRow(section: recent, index: 0))
        try key(board, 125, .shift)
        try key(board, 125, .shift)
        try key(board, 125, .shift)
        try key(board, 123, .shift)
        XCTAssertEqual(board.selection, Set(ids.prefix(3)))
        XCTAssertEqual(board.anchor, ids[2])
        try key(board, 126, .shift)
        XCTAssertEqual(board.selection, Set(ids.prefix(2)))
        try key(board, 126, .shift)
        XCTAssertEqual(board.selection, [ids[0]])
        try key(board, 125)
        XCTAssertEqual(board.selectionGroup, DesktopGroup.recent)
        XCTAssertEqual(board.selection, [ids[1]])
        try key(board, 123)
        XCTAssertEqual(board.selectionGroup, DesktopGroup.inbox)
        XCTAssertEqual(board.selection.count, 1)
    }

    func testPanelArrowsOpenAdjacentGroupAndLeaveSearchLayoutIntact() throws {
        let owner = try fixture(12)
        let extra = DesktopGroup(name: "另一组")
        let last = try XCTUnwrap(owner.organization.group(DesktopGroup.inbox)?.items.last)
        owner.change {
            $0.groups.append(extra)
            $0.columns[1].append(extra.id)
            $0.put([last], in: extra.id)
        }
        let board = DesktopBoard(owner: owner, quick: true)
        owner.quickBoard = board
        board.reload()
        for _ in 0..<4 { try key(board, 125) }
        XCTAssertEqual(owner.panelGroup, DesktopGroup.inbox)
        XCTAssertEqual(board.focusedRow?.index, 0)
        try key(board, 126, .shift)
        XCTAssertEqual(owner.panelGroup, DesktopGroup.inbox)
        try key(board, 126)
        XCTAssertEqual(owner.panelGroup, DesktopGroup.recent)
        XCTAssertEqual(board.focusedRow?.index, 11)
        XCTAssertTrue(board.boardBounds.contains(try XCTUnwrap(board.focusedRow).rect))
        try key(board, 125)
        let inbox = try section(board)
        board.selectRow(.init(section: inbox, index: inbox.entries.count - 1))
        try key(board, 125)
        XCTAssertEqual(owner.panelGroup, extra.id)
        XCTAssertEqual(board.selection, [last])
        board.search.stringValue = "row-"
        board.reload()
        try key(board, 126)
        XCTAssertEqual(board.selectionGroup, DesktopGroup.inbox)
        XCTAssertEqual(owner.panelGroup, extra.id)
        try key(board, 124)
        XCTAssertEqual(board.selectionGroup, DesktopGroup.inbox)
    }
}

extension DesktopInteractionTests {
    func testDeleteAdvancesFromLastActionAndStopsAtEmptyGroup() async throws {
        let owner = try fixture(7)
        owner.awake = true
        defer { owner.stop() }
        let board = try XCTUnwrap(owner.surface?.board)
        let ids = try section(board).entries.map(\.id)
        let extra = DesktopGroup(name: "保留")
        owner.change {
            $0.groups.append(extra)
            $0.columns[0].append(extra.id)
            $0.put([ids[6]], in: extra.id)
        }
        let s = try section(board)
        try click(board, CGPoint(x: s.body.midX, y: s.rect(1).midY))
        try click(board, CGPoint(x: s.body.midX, y: s.rect(4).midY), flags: .command)
        XCTAssertEqual(board.selection, [ids[1], ids[4]])
        try key(board, 51, .command)
        try await waitUntil { !owner.busy }
        XCTAssertEqual(board.selection, [ids[5]])
        XCTAssertEqual(board.focusedRow?.index, 3)
        try key(board, 51, .command)
        try await waitUntil { !owner.busy }
        XCTAssertEqual(board.selection, [ids[3]])
        try key(board, 126, .shift)
        try key(board, 126, .shift)
        try key(board, 51, .command)
        try await waitUntil { !owner.busy }
        XCTAssertTrue(board.selection.isEmpty)
        XCTAssertNil(board.anchor)
        XCTAssertNil(board.selectionGroup)
        XCTAssertNotNil(owner.items[ids[6]])
    }

    func testDeletionDoesNotStealSelectionAndDoesNotAdvanceAnotherBoard() async throws {
        let owner = try fixture(6)
        owner.awake = true
        defer { owner.stop() }
        let board = try XCTUnwrap(owner.surface?.board)
        let panel = DesktopBoard(owner: owner, quick: true)
        owner.quickBoard = panel
        owner.panelGroup = DesktopGroup.inbox
        panel.reload()
        let ids = try section(board).entries.map(\.id)
        try key(board, 125)
        try key(panel, 125)
        try key(board, 51, .command)
        XCTAssertTrue(owner.busy)
        board.selectRow(.init(section: try section(board), index: 4))
        try await waitUntil { !owner.busy }
        XCTAssertEqual(board.selection, [ids[4]])
        XCTAssertTrue(panel.selection.isEmpty)
        try key(panel, 125)
        try key(panel, 51, .command)
        try await waitUntil { !owner.busy }
        XCTAssertEqual(panel.selection, [ids[2]])
        XCTAssertEqual(board.selection, [ids[4]])
    }

    func testPartialFailurePreservesRemainingSelection() async throws {
        var failure: Error?
        let owner = try fixture(6) { failure = $0 }
        owner.awake = true
        defer { owner.stop() }
        let board = try XCTUnwrap(owner.surface?.board)
        let s = try section(board)
        let failed = 3
        board.selectRow(.init(section: s, index: 0))
        board.selectRow(.init(section: s, index: failed), extend: true)
        try key(board, 51, .command)
        // Change the final source after validation, before the batch starts.
        try Data("changed during deletion".utf8).write(to: s.entries[failed].url)
        try await waitUntil { !owner.busy }
        XCTAssertEqual(board.selection, [s.entries[failed].id])
        XCTAssertEqual(board.focusedRow?.item.name, s.entries[failed].name)
        XCTAssertNotNil(failure)
        XCTAssertNil(owner.items[s.entries[0].id])
    }

    func testSelectionPreviewGridTemporaryHoverEscapeAndDisable() async throws {
        let owner = try fixture()
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let anchor = CGRect(x: screen.frame.midX, y: screen.visibleFrame.maxY, width: 24, height: 22)
        // A nonactivating panel can own the keyboard in a background test runner.
        let window = try XCTUnwrap(owner.panelContent.show(anchor, screen, true))
        let board = try XCTUnwrap(owner.quickBoard)
        board.togglePanel(DesktopGroup.inbox)
        let preview = owner.hoverPreview
        window.ignoresMouseEvents = true
        window.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.makeKeyAndOrderFront(nil)
        defer { owner.panelContent.close() }
        XCTAssertTrue(window.makeFirstResponder(board))
        window.contentView?.layoutSubtreeIfNeeded()
        board.reload()
        let s = try section(board)
        let ids = s.entries.map(\.id)
        try click(board, CGPoint(x: s.body.midX, y: s.rect(0).midY))
        XCTAssertEqual(board.focusedRow?.item.id, ids[0])
        XCTAssertTrue(board.canPreview)
        XCTAssertTrue(window.firstResponder === board)
        XCTAssertTrue(window.isKeyWindow)
        try await waitUntil { preview.presentedID == ids[0] }
        XCTAssertFalse(board.endingInteraction)
        for _ in 0..<5 { try key(board, 125, .shift) }
        try await waitUntil { preview.presentedID == ids[5] }
        XCTAssertEqual(preview.presentedTiles.map(\.id), Array(ids.prefix(4)))
        let panel = try XCTUnwrap(window.childWindows?.first)
        XCTAssertGreaterThan(panel.frame.height, 240)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.canBecomeKey)
        let originalWidth = panel.frame.width
        var preferences = owner.settings
        preferences.hover.size = .compact
        XCTAssertTrue(owner.persist(preferences))
        owner.redraw()
        try await waitUntil { panel.frame.width == min(348, originalWidth) }
        XCTAssertEqual(preview.presentedTiles.map(\.id), Array(ids.prefix(4)))
        let visible = try section(board)
        let pointer = CGPoint(x: visible.body.midX, y: visible.rect(4).midY)
        XCTAssertEqual(board.hoverItem(at: pointer)?.1.id, ids[4])
        board.updateHover(pointer)
        try await waitUntil { preview.showingHover && preview.presentedID == ids[4] }
        XCTAssertEqual(board.selection.count, 6)
        preferences.hover.size = .roomy
        XCTAssertTrue(owner.persist(preferences))
        owner.redraw()
        try await waitUntil { panel.frame.width >= originalWidth && preview.showingHover }
        XCTAssertEqual(preview.presentedID, ids[4])
        board.updateHover(CGPoint(x: -1, y: -1))
        try await waitUntil { preview.presentedTiles.count == 4 }
        board.updateHover(pointer)
        try await waitUntil { preview.showingHover }
        try key(board, 125)
        try await waitUntil { preview.presentedID == ids[6] }
        board.reload()
        board.updateHover(pointer)
        try await Task.sleep(for: .milliseconds(190))
        XCTAssertEqual(preview.presentedID, ids[6])
        try key(board, 53)
        board.reload()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(preview.presentedID)
        XCTAssertEqual(board.selection, [ids[6]])
        try key(board, 53)
        XCTAssertTrue(board.selection.isEmpty)
        try key(board, 125)
        try await waitUntil { preview.presentedID == ids[0] }
        board.focusSearch()
        XCTAssertNil(preview.presentedID)
        board.finishSearch()
        try await waitUntil { preview.presentedID == ids[0] }
        window.orderOut(nil)
        XCTAssertNil(preview.presentedID)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(board))
        try await waitUntil { preview.presentedID == ids[0] }
        var settings = owner.settings
        settings.hover.enabled = false
        XCTAssertTrue(owner.persist(settings))
        board.reload()
        try key(board, 125)
        board.updateHover(pointer)
        try await Task.sleep(for: .milliseconds(190))
        XCTAssertNil(preview.presentedID)
        XCTAssertEqual(board.selection, [ids[1]])
    }
}

extension DesktopInteractionTests {
    func testMarqueeDeletionUsesGroupAtRelease() async throws {
        let owner = try fixture(10)
        owner.awake = true
        defer { owner.stop() }
        let board = try XCTUnwrap(owner.surface?.board)
        let ids = try section(board).entries.map(\.id)
        let second = DesktopGroup(name: "右侧")
        owner.change {
            $0.groups.append(second)
            $0.columns[1].append(second.id)
            $0.put(Array(ids.suffix(5)), in: second.id)
        }
        let left = try section(board)
        let right = try section(board, second.id)
        let start = CGPoint(x: left.body.minX - 2, y: left.rect(0).midY)
        let end = CGPoint(x: right.body.midX, y: right.rect(2).midY)
        board.mouseDown(with: try mouse(.leftMouseDown, board, start))
        board.mouseDragged(with: try mouse(.leftMouseDragged, board, end))
        board.mouseUp(with: try mouse(.leftMouseUp, board, end))
        XCTAssertEqual(board.selection.count, 6)
        XCTAssertEqual(board.selectionGroup, second.id)
        XCTAssertEqual(board.anchor, ids[7])
        try key(board, 51, .command)
        try await waitUntil { !owner.busy }
        XCTAssertEqual(board.selectionGroup, second.id)
        XCTAssertEqual(board.selection, [ids[8]])
    }

    func testArrowsUseExposedRowsAndRevealLongListAcrossFoldedDivider() throws {
        let owner = try fixture(46)
        let board = try XCTUnwrap(owner.surface?.board)
        board.area = CGRect(x: 0, y: 0, width: 1600, height: 370)
        let ids = try section(board).entries.map(\.id)
        let second = DesktopGroup(name: "已滚动")
        owner.change {
            $0.groups.append(second)
            $0.columns[1] = [second.id]
            $0.put(Array(ids.suffix(20)), in: second.id)
            $0.edit(DesktopGroup.inbox) {
                $0.split(before: ids[10], visualOrder: Array(ids.prefix(26)))
                $0.split(before: ids[5], visualOrder: Array(ids.prefix(26)))
                $0.parts[1].folded = true
            }
        }
        board.scrollTo(try section(board, second.id), value: 7 * DesktopLayout.row)
        board.reload()
        try key(board, 125)
        XCTAssertEqual(board.anchor, ids[0])
        try key(board, 124)
        XCTAssertEqual(board.anchor, ids[33])
        try key(board, 123)
        XCTAssertEqual(board.anchor, ids[0])
        for _ in 0..<5 { try key(board, 125) }
        XCTAssertEqual(board.anchor, ids[10])
        for _ in 0..<15 {
            try key(board, 125)
            let row = try XCTUnwrap(board.focusedRow)
            XCTAssertTrue(row.section.body.contains(row.rect))
        }
        XCTAssertEqual(board.anchor, ids[25])
        XCTAssertTrue(try section(board).atBottom)
    }

    func testDeletionFollowsFilteredRowsAndRecentReplacement() async throws {
        let owner = try fixture(8)
        owner.awake = true
        defer { owner.stop() }
        let board = try XCTUnwrap(owner.surface?.board)
        let ids = try section(board).entries.map(\.id)
        let tag = DesktopTag(name: "目标", color: 0)
        owner.change {
            $0.tags.append(tag)
            for id in [ids[1], ids[4], ids[6]] { $0.labels[id] = [tag.id] }
        }
        owner.filtering = tag.id
        owner.redraw()
        try key(board, 125)
        try key(board, 51, .command)
        try await waitUntil { !owner.busy }
        XCTAssertEqual(board.selection, [ids[4]])
        owner.filtering = nil
        owner.redraw()
        let recent = try section(board, DesktopGroup.recent)
        board.selectRow(.init(section: recent, index: 2))
        try key(board, 51, .command)
        try await waitUntil { !owner.busy }
        XCTAssertEqual(board.selection, [recent.entries[3].id])
        XCTAssertEqual(board.selectionGroup, DesktopGroup.recent)
        XCTAssertFalse(board.recentExpanded)
    }
}

extension DesktopInteractionTests {
    private func hoverTrash(_ board: DesktopBoard, _ s: DesktopSection, _ index: Int) throws -> CGPoint {
        let button = try XCTUnwrap(s.trashButton(index, in: board.boardBounds))
        let point = CGPoint(x: button.midX, y: button.midY)
        board.updateHover(point)
        XCTAssertEqual(board.trashHit(at: point)?.item, s.entries[index])
        return point
    }

    func testInlineTrashRepeatsInPlaceAndUndoesOneAtATime() async throws {
        let owner = try fixture(6)
        owner.awake = true
        defer { owner.stop() }
        let board = try XCTUnwrap(owner.surface?.board)
        let s = try section(board)
        let ids = s.entries.map(\.id)
        let point = try hoverTrash(board, s, 1)
        try click(board, point)
        XCTAssertTrue(owner.busy)
        XCTAssertNil(board.trashHit(at: point))
        try await waitUntil { !owner.busy }
        XCTAssertTrue(board.selection.isEmpty)
        XCTAssertNil(owner.items[ids[1]])
        XCTAssertEqual(board.trashHit(at: point)?.item.id, ids[2])
        board.selectRow(.init(section: try section(board), index: 0))
        try click(board, point, clicks: 2)
        try await waitUntil { !owner.busy }
        XCTAssertNil(owner.items[ids[2]])
        XCTAssertEqual(board.selection, [ids[0]])
        try key(board, 6, .command)
        try await waitUntil { !owner.busy }
        XCTAssertNotNil(owner.items[ids[2]])
        XCTAssertNil(owner.items[ids[1]])
        try key(board, 6, .command)
        try await waitUntil { !owner.busy }
        XCTAssertEqual(try section(board).entries.map(\.id), ids)
    }

    func testPanelTrashOnlyRemovesClickedSelectionAndWorksOnFilteredFolders() async throws {
        let owner = try fixture(5)
        owner.awake = true
        defer { owner.stop() }
        let folder = owner.root.appending(path: "文件夹")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        owner.apply(try DesktopIndex.read(owner.root, mounts: false, internalDisks: false))
        let panel = DesktopBoard(owner: owner, quick: true)
        owner.quickBoard = panel
        owner.panelGroup = DesktopGroup.inbox
        panel.search.stringValue = "row-"
        panel.reload()
        let s = try section(panel)
        panel.selectRow(.init(section: s, index: 1))
        panel.selectRow(.init(section: s, index: 3), extend: true)
        try click(panel, hoverTrash(panel, s, 2))
        try await waitUntil { !owner.busy }
        XCTAssertEqual(panel.selection, [s.entries[1].id, s.entries[3].id])
        XCTAssertEqual(panel.anchor, s.entries[3].id)
        XCTAssertNil(owner.items[s.entries[2].id])
        panel.search.stringValue = "文件夹"
        panel.reload()
        let result = try section(panel)
        XCTAssertTrue(result.entries[0].folder)
        try click(panel, hoverTrash(panel, result, 0))
        try await waitUntil { !owner.busy }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(panel.selection.isEmpty)
        owner.undo()
        try await waitUntil { !owner.busy }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    func testInlineTrashUsesClickedRecentOrderWithoutPreselection() async throws {
        let owner = try fixture(6)
        owner.awake = true
        defer { owner.stop() }
        let board = try XCTUnwrap(owner.surface?.board)
        let s = try section(board)
        let recent = try section(board, DesktopGroup.recent)
        let item = recent.entries[2]
        board.selectRow(.init(section: s, index: try XCTUnwrap(s.entries.firstIndex(of: item))))
        let point = try hoverTrash(board, recent, 2)
        XCTAssertEqual(board.view(board, stringForToolTip: 0, point: point, userData: nil), "将原文件「\(item.name)」移到废纸篓")
        board.mouseDown(with: try mouse(.leftMouseDown, board, point))
        XCTAssertEqual(board.selectionGroup, DesktopGroup.inbox)
        board.mouseUp(with: try mouse(.leftMouseUp, board, point))
        try await waitUntil { !owner.busy }
        XCTAssertFalse(try section(board).entries.contains(item))
        XCTAssertEqual(board.selectionGroup, DesktopGroup.recent)
        XCTAssertEqual(board.selection, [recent.entries[3].id])
    }

    func testInlineTrashCancellationAndReplacement() throws {
        let owner = try fixture(4)
        owner.awake = true
        defer { owner.stop() }
        let board = try XCTUnwrap(owner.surface?.board)
        let s = try section(board)
        board.selectRow(.init(section: s, index: 0))
        let point = try hoverTrash(board, s, 1)
        board.mouseDown(with: try mouse(.leftMouseDown, board, point))
        board.mouseDragged(with: try mouse(.leftMouseDragged, board, CGPoint(x: point.x - 35, y: point.y)))
        board.mouseUp(with: try mouse(.leftMouseUp, board, point))
        XCTAssertNil(board.trashPress)
        XCTAssertFalse(owner.busy)
        board.updateHover(point)
        board.mouseDown(with: try mouse(.leftMouseDown, board, point))
        try key(board, 53)
        board.mouseUp(with: try mouse(.leftMouseUp, board, point))
        XCTAssertFalse(owner.busy)
        board.mouseDown(with: try mouse(.leftMouseDown, board, point))
        let url = s.entries[1].url
        try Data("replacement".utf8).write(to: url, options: .atomic)
        board.mouseUp(with: try mouse(.leftMouseUp, board, point))
        XCTAssertFalse(owner.busy)
        XCTAssertEqual(try Data(contentsOf: url), Data("replacement".utf8))
        XCTAssertEqual(board.selection, [s.entries[0].id])
    }

    func testInlineTrashGeometryAndAvailability() throws {
        let owner = try fixture()
        owner.awake = true
        defer { owner.stop() }
        var settings = owner.settings
        settings.hover.enabled = false
        XCTAssertTrue(owner.persist(settings))
        let board = try XCTUnwrap(owner.surface?.board)
        for zoom in [80, 100, 130, 180] {
            owner.changeStyle { $0.zoom = zoom }
            let s = try section(board)
            let point = try hoverTrash(board, s, 1)
            XCTAssertTrue(board.backgroundCursor(at: point) === NSCursor.pointingHand)
            let button = try XCTUnwrap(board.hoveredTrashButton(s, 1))
            XCTAssertEqual(button.width, 26)
            XCTAssertEqual(button.maxX, s.body.maxX - 5)
            XCTAssertEqual(button.midY, s.rect(1).midY)
            let plus = try XCTUnwrap(s.plus(1))
            XCTAssertFalse(button.intersects(plus))
            board.updateHover(CGPoint(x: plus.midX, y: plus.midY))
            XCTAssertEqual(board.plusIndex(s, board.hover), 1)
            XCTAssertNil(board.hoveredTrashButton(s, 1))
            board.updateHover(point)
            board.scrolling = true
            XCTAssertNil(board.trashHit(at: point))
            board.scrolling = false
            owner.protected = true
            XCTAssertNil(board.trashHit(at: point))
            owner.protected = false
        }
    }
}

extension DesktopInteractionTests {
    func testTrashLayoutRendering() throws {
        let owner = try fixture(0)
        owner.awake = true
        defer { owner.stop() }
        let url = owner.root.appending(path: "产品设计评审记录与交互原型·桌面助手第三轮迭代_2026-12-20_v08_重要会议摘要与原始资料归档.pdf")
        try Data().write(to: url)
        owner.apply(try DesktopIndex.read(owner.root, mounts: false, internalDisks: false))
        let item = try XCTUnwrap(owner.items.values.first)
        owner.change {
            $0.tags = [DesktopTag(name: "待评审", color: 0), DesktopTag(name: "项目资料", color: 1)]
            $0.labels[item.id] = $0.tags.map(\.id)
        }
        let panel = DesktopBoard(owner: owner, quick: true)
        owner.quickBoard = panel
        owner.panelGroup = DesktopGroup.inbox
        panel.setFrameSize(NSSize(width: 332, height: 500))
        panel.reload()
        let s = try section(panel)
        panel.selectRow(.init(section: s, index: 0))
        func render(_ rect: CGRect) throws -> [UInt8] {
            let bitmap = try XCTUnwrap(panel.bitmapImageRepForCachingDisplay(in: rect))
            panel.cacheDisplay(in: rect, to: bitmap)
            let bytes = try XCTUnwrap(bitmap.bitmapData)
            let width = bitmap.pixelsWide * bitmap.bitsPerPixel / 8
            return (0..<bitmap.pixelsHigh).flatMap {
                UnsafeBufferPointer(start: bytes + $0 * bitmap.bytesPerRow, count: width)
            }
        }
        let row = s.rect(0)
        let button = try XCTUnwrap(s.trashButton(0, in: panel.boardBounds))
        let (trailing, labels) = row.divided(atDistance: row.maxX - button.minX + 20, from: .maxXEdge)
        let original = try render(labels)
        let end = try render(trailing)
        panel.updateHover(CGPoint(x: row.midX, y: row.midY))
        // The extra transparency layer can round individual color channels by a few levels.
        let hovered = try render(labels)
        XCTAssertEqual(hovered.count, original.count)
        XCTAssertTrue(zip(original, hovered).allSatisfy { abs(Int($0) - Int($1)) <= 5 })
        let faded = try render(trailing)
        XCTAssertTrue(faded != end)
        panel.updateHover(CGPoint(x: button.midX, y: button.midY))
        XCTAssertTrue(try render(trailing) != faded)
        panel.updateHover(CGPoint(x: -1, y: -1))
        XCTAssertTrue(try render(trailing) == end)
    }
}
