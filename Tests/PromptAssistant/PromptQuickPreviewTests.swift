import AppKit
import XCTest
@testable import StatusBarCore

@MainActor
final class PromptQuickPreviewTests: XCTestCase {
    private func press(_ code: UInt16, in query: NSTextView) throws {
        let text = code == 125 ? "\u{F701}" : code == 126 ? "\u{F700}" : "\r"
        query.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: query.window!.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
    }

    func testCommittedSearchPreviewsFirstResultWithoutTakingFocus() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let leaf = PromptEntry(title: "来源", blocks: [.init(text: "注明出处")])
        let child = PromptEntry(title: "周报格式", blocks: [.init(source: leaf.id)])
        let report = PromptEntry(title: "周报", blocks: [.init(text: "# 总结"), .init(source: child.id)])
        owner.document = .init(sort: .manual, entries: [child, report, leaf])
        let panel = PromptQuickPanel(owner: owner)
        defer { panel.dismiss(); owner.stop() }
        panel.alphaValue = 0
        panel.present(on: screen)
        let query = try XCTUnwrap(panel.firstResponder as? NSTextView)
        XCTAssertNil(panel.preview.shown)
        XCTAssertEqual(panel.search.current, child.id)
        query.insertText("来源", replacementRange: query.selectedRange())
        query.setMarkedText("周报", selectedRange: .init(location: 2, length: 0),
                            replacementRange: .init(location: 0, length: 2))
        XCTAssertTrue(query.hasMarkedText())
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(panel.preview.shown)
        XCTAssertEqual(panel.search.current, leaf.id)
        query.unmarkText()
        XCTAssertEqual(panel.search.current, report.id)
        XCTAssertNil(panel.preview.shown)
        try await waitUntil { panel.preview.shown == report.id }
        let card = try XCTUnwrap(panel.childWindows?.first as? HoverPanel)
        XCTAssertTrue(panel.firstResponder === query)
        XCTAssertTrue(card.ignoresMouseEvents)
        XCTAssertFalse(card.canBecomeKey)
        XCTAssertEqual(card.level, panel.level)
        XCTAssertFalse(card.frame.intersects(panel.frame))
        let root = try XCTUnwrap(card.contentView)
        let body = try XCTUnwrap(view(root) { (_: PromptPreviewView) in true })
        XCTAssertEqual(body.manager.references.map(\.ref.path), [["周报格式"], ["周报格式", "来源"]])
        XCTAssertNil(owner.browser.previewTarget)
        XCTAssertTrue(owner.frequency.scores().isEmpty)

