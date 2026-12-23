import SwiftUI
import XCTest
@testable import StatusBarCore

// Stand in for SwiftUI's selectable Text without touching the general pasteboard.
private final class SelectableLabel: NSView {
    var copies = 0
    var selections = 0
    override var acceptsFirstResponder: Bool { true }
    @objc(copy:) func copySelection(_ sender: Any?) { copies += 1 }
    override func selectAll(_ sender: Any?) { selections += 1 }
}

@MainActor
final class PromptMemoryTests: XCTestCase {
    private func controller(_ provider: ScriptedProvider) throws -> PromptController {
        let agent = PromptAgent { session, _ in
            try await session.run(provider: provider, key: "test")
        }
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()), agent: agent)
        owner.restore()
        let connection = PromptConnection()
        owner.document = PromptDocument(enabled: true, draft: [.init(text: "初稿")],
                                        connections: [connection], selectedConnection: connection.id)
        return owner
    }

    private func history(_ owner: PromptController, preset: PromptPreset = .custom) throws -> String? {
        let scope = try PromptScope(owner.document, selection: .init(), preset: preset, instruction: "继续")
        return try PromptSession(scope).messages.compactMap(\.content).first { $0.hasPrefix("本稿历史要求") }
    }

    func testSelectableTextInPanelAndChildWindowsOwnsCopyAndSelectAll() throws {
        let owner = try controller(ScriptedProvider([]))
        defer { owner.stop() }
        let screen = try XCTUnwrap(NSScreen.main)
        let panel = try XCTUnwrap(owner.panelContent.show(.zero, screen, false))
        panel.alphaValue = 0
        panel.orderFront(nil)
        func key(_ letter: String, in window: NSWindow) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: letter, charactersIgnoringModifiers: letter,
                isARepeat: false, keyCode: letter == "c" ? 8 : 0))
        }
        let main = SelectableLabel()
        panel.contentView?.addSubview(main)
        XCTAssertTrue(panel.makeFirstResponder(main))
        XCTAssertTrue(panel.performKeyEquivalent(with: try key("c", in: panel)))
        XCTAssertTrue(panel.performKeyEquivalent(with: try key("a", in: panel)))
        XCTAssertEqual(main.copies, 1)
        XCTAssertEqual(main.selections, 1)

        let child = NSPanel(contentRect: .init(x: 0, y: 0, width: 150, height: 70),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let label = SelectableLabel()
        child.contentView = label
        child.alphaValue = 0
        panel.addChildWindow(child, ordered: .above)
        defer { panel.removeChildWindow(child); child.orderOut(nil) }
        XCTAssertTrue(child.makeFirstResponder(label))
        NSApp.sendEvent(try key("c", in: child))
        NSApp.sendEvent(try key("a", in: child))
        XCTAssertEqual(label.copies, 1)
        XCTAssertEqual(label.selections, 1)
        XCTAssertEqual(main.copies, 1)
        XCTAssertEqual(main.selections, 1)
    }

    func testMemoryPanelOffersSelectableTextAndExpandsOnlyNewestAnswers() async throws {
        let owner = try controller(ScriptedProvider([]))
        defer { owner.stop() }
        owner.document.memory = [
            .init(operation: "优化提示词", instruction: "改写", answers: [.init(question: "旧问题", text: "旧回答")]),
            .init(operation: "直接发送", instruction: "删掉第一条", answers: [.init(question: "重排吗？", text: "是")], status: .undone),
            .init(operation: "转 Markdown", instruction: "")
        ]
        let host = NSHostingView(rootView: PromptMemoryPanel(owner: owner, agent: owner.agent))
        let win = NSPanel(contentRect: NSRect(origin: .zero, size: owner.memoryPanelSize),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        win.alphaValue = 0
        win.contentView = host
        win.orderFront(nil)
        defer { win.orderOut(nil) }
        func copyTargets(_ view: NSView) -> [NSView] {
            let selectable = view.acceptsFirstResponder && view.responds(to: #selector(NSText.copy(_:)))
            return (selectable ? [view] : []) + view.subviews.flatMap { copyTargets($0) }
        }
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return copyTargets(host).count == 3
        }
        let targets = copyTargets(host).sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
        XCTAssertGreaterThan(targets[1].bounds.height, targets[0].bounds.height)
        XCTAssertTrue(targets.allSatisfy { $0.responds(to: #selector(NSResponder.selectAll(_:))) })
    }

    func testWithdrawnEditKeepsItsOwnAnswersAndRedoRestoresOnlyThatTurn() async throws {
        let provider = ScriptedProvider([
            tool("compose", #"{"text":"第一版"}"#),
            tool("ask", #"{"question":"要调整编号吗？","options":[]}"#),
            tool("compose", #"{"text":"第二版"}"#),
            tool("compose", #"{"text":"第二版"}"#)
        ])
        let owner = try controller(provider)
        defer { owner.stop() }
        let agent = owner.agent
        agent.instruction = "保留单位"
        agent.start(.custom, owner: owner)
        try await waitUntil { !agent.active }
        agent.instruction = "删掉第一点"
        agent.start(.custom, owner: owner)
        try await waitUntil { agent.question != nil }
        XCTAssertEqual(owner.document.memory.map(\.status), [.completed, .running])
        XCTAssertEqual(owner.document.effectiveMemory.count, 1)
        agent.note = "编号顺延"
        agent.respond(owner)
        try await waitUntil { !agent.active }
        let turn = try XCTUnwrap(owner.document.memory.last)
        XCTAssertEqual(turn.copyText, "删掉第一点\n\n要调整编号吗？\n编号顺延")
        let count = owner.history.back.count
        agent.instruction = "保留数字"
        agent.start(.optimize, owner: owner)
        try await waitUntil { !agent.active }
        XCTAssertEqual(owner.history.back.count, count, "No-op requests must not add an undo step")
        XCTAssertEqual(owner.document.effectiveMemory.count, 3)
        owner.type("！", range: .init(location: 3, length: 0))
        owner.undoDraft()
        XCTAssertEqual(owner.document.memory.map(\.status), [.completed, .completed, .completed])
        owner.undoDraft()
        XCTAssertEqual(owner.document.composition.raw, "第一版")
        XCTAssertEqual(owner.document.memory.map(\.status), [.completed, .undone, .completed])
        XCTAssertEqual(owner.document.memory[1].copyText, turn.copyText)
        let remaining = try XCTUnwrap(history(owner))
        XCTAssertTrue(remaining.contains("保留单位") && remaining.contains("保留数字"))
        XCTAssertFalse(remaining.contains("删掉第一点") || remaining.contains("编号顺延"))
        XCTAssertNil(try history(owner, preset: .markdown))
        owner.undoDraft()
        XCTAssertEqual(owner.document.memory.map(\.status), [.undone, .undone, .completed])
        owner.redoDraft()
        owner.redoDraft()
        XCTAssertEqual(owner.document.composition.raw, "第二版")
        XCTAssertEqual(owner.document.memory[1], turn)
        XCTAssertTrue(try XCTUnwrap(history(owner, preset: .optimize)).contains("编号顺延"))
        owner.undoDraft()
        owner.document.memory.removeAll { $0.id == turn.id }
        owner.redoDraft()
        XCTAssertEqual(owner.document.composition.raw, "第二版")
        XCTAssertEqual(owner.document.memory.count, 2)
        XCTAssertEqual(try history(owner), remaining)
    }

    func testCancelledAndFailedTurnsNeverReachLaterRequests() async throws {
        let provider = ScriptedProvider([
            tool("ask", #"{"question":"保留什么？","options":[]}"#),
            tool("ask", #"{"question":"还有吗？","options":[]}"#),
            tool("invalid", "{}"),
            tool("compose", #"{"text":"成稿"}"#)
        ])
        let owner = try controller(provider)
        defer { owner.stop() }
        let agent = owner.agent
        agent.instruction = "将要取消的要求"
        agent.start(.custom, owner: owner)
        try await waitUntil { agent.question != nil }
        agent.note = "只保留日期"
        agent.respond(owner)
        try await waitUntil { agent.question != nil }
        agent.cancel(owner)
        XCTAssertEqual(owner.document.memory.last?.answers.last?.text, "只保留日期")
        XCTAssertTrue(agent.instruction.isEmpty)
        agent.instruction = "失败的要求"
        agent.start(.custom, owner: owner)
        try await waitUntil { !agent.active }
        XCTAssertNotNil(owner.issue)
        XCTAssertTrue(agent.instruction.isEmpty)
        agent.start(.optimize, owner: owner)
        XCTAssertEqual(agent.steps.first, "本稿已有 0 轮要求")
        try await waitUntil { !agent.active }
        XCTAssertEqual(owner.document.memory.map(\.status), [.cancelled, .failed, .completed])
        XCTAssertFalse(try XCTUnwrap(owner.document.memory.last).hasContent)
        XCTAssertTrue(owner.document.effectiveMemory.isEmpty)
        XCTAssertNil(try history(owner))
        let requests = await provider.requests
        let final = try XCTUnwrap(requests.last).compactMap(\.content).joined()
        for excluded in ["将要取消的要求", "只保留日期", "失败的要求", "本稿历史要求"] {
            XCTAssertFalse(final.contains(excluded))
        }
        owner.undoDraft()
        XCTAssertEqual(owner.document.memory.last?.status, .undone)
        owner.redoDraft()
        XCTAssertTrue(owner.document.effectiveMemory.isEmpty)
        XCTAssertTrue(owner.flush())
        XCTAssertEqual(try owner.store.load().memory, owner.document.memory)
    }

    func testInputWhileWaitingAndStopPreserveDiscussion() async throws {
        let provider = ScriptedProvider([tool("ask", #"{"question":"需要什么？","options":[]}"#)])
        let owner = try controller(provider)
        let agent = owner.agent
        agent.instruction = "已取消"
        agent.start(.custom, owner: owner)
        try await waitUntil { agent.question != nil }
        owner.type("手动", range: .init())
        XCTAssertTrue(agent.active)
        XCTAssertEqual(owner.document.memory.first?.status, .running)
        XCTAssertEqual(owner.document.memory.first?.work?.changed, true)
        owner.undoDraft()
        XCTAssertEqual(owner.document.composition.raw, "初稿")
        XCTAssertNil(try history(owner))
        agent.cancel(owner)
        agent.instruction = "即将关闭"
        agent.start(.custom, owner: owner)
        owner.stop()
        XCTAssertEqual(try owner.store.load().memory.map(\.status), [.cancelled, .running])
        XCTAssertEqual(owner.document.memory.map(\.status), [.cancelled, .running])
    }

    func testConnectionSwitchCancelsRequestAndPreservesEarlierRequirements() async throws {
        let provider = ScriptedProvider([tool("ask", #"{"question":"还需要什么？","options":[]}"#),
                                         tool("compose", #"{"text":"新的改写"}"#)])
        let owner = try controller(provider)
        defer { owner.stop() }
        let earlier = PromptTurn(operation: "直接发送", instruction: "之前的要求")
        owner.document.memory = [earlier]
        owner.agent.instruction = "旧连接的未完成要求"
        owner.agent.start(.custom, owner: owner)
        try await waitUntil { owner.agent.question != nil }
        var changed = owner.document
        let other = PromptConnection(name: "另一个连接")
        changed.connections.append(other)
        changed.selectedConnection = other.id
        try owner.commitDocument(changed)
        XCTAssertFalse(owner.agent.active)
        XCTAssertEqual(owner.document.memory.map(\.status), [.completed, .cancelled])
        XCTAssertTrue(owner.flush())
        let saved = try JSONDecoder().decode(PromptDocument.self, from: Data(contentsOf: owner.store.url))
        XCTAssertEqual(saved.memory, owner.document.memory)
        owner.agent.start(.optimize, owner: owner)
        try await waitUntil { !owner.agent.active }
        let requests = await provider.requests
        let last = try XCTUnwrap(requests.last).compactMap(\.content).joined()
        XCTAssertTrue(last.contains("之前的要求"))
        XCTAssertFalse(last.contains("旧连接的未完成要求"))
    }

    func testAnswerAndBranchAfterUndo() async throws {
        let provider = ScriptedProvider([
            tool("ask", #"{"question":"哪个城市？","options":[]}"#),
            tool("compose", #"{"text":"成都"}"#)
        ])
        let owner = try controller(provider)
        defer { owner.stop() }
        owner.document.draft = [.init(text: "{{城市}}")]
        owner.agent.start(.optimize, owner: owner)
        try await waitUntil { owner.agent.question != nil }
        owner.agent.note = "成都"
        owner.agent.respond(owner)
        try await waitUntil { !owner.agent.active }
        XCTAssertEqual(owner.document.composition.raw, "成都")
        XCTAssertEqual(owner.document.effectiveMemory.first?.copyText, "哪个城市？\n成都")
        owner.undoDraft()
        XCTAssertEqual(owner.document.composition.raw, "{{城市}}")
        XCTAssertTrue(owner.document.effectiveMemory.isEmpty)
        owner.redoDraft()
        XCTAssertEqual(owner.document.composition.raw, "成都")
        XCTAssertEqual(owner.document.effectiveMemory.count, 1)
        owner.undoDraft()
        owner.type("去", range: .init())
        XCTAssertTrue(owner.history.forward.isEmpty)
        XCTAssertEqual(owner.document.memory.last?.status, .undone)
        XCTAssertTrue(owner.flush())
        let reloaded = try owner.store.load()
        XCTAssertEqual(reloaded.memory, owner.document.memory)
        XCTAssertTrue(reloaded.effectiveMemory.isEmpty)
    }

    func testLegacyAndInterruptedMemoryOnDisk() throws {
        let store = PromptStore(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let old = PromptTurn(operation: "自由指令", instruction: "保留原文")
        let empty = PromptTurn(operation: "优化提示词", instruction: "\n  ")
        let interrupted = PromptTurn(operation: "直接发送", instruction: "未完成", status: .running)
        let doc = PromptDocument(memory: [old, empty, interrupted])
        let data = try JSONEncoder().encode(doc)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var turns = try XCTUnwrap(json["memory"] as? [[String: Any]])
        turns[0].removeValue(forKey: "status")
        turns[1].removeValue(forKey: "status")
        json["memory"] = turns
        try JSONSerialization.data(withJSONObject: json).write(to: store.url)
        let loaded = try store.load()
        XCTAssertEqual(loaded.effectiveMemory, [old])
        XCTAssertEqual(loaded.memory.map(\.status), [.completed, .completed, .cancelled])
        XCTAssertEqual(loaded.memory.first?.title, "直接发送")
        XCTAssertEqual(loaded.memory.last?.id, interrupted.id)
        let saved = try JSONDecoder().decode(PromptDocument.self, from: Data(contentsOf: store.url))
        XCTAssertEqual(saved.memory, loaded.memory)
    }
}
