import XCTest
@testable import StatusBarCore

@MainActor
final class PromptConversationTests: XCTestCase {
    private func controller(_ provider: ScriptedProvider, url: URL? = nil) throws -> PromptController {
        let agent = PromptAgent { session, _ in try await session.run(provider: provider, key: "test") }
        let target = try url ?? AppDataFile.prompts.url(in: temporaryDirectory())
        let owner = PromptController(url: target, agent: agent)
        owner.restore()
        if url == nil {
            let connection = PromptConnection()
            owner.document = .init(enabled: true, draft: [.init(text: "第一段\n第二段")],
                                   connections: [connection], selectedConnection: connection.id)
        }
        return owner
    }

    private var ask: PromptCall {
        tool("ask", #"{"context":"建议先确认范围。","question":"选择哪一段？","options":["第一段","第二段"]}"#)
    }

    private var confirm: PromptCall { tool("confirm", #"{"summary":"仅保留第一段。"}"#) }
    private var reply: PromptCall { tool("reply", #"{"text":"好，先不写。第二段还没决定。"}"#) }

    func testVisibilityChangeKeepsCurrentRequestAndAppliesOnNextSubmission() async throws {
        let provider = ScriptedProvider([ask, reply])
        let owner = try controller(provider)
        defer { owner.stop() }
        let item = PromptEntry(title: "本轮可见", blocks: [.init(text: "既有素材原文")])
        owner.document.entries = [item]
        owner.agent.instruction = "梳理一下"
        owner.agent.start(.custom, owner: owner)
        XCTAssertTrue(owner.agent.busy)
        let edit = PromptLibraryEdit(entry: item, library: owner.library)
        edit.allowsAIReference = false
        try owner.commitDocument(edit.merging(into: owner.document))
        try await waitUntil { owner.agent.question != nil }
        owner.agent.note = "先讨论"
        owner.agent.respond(owner)
        try await waitUntil { !owner.agent.active }
        let calls = await provider.requests
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(try XCTUnwrap(calls.first).compactMap(\.content).joined().contains("既有素材原文"))
        XCTAssertFalse(try XCTUnwrap(calls.last).compactMap(\.content).joined().contains("既有素材原文"))
        XCTAssertFalse(owner.agent.steps.contains("已准备提示词库"))
    }

    func testEditingNestedSourceStopsRequestAndInvalidatesSelection() throws {
        let owner = try controller(ScriptedProvider([reply]))
        defer { owner.stop() }
        var leaf = PromptEntry(title: "资料", blocks: [.init(text: "原始数据")])
        let parent = PromptEntry(title: "组合", blocks: [.init(source: leaf.id)])
        owner.document.entries = [leaf, parent]
        owner.document.draft = [.init(source: parent.id)]
        owner.select(owner.composition.full)
        owner.agent.start(.optimize, owner: owner)
        XCTAssertTrue(owner.agent.busy)
        leaf.blocks[0].text = "变化后的新数据"
        owner.document.save(leaf)
        XCTAssertTrue(owner.agent.interrupted)
        XCTAssertFalse(owner.agent.busy)
        XCTAssertTrue(owner.document.memory.last?.work?.needsSelection == true)
        XCTAssertEqual(owner.selection, owner.composition.full)
        XCTAssertEqual(owner.composition.raw, "变化后的新数据")
    }

    func testReplyIsReadOnlyPersistsAndCanBeReferencedWithoutApproval() async throws {
        let provider = ScriptedProvider([ask, reply, confirm])
        let owner = try controller(provider)
        let agent = owner.agent
        let old = PromptSnapshot(owner.document)
        let count = owner.history.back.count
        agent.instruction = "先梳理"
        agent.start(.custom, owner: owner)
        try await waitUntil { agent.question != nil }
        XCTAssertEqual(agent.question?.context, "建议先确认范围。")
        agent.note = "我再想想"
        agent.respond(owner)
        try await waitUntil { !agent.active }
        XCTAssertEqual(PromptSnapshot(owner.document), old)
        XCTAssertEqual(owner.history.back.count, count)
        let turn = try XCTUnwrap(owner.document.effectiveMemory.first)
        XCTAssertTrue(turn.feedback?.replyOnly == true)
        XCTAssertEqual(turn.messageCount, 4)
        XCTAssertTrue(turn.copyText.contains("好，先不写"))
        owner.stop()
        let next = try controller(provider, url: owner.store.url)
        defer { next.stop() }
        XCTAssertEqual(next.document.memory.last, turn)
        next.agent.instruction = "照你说的第一种"
        next.agent.start(.custom, owner: next)
        try await waitUntil { next.agent.question?.confirmation == true }
        let requests = await provider.requests
        let payload = requests.last?.compactMap(\.content).joined() ?? ""
        XCTAssertTrue(payload.contains("助手\n好，先不写"))
        XCTAssertTrue(payload.contains("用户\n我再想想"))
        XCTAssertTrue(payload.contains("当时选项\n第一段\n第二段"))
    }

    func testConfirmSupplementThenApproveAndUndoWithFeedback() async throws {
        let provider = ScriptedProvider([confirm, tool("confirm", #"{"summary":"保留第一段和标题。"}"#),
                                         tool("compose", #"{"text":"标题\n第一段","note":"保留了标题。"}"#)])
        let owner = try controller(provider)
        defer { owner.stop() }
        let agent = owner.agent
        agent.instruction = "精简"
        agent.start(.custom, owner: owner)
        try await waitUntil { agent.question?.confirmation == true }
        agent.respond(owner) // An empty return is not consent.
        XCTAssertNotNil(agent.question)
        agent.note = "也要保留标题"
        agent.respond(owner, confirm: true)
        try await waitUntil { agent.question?.context == "保留第一段和标题。" }
        XCTAssertEqual(owner.document.composition.raw, "第一段\n第二段")
        XCTAssertEqual(owner.document.memory.last?.answers.last?.action, .supplement)
        agent.respond(owner, confirm: true)
        try await waitUntil { !agent.active }
        let tools = await provider.offered
        XCTAssertEqual(tools.last, [.compose])
        XCTAssertEqual(owner.document.composition.raw, "标题\n第一段")
        XCTAssertEqual(owner.document.memory.last?.feedback?.text, "保留了标题。")
        XCTAssertNil(owner.document.memory.last?.work)
        owner.undoDraft()
        XCTAssertTrue(owner.document.effectiveMemory.isEmpty)
        owner.redoDraft()
        XCTAssertEqual(owner.document.effectiveMemory.first?.feedback?.replyOnly, false)
    }

    func testRebuildsQuestionAfterEditRestartAndSkipsObsoleteConfirmation() async throws {
        let provider = ScriptedProvider([ask, confirm, confirm])
        let owner = try controller(provider)
        owner.agent.instruction = "帮我梳理"
        owner.agent.start(.custom, owner: owner)
        try await waitUntil { owner.agent.question != nil }
        owner.type("修改后的", range: .init())
        XCTAssertTrue(owner.agent.active)
        owner.stop()

        let next = try controller(provider, url: owner.store.url)
        defer { next.stop() }
        XCTAssertEqual(next.agent.question?.options, ["第一段", "第二段"])
        let initial = await provider.requests
        XCTAssertEqual(initial.count, 1)
        next.agent.choice = "第一段"
        next.agent.respond(next)
        try await waitUntil { next.agent.question?.confirmation == true }
        let requests = await provider.requests
        let latest = try XCTUnwrap(requests.last).compactMap(\.content).joined(separator: "\n")
        XCTAssertTrue(latest.contains("修改后的第一段"))
        XCTAssertTrue(latest.contains("用户\n第一段"))
        XCTAssertTrue(latest.contains("用户已更新草稿"))
        next.type("再改", range: .init())
        next.agent.respond(next, confirm: true)
        try await waitUntil { next.agent.question?.confirmation == true }
        let tools = await provider.offered
        XCTAssertFalse(try XCTUnwrap(tools.last).contains(.compose))
        XCTAssertEqual(next.document.memory.last?.answers.last?.action, .recheck)
        XCTAssertEqual(next.document.memory.last?.work?.changed, false)
        XCTAssertTrue(next.document.composition.raw.hasPrefix("再改"))
    }

    func testInterruptedRequestCannotOverwriteNewerRevisionAndRetryIsExplicit() async throws {
        let provider = ScriptedProvider([reply])
        let owner = try controller(provider)
        owner.agent.instruction = "先分析"
        owner.agent.start(.custom, owner: owner)
        owner.type("用户手改", range: .init())
        XCTAssertTrue(owner.agent.interrupted)
        XCTAssertFalse(owner.agent.busy)
        owner.stop()

        let next = try controller(provider, url: owner.store.url)
        defer { next.stop() }
        XCTAssertTrue(next.agent.interrupted)
        let before = await provider.requests
        XCTAssertTrue(before.isEmpty)
        next.agent.retry(next)
        try await waitUntil { !next.agent.active }
        let calls = await provider.requests
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls[0].contains { $0.content?.contains("用户手改") == true })
        XCTAssertEqual(next.document.memory.count, 1)
        XCTAssertEqual(next.document.memory.last?.instruction, "先分析")
        XCTAssertEqual(next.document.composition.raw, "用户手改第一段\n第二段")
    }

    func testLostSelectionMustBeRechosenWithoutSendingSurroundingText() async throws {
        let provider = ScriptedProvider([ask, reply])
        let owner = try controller(provider)
        defer { owner.stop() }
        owner.select(.init(location: 4, length: 3))
        owner.agent.instruction = "只读选区"
        owner.agent.start(.custom, owner: owner)
        try await waitUntil { owner.agent.question != nil }
        owner.type("私密内容", range: .init())
        owner.agent.note = "重新读一次"
        owner.agent.respond(owner)
        XCTAssertEqual(owner.document.memory.last?.work?.needsSelection, true)
        XCTAssertTrue(owner.document.memory[0].answers.isEmpty)
        owner.select(.init(location: 8, length: 3))
        owner.agent.useSelection(owner)
        owner.agent.respond(owner)
        try await waitUntil { !owner.agent.active }
        let requests = await provider.requests
        let input = try XCTUnwrap(requests.last).compactMap(\.content).joined(separator: "\n")
        XCTAssertTrue(input.contains("仅选区"))
        XCTAssertTrue(input.contains("第二段"))
        XCTAssertFalse(input.contains("私密内容"))
    }

    func testOneShotControlsAreNotDurableInstructions() {
        let old = PromptTurn(operation: "直接发送", instruction: "需要手册", answers: [
            .init(question: "哪个模块", text: "桌面助手\n直接成稿，不再提问，缺少的必要信息留为填空。"),
            .init(question: "版本", text: "这项留空，在成稿中设为填空，不要重复提问。"),
            .init(question: "格式", text: "简洁", action: .legacyFinish)
        ])
        XCTAssertFalse(old.summary.contains("直接成稿"))
        XCTAssertFalse(old.summary.contains("不要重复提问"))
        XCTAssertTrue(old.summary.contains("桌面助手"))
        XCTAssertTrue(old.summary.contains("简洁"))
        XCTAssertTrue(old.copyText.contains("直接成稿"))
    }

    func testCompletePlainTextIsOnlyAcceptedAsReadOnlyReply() throws {
        var response = PromptReply()
        try response.accept(Data(#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"暂不修改","reasoning_content":"internal"}}]}"#.utf8))
        XCTAssertThrowsError(try response.message())
        let text = try response.message(allowText: true)
        XCTAssertEqual(text.content, "暂不修改")
        XCTAssertNil(text.reasoning_content)
        var partial = PromptReply()
        try partial.accept(Data(#"{"choices":[{"delta":{"content":"第一句"}}]}"#.utf8))
        XCTAssertThrowsError(try partial.message(allowText: true))
    }

    func testUnapprovedSupplementCannotSilentlyWrite() async throws {
        let provider = ScriptedProvider([confirm, tool("compose", #"{"text":"直接写了","authorization":"同意写入"}"#), confirm])
        let owner = try controller(provider)
        defer { owner.stop() }
        owner.agent.instruction = "精简"
        owner.agent.start(.custom, owner: owner)
        try await waitUntil { owner.agent.question?.confirmation == true }
        owner.agent.note = "还有一个要求"
        owner.agent.respond(owner)
        try await waitUntil { owner.agent.question?.confirmation == true }
        let calls = await provider.offered
        XCTAssertEqual(calls.count, 3)
        XCTAssertFalse(try XCTUnwrap(calls.last).contains(.compose))
        XCTAssertEqual(owner.document.composition.raw, "第一段\n第二段")
    }

    func testPreferencesUpgradeRetainsCustomAndIntentionallyEmptyPages() throws {
        let old = try JSONDecoder().decode(PromptInstructions.self, from: Data(#"{"version":1,"general":"自己的协作习惯","optimize":"","custom":"根据我本次提出的要求起草或调整提示词，优先满足本轮明确的修改意图。\n\n尽量保留未涉及的内容和原有表达。需要补充素材时，可以参考提示词库中相关的内容，保持整体自然、连贯。","markdown":""}"#.utf8))
        var rules = old
        XCTAssertTrue(rules.migrateDefaults())
        XCTAssertEqual(rules.general, old.general)
        XCTAssertEqual(rules.custom, PromptInstructions().custom)
        XCTAssertEqual(rules.optimize, "")
        XCTAssertEqual(rules.markdown, "")
        XCTAssertFalse(rules.migrateDefaults())
    }

    func testExplicitWriteWithSupplementAndValidAuthorizationQuote() async throws {
        let provider = ScriptedProvider([confirm, tool("compose", #"{"text":"第一段和附录","authorization":"就写吧"}"#)])
        let owner = try controller(provider)
        defer { owner.stop() }
        owner.agent.instruction = "压缩"
        owner.agent.start(.custom, owner: owner)
        try await waitUntil { owner.agent.question?.confirmation == true }
        owner.agent.note = "加上附录就写吧"
        owner.agent.respond(owner)
        try await waitUntil { !owner.agent.active }
        XCTAssertEqual(owner.document.composition.raw, "第一段和附录")
        XCTAssertNil(owner.issue)
    }

    func testCancellationKeepsVisibleQuestionButInvalidatesTheWholeTurn() async throws {
        let provider = ScriptedProvider([ask])
        let owner = try controller(provider)
        defer { owner.stop() }
        owner.agent.instruction = "先问我"
        owner.agent.start(.custom, owner: owner)
        try await waitUntil { owner.agent.question != nil }
        owner.agent.cancel(owner)
        let turn = try XCTUnwrap(owner.document.memory.first)
        XCTAssertTrue(turn.copyText.contains("选择哪一段？"))
        XCTAssertEqual(turn.status, .cancelled)
        XCTAssertNil(turn.work)
        XCTAssertTrue(owner.document.effectiveMemory.isEmpty)
    }

    func testFillsChangedDuringReviewInvalidateApprovalWithoutLosingTheSelection() async throws {
        let provider = ScriptedProvider([confirm, confirm])
        let owner = try controller(provider)
        defer { owner.stop() }
        owner.document.draft = [.init(text: "{{地点}} 底稿")]
        owner.select(.init(location: 0, length: 6))
        owner.agent.instruction = "确认内容"
        owner.agent.start(.custom, owner: owner)
        try await waitUntil { owner.agent.question != nil }
        owner.type("杭州", range: owner.selection)
        owner.select(.init(location: 0, length: 2))
        owner.agent.useSelection(owner)
        owner.agent.respond(owner, confirm: true)
        try await waitUntil { owner.agent.question != nil }
        let calls = await provider.requests
        XCTAssertEqual(calls.count, 2)
        let input = try XCTUnwrap(calls.last).compactMap(\.content).joined(separator: "\n")
        XCTAssertTrue(input.contains("杭州"))
        XCTAssertFalse(input.contains("底稿"))
        XCTAssertFalse(input.contains("确认写入"))
    }

    func testAllToolsAndContextMatchTheCurrentMode() async throws {
        let provider = ScriptedProvider([ask, tool("compose", #"{"text":"第一段"}"#)])
        let owner = try controller(provider)
        defer { owner.stop() }
        owner.agent.start(.optimize, owner: owner)
        try await waitUntil { owner.agent.question != nil }
        owner.agent.note = "按原样写"
        owner.agent.respond(owner)
        try await waitUntil { !owner.agent.active }
        let tools = await provider.offered
        XCTAssertEqual(tools, Array(repeating: [.compose, .ask, .confirm, .reply], count: 2))
        let requests = await provider.requests
        XCTAssertTrue(requests[1].last?.content?.contains("按原样写") == true)
        XCTAssertFalse(try XCTUnwrap(owner.document.effectiveMemory.first).summary.contains("直接成稿"))
        XCTAssertFalse(requests[1].first?.content?.contains("填空") == true)
    }

    func testRestartKeepsUnansweredConfirmationButDoesNotRunIt() async throws {
        let provider = ScriptedProvider([confirm, tool("compose", #"{"text":"第一段"}"#)])
        let owner = try controller(provider)
        owner.agent.instruction = "确认内容"
        owner.agent.start(.custom, owner: owner)
        try await waitUntil { owner.agent.question != nil }
        owner.stop()
        let restored = try controller(provider, url: owner.store.url)
        defer { restored.stop() }
        XCTAssertEqual(restored.agent.question?.context, "仅保留第一段。")
        XCTAssertEqual(restored.agent.question?.confirmation, true)
        XCTAssertFalse(restored.agent.busy)
        let requests = await provider.requests
        XCTAssertEqual(requests.count, 1)
        restored.agent.respond(restored, confirm: true)
        try await waitUntil { !restored.agent.active }
        XCTAssertEqual(restored.document.composition.raw, "第一段")
    }
}