        query.insertText("无匹配的内容", replacementRange: .init(location: 0, length: 2))
        XCTAssertNil(panel.search.current)
        XCTAssertNil(panel.preview.shown)
        XCTAssertFalse(card.isVisible)
        query.selectAll(nil)
        query.insertText("来源", replacementRange: query.selectedRange())
        query.selectAll(nil)
        query.deleteBackward(nil)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(query.string.isEmpty)
        XCTAssertNil(panel.preview.shown)
        XCTAssertTrue(panel.childWindows?.isEmpty ?? true)
    }

    func testPointerDwellKeyboardTakeoverAndDismissal() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let a = PromptEntry(title: "A", blocks: [.init(text: "第一条")])
        let b = PromptEntry(title: "B", blocks: [.init(text: "第二条")])
        let c = PromptEntry(title: "C", blocks: [.init(text: "第三条")])
        owner.document = .init(sort: .manual, entries: [a, b, c])
        let panel = PromptQuickPanel(owner: owner)
        defer { panel.dismiss(); owner.stop() }
        panel.alphaValue = 0
        panel.present(on: screen)
        let query = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let root = try XCTUnwrap(panel.contentView)
        func anchor(_ id: UUID) -> NSView? {
            view(root) { (row: PromptRowAnchor.Anchor) in row.key == id as NSUUID }
        }
        func move(to id: UUID?) throws {
            var point = CGPoint(x: 50, y: 290)
            if let id {
                let row = try XCTUnwrap(anchor(id))
                point = row.convert(CGPoint(x: 20, y: row.bounds.midY), to: nil)
            }
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 0, pressure: 0)))
        }
        try await waitUntil { anchor(c.id)?.window === panel }
        try move(to: b.id)
        try move(to: nil)
        try await Task.sleep(for: .milliseconds(420))
        XCTAssertEqual(panel.search.current, a.id)
        XCTAssertNil(panel.preview.shown)
        try move(to: b.id)
        XCTAssertEqual(panel.search.current, a.id)
        try await waitUntil { panel.preview.shown == b.id }
        try move(to: nil)
        XCTAssertEqual(panel.search.current, b.id)
        XCTAssertEqual(panel.preview.shown, b.id)
        let card = try XCTUnwrap(panel.childWindows?.first)
        let top = card.frame.maxY
        try move(to: c.id)
        try await waitUntil { panel.preview.shown == c.id }
        XCTAssertEqual(panel.search.current, c.id)
        XCTAssertEqual(card.frame.maxY, top, accuracy: 1)
        try move(to: a.id)
        try press(126, in: query)
        try await waitUntil { panel.preview.shown == b.id }
        // AppKit may report a move at the same coordinates after a layout change.
        try move(to: a.id)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(panel.search.current, b.id)
        XCTAssertEqual(panel.preview.shown, b.id)
        var taken: UUID?
        panel.finish = { id, _ in taken = id }
        try press(36, in: query)
        XCTAssertEqual(taken, b.id)
        try move(to: c.id)
        panel.dismiss()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(panel.preview.shown)
        XCTAssertFalse(card.isVisible)
        XCTAssertNil(card.parent)
        XCTAssertEqual(panel.search.current, b.id)
    }

    func testArrowOnOnlyItemAndImmediateReturnDuringSearchDelay() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let only = PromptEntry(title: "独立条目", blocks: [.init(text: "内容")])
        owner.document.entries = [only]
        let panel = PromptQuickPanel(owner: owner)
        defer { panel.dismiss(); owner.stop() }
        panel.alphaValue = 0
        panel.present(on: screen)
        let query = try XCTUnwrap(panel.firstResponder as? NSTextView)
        try press(125, in: query)
        try await waitUntil { panel.preview.shown == only.id }
        query.insertText("错误关键词", replacementRange: query.selectedRange())
        XCTAssertNil(panel.preview.shown)
        query.selectAll(nil)
        query.insertText("独立", replacementRange: query.selectedRange())
        var taken: UUID?
        panel.finish = { [weak panel] id, _ in taken = id; panel?.dismiss() }
        try press(36, in: query)
        XCTAssertEqual(taken, only.id)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(panel.preview.shown)
        XCTAssertTrue(panel.childWindows?.isEmpty ?? true)
    }

    func testPreviewFitsBesideOrOutsideSmallAndOffsetScreens() throws {
        let panel = CGRect(x: -800, y: 420, width: 470, height: 322)
        func bounds(_ area: CGRect) throws -> CGRect {
            let frame = try XCTUnwrap(PromptQuickPreview.bounds(beside: panel, visible: area))
            XCTAssertTrue(area.contains(frame))
            XCTAssertLessThanOrEqual(frame.width, 404)
            XCTAssertLessThanOrEqual(frame.height, area.height * 0.6)
            XCTAssertFalse(frame.intersects(panel))
            return frame
        }
        let room = panel.insetBy(dx: -500, dy: -320)
        let right = try bounds(room)
        XCTAssertEqual(right.minX, panel.maxX + 12)
        XCTAssertEqual(right.maxY, panel.maxY)
        XCTAssertEqual(right.width, 404)
        XCTAssertEqual(try bounds(room.offsetBy(dx: -200, dy: 0)).width, 278)
        XCTAssertEqual(try bounds(room.offsetBy(dx: -400, dy: 0)).maxX, panel.minX - 12)
        let narrow = panel.insetBy(dx: -150, dy: -280)
        XCTAssertEqual(try bounds(narrow).maxY, panel.minY - 12)
        XCTAssertEqual(try bounds(narrow.offsetBy(dx: 0, dy: 100)).minY, panel.maxY + 12)
        XCTAssertNil(PromptQuickPreview.bounds(beside: panel, visible: panel.insetBy(dx: -65, dy: -85)))
    }
}
