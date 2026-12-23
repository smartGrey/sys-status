import SwiftUI
import XCTest
@testable import StatusBarCore

@MainActor
final class PromptLayoutTests: XCTestCase {
    func testPanelSizes() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let group = PromptGroup(name: "场景")
        let tag = PromptTag(group: group.id, name: "设计", color: .teal)
        let other = PromptTag(group: group.id, name: "排查", color: .orange)
        let source = PromptEntry(title: "先讨论再修改", blocks: [.init(text: "先看现有实现，找出问题的原因。等我确认方案后再改。")])
        let root = PromptEntry(title: "检查控件位置", blocks: [
            .init(text: "帮我看看{{模块名}}里的滚动条是不是太靠左了。"), .init(source: source.id),
            .init(text: "最后请再检查一次。")
        ], tags: [tag.id,other.id], allowsAIReference: false)
        let connection = PromptConnection()
        owner.document = PromptDocument(enabled: true, entries: [root, source], groups: [group], tags: [tag,other],
                                        draft: [.init(text: "帮我看看{{模块名}}里的{{控件名}}是不是太靠左了。\n\n" + source.blocks[0].text)],
                                        connections: [connection], selectedConnection: connection.id)
        let panel = try XCTUnwrap(owner.panelContent.show(NSRect(x: 300, y: 800, width: 20, height: 20), screen, false))
        let view = try XCTUnwrap(panel.contentView)
        for width in [760,1080] {
            let height = width == 760 ? 525 : 700
            panel.setContentSize(NSSize(width: width, height: height))
            panel.appearance = NSAppearance(named: width == 760 ? .darkAqua : .aqua)
            owner.agent.question = width == 760 ? PromptQuestion(question: "你希望怎么处理？", options: ["先分析原因","直接调整"]) : nil
            view.layoutSubtreeIfNeeded()
            await Task.yield()
            view.layoutSubtreeIfNeeded()
            let header = try XCTUnwrap(view.subviews.first { $0 is NSHostingView<PromptHeader> })
            XCTAssertGreaterThan(header.frame.width, 340)
            XCTAssertLessThan(header.frame.maxX, view.frame.maxX - 60)
            XCTAssertEqual(view.bounds.width, CGFloat(width))
            let anchor = try XCTUnwrap(owner.browser.anchors.object(forKey: root.id as NSUUID))
            XCTAssertEqual(anchor.frame.width, max(205, CGFloat(width) * 0.24), accuracy: 1)
            XCTAssertGreaterThan(anchor.frame.height, 55)
            let originalSize = anchor.frame.size
            owner.browser.hovering(root.id, over: true, owner: owner)
            XCTAssertEqual(owner.browser.previewTarget, root.id)
            await Task.yield()
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(anchor.frame.size, originalSize)
            owner.browser.select(root.id, owner)
            XCTAssertEqual(owner.browser.previewTarget, root.id)
            await Task.yield()
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(anchor.frame.size, originalSize)
            owner.browser.hovering(source.id, over: true, owner: owner)
            XCTAssertEqual(owner.browser.active, root.id)
            XCTAssertEqual(owner.browser.hover, source.id)
            XCTAssertEqual(owner.browser.previewTarget, source.id)
            owner.browser.hovering(source.id, over: false, owner: owner)
            XCTAssertNil(owner.browser.hover)
            XCTAssertEqual(owner.browser.previewTarget, root.id)
            XCTAssertTrue(owner.browser.escape())
            XCTAssertEqual(owner.browser.active, root.id)
            XCTAssertNil(owner.browser.previewTarget)
            XCTAssertTrue(owner.browser.escape())
            XCTAssertNil(owner.browser.active)
        }
        let editor = NSHostingView(rootView: PromptEditor(owner: owner, entry: root).frame(width: 560, height: 500))
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = editor
        editor.layoutSubtreeIfNeeded()
        let input = try XCTUnwrap(self.view(editor) { (_: PromptTextView) in true })
        XCTAssertFalse(input.subviews.contains { $0 is NSButton })
        let permission = try XCTUnwrap(self.view(editor) { (_: NSSwitch) in true })
        let name = try XCTUnwrap(self.view(editor) { (field: NSTextField) in field.stringValue == root.title })
        let toggleFrame = permission.convert(permission.bounds, to: editor)
        let nameFrame = name.convert(name.bounds, to: editor)
        XCTAssertEqual(permission.state, .off)
        XCTAssertEqual(toggleFrame.midY, nameFrame.midY, accuracy: 1)
        XCTAssertGreaterThan(toggleFrame.minX, nameFrame.maxX)
        XCTAssertLessThanOrEqual(toggleFrame.maxX, editor.bounds.width - 17)
        let container = try XCTUnwrap(input.textContainer)
        XCTAssertEqual(input.textContainerOrigin.x + container.lineFragmentPadding, 22, accuracy: 0.5)
        XCTAssertEqual(input.textContainerOrigin.y, 9.5, accuracy: 0.5)
        XCTAssertTrue(input.string.contains(source.blocks[0].text))
        XCTAssertTrue(input.string.contains("\u{fffc}"))
    }

    func testReferenceClicksOnlyOpenOneLevelAndDragSelectionExpands() throws {
        guard NSScreen.main != nil else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let leaf = PromptEntry(title: "里", blocks: [.init(text: "内层文字")])
        let outer = PromptEntry(title: "外", blocks: [.init(text: "开头"), .init(source: leaf.id, inline: true)])
        owner.document = .init(entries: [leaf, outer], draft: [.init(text: "前"), .init(source: outer.id, inline: true)])
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 550, height: 210))
        let view = PromptTextView(frame: scroll.bounds)
        view.configure(owner)
        scroll.documentView = view
        let win = NSWindow(contentRect: scroll.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = scroll
        win.alphaValue = 0
        win.orderFront(nil)
        defer { win.orderOut(nil) }
        let manager = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        manager.ensureLayout(for: container)
        var opened: [UUID] = []
        view.enter = { opened.append($0) }
        func click(_ i: Int, count: Int = 1) throws {
            let glyph = manager.glyphRange(forCharacterRange: NSRange(location: i, length: 1), actualCharacterRange: nil)
            let rect = manager.boundingRect(forGlyphRange: glyph, in: container)
            let point = view.convert(NSPoint(x: view.textContainerOrigin.x + rect.midX, y: view.textContainerOrigin.y + rect.midY), to: nil)
            func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
                    context: nil, eventNumber: 0, clickCount: count, pressure: 1))
            }
            NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
            win.sendEvent(try mouse(.leftMouseDown))
        }
        let direct = try XCTUnwrap(owner.composition.links.first).range
        try click(1)
        XCTAssertEqual(opened, [outer.id])
        try click(4)
        XCTAssertEqual(opened, [outer.id])
        XCTAssertEqual(owner.selection, direct)
        view.setSelectedRange(.init())
        try click(6)
        XCTAssertEqual(owner.selection, direct)
        view.setSelectedRange(.init())
        try click(6, count: 2)
        XCTAssertEqual(opened, [outer.id, outer.id])
        view.setSelectedRange(.init(location: 0, length: 3))
        XCTAssertEqual(owner.selection, owner.composition.full)
    }

    func testListActionsFollowPreviewAcrossHoverSelectionAndDismissal() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        defer { owner.stop() }
        let a = PromptEntry(title: "A", blocks: [.init(text: "第一条提示词")])
        let b = PromptEntry(title: "B", blocks: [.init(text: "第二条提示词")])
        owner.document = PromptDocument(enabled: true, sort: .title, entries: [a, b])
        let anchor = NSRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY, width: 26, height: 20)
        let panel = try XCTUnwrap(owner.panelContent.show(anchor, screen, false))
        panel.orderFrontRegardless()
        let browser = owner.browser
        try await waitUntil { browser.anchors.object(forKey: a.id as NSUUID)?.window === panel }

        browser.hovering(a.id, over: true, owner: owner)
        try await waitUntil { browser.shown == a.id }
        browser.select(a.id, owner)
        browser.hovering(a.id, over: false, owner: owner)
        XCTAssertNil(browser.hover)
        XCTAssertEqual(browser.previewTarget, a.id)
        browser.hovering(b.id, over: true, owner: owner)
        try await waitUntil { browser.shown == b.id }
        XCTAssertEqual(browser.previewTarget, b.id)
        XCTAssertEqual(browser.active, a.id)
        browser.hovering(b.id, over: false, owner: owner)
        try await waitUntil { browser.shown == a.id }
        XCTAssertEqual(browser.previewTarget, a.id)

        browser.move(1, owner)
        try await waitUntil { browser.shown == b.id }
        XCTAssertEqual(browser.previewTarget, b.id)
        XCTAssertTrue(browser.escape())
        XCTAssertNil(browser.shown)
        XCTAssertNil(browser.previewTarget)
        XCTAssertEqual(browser.active, b.id)
        browser.hovering(a.id, over: true, owner: owner)
        browser.hovering(a.id, over: false, owner: owner)
        XCTAssertNil(browser.previewTarget)
        browser.select(b.id, owner)
        XCTAssertEqual(browser.previewTarget, b.id)
        browser.insert(b, owner)
        XCTAssertNil(browser.previewTarget)
        XCTAssertEqual(owner.document.composition.raw, b.blocks[0].text)
        XCTAssertTrue(browser.escape())
        XCTAssertNil(browser.active)
    }

    func testCopyActionKeepsItsAppearanceAndToolbarPosition() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.document = PromptDocument(enabled: true, draft: [.init(text: "我的草稿")])
        let panel = try XCTUnwrap(owner.panelContent.show(.zero, screen, false))
        let other = StatusPanelWindow(contentRect: .init(x: 0, y: 0, width: 80, height: 80),
                                      styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.alphaValue = 0
        other.alphaValue = 0
        defer { other.orderOut(nil); owner.stop() }
        panel.setContentSize(.init(width: 760, height: 525))
        let root = try XCTUnwrap(panel.contentView)
        // Compare the same toolbar in different states without assuming an accent
        // color, a display scale, or a specific shape for the native button.
        func snapshot() async throws -> (copy: Data, neighbors: Data) {
            await Task.yield()
            root.layoutSubtreeIfNeeded()
            func pixels(_ trailing: CGFloat, _ width: CGFloat) throws -> Data {
                let rect = NSRect(x: root.bounds.maxX - trailing - width,
                                  y: root.bounds.maxY - PanelChrome.headerHeight - 36, width: width, height: 24)
                let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: rect))
                root.cacheDisplay(in: rect, to: bitmap)
                let start = try XCTUnwrap(bitmap.bitmapData)
                var data = Data()
                for row in 0..<bitmap.pixelsHigh {
                    data.append(start + row * bitmap.bytesPerRow, count: bitmap.pixelsWide * bitmap.bitsPerPixel / 8)
                }
                return data
            }
            return try (pixels(10, 70), pixels(82, 105))
        }

        panel.makeKeyAndOrderFront(nil)
        try await waitUntil { panel.isKeyWindow && owner.textView != nil }
        let active = try await snapshot()
        other.makeKeyAndOrderFront(nil)
        try await waitUntil { !panel.isKeyWindow }
        let inactive = try await snapshot()
        XCTAssertEqual(active.copy, inactive.copy)
        owner.select(.init(location: 0, length: 2))
        let selected = try await snapshot()
        XCTAssertNotEqual(selected.copy, inactive.copy)
        XCTAssertEqual(selected.neighbors, inactive.neighbors)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(board.string(forType: .string), "我的")
        let copied = try await snapshot()
        XCTAssertNotEqual(copied.copy, selected.copy)
        XCTAssertEqual(copied.neighbors, selected.neighbors)
    }

    private func host(_ settings: NSView) -> NSWindow {
        // AppKit dispatches mouse events only to an ordered window. Keep it
        // alive after SwiftUI dismisses the editor on Save.
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: settings.fittingSize),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = settings
        win.alphaValue = 0
        win.orderFront(nil)
        settings.layoutSubtreeIfNeeded()
        return win
    }

    func testSwitchThenDisableConnectionPreservesBothOnDisk() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let first = PromptConnection(keySuffix: "0000")
        let second = PromptConnection(name: "第二个连接", keySuffix: "0000")
        owner.document = PromptDocument(connections: [first, second], selectedConnection: first.id)
        owner.dialog = .settings
        let settings = NSHostingView(rootView: PromptSettings(owner: owner))
        let win = host(settings)
        defer { win.orderOut(nil) }

        let secondCircle = NSPoint(x: 29, y: settings.bounds.height - 175)
        try await click(secondCircle, in: win)
        try await waitUntil { self.view(settings) { (field: NSTextField) in field.stringValue == second.name } != nil }
        try await click(secondCircle, in: win)
        XCTAssertEqual(owner.document.selectedConnection, first.id)
        try await click(NSPoint(x: settings.bounds.width - 36, y: 25), in: win)
        try await waitUntil { owner.dialog == nil }
        let saved = try owner.store.load()
        XCTAssertNil(saved.selectedConnection)
        XCTAssertEqual(saved.connections, [first, second])
    }

    func testRemovingEditedConnectionRequiresConfirmationAndSavingSettings() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let first = PromptConnection(keySuffix: "0000")
        let second = PromptConnection(name: "备用连接", keySuffix: "0000")
        owner.document = PromptDocument(connections: [first, second], selectedConnection: first.id)
        owner.dialog = .settings
        let settings = NSHostingView(rootView: PromptSettings(owner: owner))
        let win = host(settings)
        defer { win.orderOut(nil) }
        try await click(NSPoint(x: 87, y: settings.bounds.height - 175), in: win)
        func editing(_ name: String) -> Bool {
            view(settings) { (v: NSTextField) in v.stringValue == name } != nil
        }
        try await waitUntil { editing(second.name) }
        for action in ["取消", "移除"] {
            try await click(NSPoint(x: settings.bounds.width - 28, y: settings.bounds.height - 85), in: win)
            try await waitUntil { win.sheets.first?.contentView != nil }
            let sheet = try XCTUnwrap(win.sheets.first?.contentView)
            XCTAssertNotNil(view(sheet) { (v: NSTextField) in v.stringValue.contains(second.name) })
            let button = try XCTUnwrap(view(sheet) { (b: NSButton) in b.title == action })
            button.performClick(nil)
            try await waitUntil { win.sheets.isEmpty }
            try await waitUntil { editing(action == "取消" ? second.name : first.name) }
            XCTAssertEqual(owner.document.connections, [first, second])
        }
        try await click(NSPoint(x: settings.bounds.width - 98, y: 25), in: win)
        try await waitUntil { owner.dialog == nil }
        XCTAssertEqual(owner.document.connections, [first, second])
        XCTAssertEqual(owner.document.connection, first)
    }

    private func click(_ point: NSPoint, in window: NSWindow) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        await Task.yield()
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func testSystemPromptTabsKeepSeparateEditsAndRestoreOnlyCurrentPage() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let defaults = owner.document.instructions
        owner.dialog = .settings
        let settings = NSHostingView(rootView: PromptSettings(owner: owner, initialPage: .instructions))
        let win = host(settings)
        defer { win.orderOut(nil) }
        let general = try XCTUnwrap(view(settings) { (v: NSTextView) in v.string == defaults.general })
        general.selectAll(nil)
        general.insertText("新的通用要求", replacementRange: general.selectedRange())
        let selection = NSRange(location: 1, length: 2)
        general.setSelectedRange(selection)
        XCTAssertEqual(settings.bounds.width, 660)
        XCTAssertGreaterThan(settings.bounds.height, 500)
        let shared = NSPoint(x: 180, y: settings.bounds.height - 86)
        let optimize = NSPoint(x: 335, y: settings.bounds.height - 117)
        try await click(optimize, in: win)
        let opt = try XCTUnwrap(view(settings) { (v: NSTextView) in v.string == defaults.optimize })
        opt.selectAll(nil)
        opt.insertText("调整这句话", replacementRange: opt.selectedRange())
        try await click(shared, in: win)
        XCTAssertEqual(general.selectedRange(), selection)
        XCTAssertEqual(opt.string, "调整这句话")
        XCTAssertEqual(owner.document.instructions, defaults)
        try await click(optimize, in: win)
        try await click(NSPoint(x: 65, y: 25), in: win)
        try await waitUntil { opt.string == defaults.optimize }
        try await click(NSPoint(x: 624, y: 25), in: win)
        try await waitUntil { owner.document.instructions.general == "新的通用要求" }
        var expected = defaults
        expected.general = "新的通用要求"
        XCTAssertEqual(try owner.store.load().instructions, expected)
    }

    func testRuleArrowsFollowTwoRowsAndDoNotStealTextNavigation() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("Requires a macOS display") }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let rules = owner.document.instructions
        owner.dialog = .settings
        let settings = NSHostingView(rootView: PromptSettings(owner: owner, initialPage: .instructions))
        let win = host(settings)
        defer { win.orderOut(nil) }
        func editor() -> NSTextView? {
            settings.hitTest(NSPoint(x: 80, y: settings.bounds.height - 184)) as? NSTextView
        }
        func arrow(_ key: UInt16, _ character: String, to expected: String) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: win.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: key))
            win.sendEvent(event)
            try await waitUntil { editor()?.string == expected }
        }

        try await click(NSPoint(x: 100, y: settings.bounds.height - 117), in: win)
        try await waitUntil { editor()?.string == rules.custom }
        try await arrow(124, "\u{F703}", to: rules.optimize)
        try await arrow(126, "\u{F700}", to: rules.general)
        try await arrow(125, "\u{F701}", to: rules.optimize)
        try await arrow(124, "\u{F703}", to: rules.markdown)
        try await arrow(123, "\u{F702}", to: rules.optimize)

        let text = try XCTUnwrap(editor())
        XCTAssertTrue(win.makeFirstResponder(text))
        text.setSelectedRange(NSRange(location: 1, length: 0))
        try await arrow(124, "\u{F703}", to: rules.optimize)
        XCTAssertEqual(text.selectedRange(), NSRange(location: 2, length: 0))
        try await click(NSPoint(x: 550, y: settings.bounds.height - 100), in: win)
        try await waitUntil { editor()?.string == rules.markdown }
        try await arrow(123, "\u{F702}", to: rules.optimize)
        XCTAssertEqual(text.selectedRange(), NSRange(location: 2, length: 0))
    }

    func testShortSummaryUsesOnlyOneLineAndLongSummaryStopsAtThree() {
        func height(_ text: String) -> CGFloat {
            NSHostingView(rootView: PromptSummaryText(text: text, width: 187).frame(width: 187)).fittingSize.height
        }
        let single = height("短句")
        let double = height(String(repeating: "行", count: 20))
        let triple = height(String(repeating: "行", count: 40))
        XCTAssertLessThan(single, double)
        XCTAssertLessThan(double, triple)
        XCTAssertEqual(triple, height(String(repeating: "行", count: 120)))
    }
}
