import XCTest
@testable import StatusBarCore

actor ScriptedProvider: PromptProvider {
    private var replies: [PromptCall]
    private(set) var requests: [[PromptMessage]] = []
    private(set) var offered: [[PromptTool]] = []
    init(_ replies: [PromptCall]) { self.replies = replies }
    func check(key: String) async throws {}
    func complete(_ messages: [PromptMessage], tools: [PromptTool], key: String) async throws -> PromptMessage {
        requests.append(messages)
        offered.append(tools)
        guard !replies.isEmpty else { throw PromptFailure.invalidReply }
        return .init(role: "assistant", content: nil, tool_calls: [replies.removeFirst()])
    }
}

func tool(_ name: String, _ args: String) -> PromptCall {
    .init(id: UUID().uuidString, function: .init(name: name, arguments: args))
}

final class PromptAgentTests: XCTestCase, @unchecked Sendable {
    func testSelectionOnlyAndProtectedTokens() throws {
        var doc = PromptDocument()
        doc.draft = [.init(text: "不发送这部分🍏原话。剩下不变")]
        let r = (doc.draft[0].text as NSString).range(of: "原话")
        let scope = try PromptScope(doc, selection: r, preset: .custom, instruction: "润色")
        let input = try PromptSession(scope).messages.compactMap(\.content).joined()
        XCTAssertTrue(input.contains("原话"))
        XCTAssertFalse(input.contains("不发送这部分"))
        let changed = try scope.applying(.init(text: "新话"))
        XCTAssertEqual(changed.blocks[0].text, "不发送这部分🍏新话。剩下不变")
        doc.draft = [.init(text: "现象：{{项目}}⟦图:ABC⟧")]
        doc.pictures = ["⟦图:ABC⟧":"/仅本机.png"]
        doc.entries = [.init(title:"无关标题")]
        let format = try PromptScope(doc, selection: .init(), preset: .markdown, instruction: "")
        let content = try PromptSession(format).messages.compactMap(\.content).joined()
        XCTAssertTrue(content.contains("⟦图:ABC⟧"))
        XCTAssertFalse(content.contains("无关标题"))
        XCTAssertFalse(content.contains("仅本机"))
        for invalid in ["现象：{{项目}}", "现象：{{项目}}⟦图:DEAD⟧"] {
            XCTAssertThrowsError(try format.applying(.init(text: invalid)))
        }
        let md = try format.applying(.init(text: "**现象：** {{项目}}⟦图:ABC⟧"))
        XCTAssertTrue(md.blocks[0].text.hasPrefix("**"))
    }

    func testRetrievalAndNoUnknownTools() async throws {
        var doc = PromptDocument()
        let part = PromptEntry(title:"项目", blocks:[.init(text:"检查已有{{版本}}")])
        doc.entries = [part, .init(title:"大条目", blocks:[.init(text:String(repeating:"字",count:46001))])]
        let scope = try PromptScope(doc, selection: .init(), preset: .optimize, instruction:"项目")
        let session = try PromptSession(scope)
        XCTAssertFalse(try XCTUnwrap(session.messages.last?.content).contains("检查已有"))
        XCTAssertTrue(session.messages.contains { $0.content?.contains("检查已有") == true })
        let provider = ScriptedProvider([tool("read", "{\"ids\":[\"\(part.id.uuidString)\"]}"),
                                         tool("compose", #"{"text":"先检查已有{{版本}}，然后汇总"}"#)])
        guard case .finished(let result) = try await session.run(provider:provider,key:"test") else { return XCTFail() }
        XCTAssertNil(result.blocks.first?.source)
        XCTAssertTrue(result.blocks[0].text.contains("{{版本}}"))
        let bad = ScriptedProvider([tool("runCommand","{}")])
        do { _ = try await session.run(provider:bad,key:"test"); XCTFail("unknown tool accepted") }
        catch { XCTAssertTrue(error is PromptFailure) }
    }

    func testRepeatedQuestionsAndCustomNoteThenFinish() async throws {
        var turn = PromptTurn(operation: "直接发送", instruction: "做手册", status: .running, work: .init())
        func request() throws -> PromptSession {
            try PromptSession(PromptScope(.init(), selection: .init(), preset: .custom, instruction: turn.instruction, turn: turn))
        }
        var calls = (1...4).map { tool("ask", "{\"question\":\"问题\($0)\",\"options\":[\"甲\",\"乙\"]}") }
        calls.append(tool("compose", #"{"text":"成稿 {{项目}}"}"#))
        let provider = ScriptedProvider(calls)
        for n in 1...4 {
            guard case .question(let q) = try await request().run(provider:provider,key:"test") else { return XCTFail() }
            XCTAssertEqual(q.question, "问题\(n)")
            turn.answers.append(.init(question: q.question, text: "甲\n自定义说明"))
            if n == 4 { turn.work?.mode = .direct }
        }
        guard case .finished(let draft) = try await request().run(provider:provider,key:"test") else { return XCTFail() }
        let requests = await provider.requests, tools = await provider.offered
        XCTAssertEqual(draft.blocks.first?.text,"成稿 {{项目}}")
        XCTAssertTrue(requests.last?.last?.content?.contains("甲\n自定义说明") == true)
        XCTAssertEqual(tools.last,[.compose])
    }

    func testInvalidResponseCannotChangeSourceOrOvershadowNewEdits() async throws {
        var doc = PromptDocument()
        doc.draft = [.init(text:"保留")]
        let scope = try PromptScope(doc, selection:.init(), preset:.optimize, instruction:"")
        let bad = ScriptedProvider([tool("compose", #"{"parts":[{"ref":"L23","text":""}]}"#),
                                    tool("compose", #"{"parts":[{"ref":"D1","text":"篡改"}]}"#)])
        do { _ = try await PromptSession(scope).run(provider:bad,key:"test"); XCTFail("invalid ID accepted") }
        catch { XCTAssertTrue(error is PromptFailure) }
        XCTAssertEqual(doc.composition.raw,"保留")
    }

    @MainActor func testChangeCancelsPendingClarification() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        owner.agent.question = .init(question:"目标",options:["甲","乙"])
        let revision = owner.revision
        owner.type("手动修改", range:NSRange())
        XCTAssertFalse(owner.agent.active)
        XCTAssertGreaterThan(owner.revision,revision)
        XCTAssertEqual(owner.document.composition.raw,"手动修改")
    }

    func testFreeFormQuestionAndPlainAnswer() async throws {
        let raw = "检查{{模块}}里的滚动条"
        let source = PromptEntry(title: "检查", blocks: [.init(text: raw)])
        let doc = PromptDocument(entries: [source], draft: [.init(text: raw)],
                                 memory: [.init(operation: "优化", instruction: "这次看桌面助手")])
        let scope = try PromptScope(doc, selection: .init(), preset: .custom, instruction: "换个控件")
        let provider = ScriptedProvider([
            tool("ask", #"{"question":"这次看哪个控件？","options":[]}"#),
            tool("compose", #"{"text":"检查桌面助手里的删除按钮"}"#)
        ])
        guard case .question(let question) = try await PromptSession(scope).run(provider: provider, key: "test")
        else { return XCTFail("expected a free-form question") }
        XCTAssertTrue(question.options.isEmpty)
        let turn = PromptTurn(operation: "直接发送", instruction: scope.instruction,
                              answers: [.init(question: question.question, text: "删除按钮")], status: .running, work: .init())
        let pending = try PromptSession(PromptScope(doc, selection: .init(), preset: .custom, instruction: scope.instruction, turn: turn))
        guard case .finished(let result) = try await pending.run(provider: provider, key: "test")
        else { return XCTFail("expected a complete draft") }
        XCTAssertEqual(result.blocks[0].text, "检查桌面助手里的删除按钮")
        XCTAssertEqual(doc.entries, [source])
        let requests = await provider.requests
        XCTAssertTrue(requests[0].contains { $0.content?.contains("这次看桌面助手") == true })
        XCTAssertTrue(requests[1].last?.content?.contains("删除按钮") == true)
    }

    @MainActor func testAIOnlyFlattensChangedScopeAndUndoRestoresLinks() throws {
        for preset: PromptPreset in [.optimize, .custom, .markdown] {
            let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
            owner.restore()
            defer { owner.stop() }
            let item = PromptEntry(title: "内容", blocks: [.init(text: "包含{{城市}}")])
            owner.document.entries = [item]
            owner.insert(item)
            owner.insert(item)
            let before = owner.document.draft
            let r = try XCTUnwrap(owner.document.composition.links.first).range
            let scope = try PromptScope(owner.document, selection: r, preset: preset, instruction: "调整")
            XCTAssertEqual(scope.text, "包含{{城市}}")
            let same = try scope.applying(.init(text: scope.text))
            XCTAssertFalse(owner.applyAgentResult(same, turnID: UUID()))
            XCTAssertEqual(owner.document.draft, before)
            let changed = try scope.applying(.init(text: "包含成都"))
            XCTAssertTrue(owner.applyAgentResult(changed, turnID: UUID()))
            XCTAssertEqual(owner.document.draft.compactMap(\.source), [item.id])
            XCTAssertEqual(owner.document.composition.raw, "包含成都\n包含{{城市}}")
            XCTAssertFalse(PromptDisplay(owner.document.composition, show: true).removals.isEmpty)
            owner.undoDraft()
            XCTAssertEqual(owner.document.draft, before)
            owner.redoDraft()
            XCTAssertEqual(owner.document.draft, changed.blocks)
            XCTAssertEqual(owner.document.entries, [item])
        }
    }

    func testLegacyPreferenceUpgradeAndSeparateRules() throws {
        let doc = PromptDocument(draft: [.init(text: "测试")])
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(doc)) as? [String: Any])
        old["instructions"] = [
            "general": "", "markdown": "", "custom": "偏好自然表达",
            "optimize": "围绕原始目标检查遗漏，仅补充必要信息。可自由取用素材，合并重复要求、保留各自的细节，调整语序和结构。保留准确自然的原话，不为改而改。"
        ]
        let store = PromptStore(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        let data = try JSONSerialization.data(withJSONObject: old)
        try data.write(to: store.url)
        var loaded = try store.load()
        XCTAssertEqual(try Data(contentsOf: store.backup), data)
        XCTAssertEqual(loaded.instructions.general, doc.instructions.general)
        XCTAssertEqual(loaded.instructions.optimize, doc.instructions.optimize)
        XCTAssertEqual(loaded.instructions.markdown, doc.instructions.markdown)
        XCTAssertEqual(loaded.instructions.custom, "偏好自然表达")
        let scope = try PromptScope(loaded, selection: .init(), preset: .custom, instruction: "润色")
        let messages = try scope.messages(catalog: "")
        XCTAssertFalse(messages[0].content?.contains("fills") == true)
        XCTAssertFalse(messages[0].content?.contains("偏好自然表达") == true)
        XCTAssertTrue(messages.dropLast().last?.content?.contains("偏好自然表达") == true)
        loaded.instructions.general = ""
        loaded.instructions.custom = ""
        try store.save(loaded)
        let again = try store.load()
        XCTAssertEqual(again.instructions, loaded.instructions)
        let cleared = try PromptScope(again, selection: .init(), preset: .custom, instruction: "润色").messages(catalog: "")
        XCTAssertFalse(cleared.compactMap(\.content).joined().contains("用户偏好\n"))
        XCTAssertEqual(cleared.dropLast().last?.content, "当前操作「直接发送」")
        XCTAssertEqual(cleared.first?.content, messages.first?.content)
    }

    func testEditableGuidanceIsScopedAndReplacesDefaultWritingAdvice() throws {
        var doc = PromptDocument(draft: [.init(text: "测试")])
        let defaults = doc.instructions
        let operations: [(PromptPreset, String)] = [(.optimize, defaults.optimize), (.custom, defaults.custom),
                                                   (.markdown, defaults.markdown)]
        for (preset, own) in operations {
            let scope = try PromptScope(doc, selection: .init(), preset: preset, instruction: "本轮补充要求")
            let messages = try PromptSession(scope).messages
            let system = try XCTUnwrap(messages.first?.content)
            let user = messages.dropFirst().compactMap(\.content).joined()
            let operation = try XCTUnwrap(messages.dropLast().last?.content)
            XCTAssertTrue(messages.dropFirst().allSatisfy { $0.role == "user" })
            XCTAssertTrue(system.contains("本轮要求和澄清回答优先于用户偏好"))
            XCTAssertEqual(system.contains("专用规则优先于共用写作规则"), preset != .markdown)
            XCTAssertFalse(system.contains(own))
            XCTAssertEqual(user.contains(defaults.general), preset != .markdown)
            XCTAssertFalse(operation.contains(defaults.general))
            XCTAssertTrue(operation.hasPrefix("当前操作「\(preset.title)」"))
            XCTAssertTrue(operation.contains(own))
            XCTAssertTrue(messages.last?.content?.contains("本轮补充要求") == true)
            for (other, excluded) in operations where other != preset {
                XCTAssertFalse(user.contains(excluded))
            }
        }
        doc.instructions.optimize = "保留所有重复"
        let modified = try PromptScope(doc, selection: .init(), preset: .optimize, instruction: "").messages(catalog: "")
        XCTAssertTrue(modified.dropLast().last?.content?.contains(doc.instructions.optimize) == true)
        XCTAssertFalse(modified.compactMap(\.content).joined().contains("合并重复"))
    }

    func testBlankAndConflictingPreferencesStayWithinTheirScope() throws {
        var doc = PromptDocument(draft: [.init(text: "测试")])
        doc.instructions.general = "保留原有段落"
        doc.instructions.optimize = "合并所有段落"
        doc.instructions.custom = " \n"
        doc.instructions.markdown = ""
        let custom = doc.instructions.guidance(for: .custom)
        let optimize = doc.instructions.guidance(for: .optimize)
        XCTAssertEqual(custom.shared, "用户偏好\n共用写作规则\n保留原有段落")
        XCTAssertEqual(custom.operation, "当前操作「直接发送」")
        XCTAssertEqual(optimize.shared, custom.shared)
        XCTAssertTrue(optimize.operation.hasSuffix("合并所有段落"))
        let scope = try PromptScope(doc, selection: .init(), preset: .markdown, instruction: "只调整标题")
        let messages = try scope.messages(catalog: "库内素材", dynamic: "检索素材")
        XCTAssertEqual(messages.map(\.role), ["system", "user", "user", "user"])
        XCTAssertEqual(messages.dropLast().last?.content, "当前操作「转 Markdown」")
        XCTAssertTrue(messages.last?.content?.contains("只调整标题") == true)
        doc.instructions.general = ""
        XCTAssertTrue(doc.instructions.guidance(for: .optimize).shared.isEmpty)
        XCTAssertEqual(doc.instructions.guidance(for: .optimize).operation, optimize.operation)
        let oldTurn = PromptTurn(operation: "自由指令", instruction: "草稿")
        XCTAssertTrue(oldTurn.summary.hasPrefix("直接发送"))
        XCTAssertEqual(oldTurn.operation, "自由指令")
    }

    func testMarkdownDefaultUpgradePreservesOverridesAndOtherPages() throws {
        let defaults = PromptInstructions()
        let previous = "按原文层次使用简洁的标题、列表、段落间距和少量加粗。优先保持阅读顺序和列表层级，原文有独立标题或并列事项时，实际添加相应的 Markdown 标记，不给没有标题的短句硬加标题。已有 Markdown 合理时保留，避免重复标记和过度装饰。"
        XCTAssertTrue(defaults.markdown.contains("先充分理解全文的语义"))
        XCTAssertTrue(defaults.markdown.contains("即使原文没有标题"))
        for original in [previous, "不要加标题", "", "  "] {
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 2, "markdown": original, "custom": "按我的习惯写", "general": "", "optimize": "尽量简短"
            ])
            var rules = try JSONDecoder().decode(PromptInstructions.self, from: data)
            XCTAssertTrue(rules.migrateDefaults())
            XCTAssertEqual(rules.markdown, original == previous ? defaults.markdown : original)
            XCTAssertEqual(rules.custom, "按我的习惯写")
            XCTAssertEqual(rules.general, "")
            XCTAssertEqual(rules.optimize, "尽量简短")
            XCTAssertFalse(rules.migrateDefaults())
        }
    }

    func testMarkdownReorganizesOnlySelectionAndRetriesBrokenTokens() async throws {
        let original = "先讨论，不写代码。支持检索{{来源=截图|截图|照片}}⟦图:ABC⟧。仅供个人使用。"
        let doc = PromptDocument(draft: [.init(text: "/goal " + original + "\n其他内容")])
        let range = (doc.composition.raw as NSString).range(of: original)
        let scope = try PromptScope(doc, selection: range, preset: .markdown, instruction: "删掉个人使用那句。")
        let formatted = "## 检索需求\n\n- 支持检索{{来源=截图|截图|照片}}⟦图:ABC⟧。\n- 先讨论，不写代码。"
        let proposal = PromptProposal(text: formatted)
        let provider = ScriptedProvider([
            tool("compose", ###"{"text":"## 检索需求"}"###),
            tool("compose", String(decoding: try JSONEncoder().encode(proposal), as: UTF8.self))
        ])
        guard case .finished(let result) = try await PromptSession(scope).run(provider: provider, key: "test")
        else { return XCTFail() }
        XCTAssertEqual(result.blocks.first?.text, "/goal " + formatted + "\n其他内容")
        let requests = await provider.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.last?.last?.content?.contains("保留未要求改变的原意") == true)
        XCTAssertTrue(requests.first?.first?.content?.contains("「当前编辑要求」优先于排版偏好") == true)
        XCTAssertTrue(requests.first?.last?.content?.contains("删掉个人使用那句") == true)
        XCTAssertFalse(try XCTUnwrap(requests.first).compactMap(\.content).joined().contains("其他内容"))
        let full = try PromptScope(doc, selection: .init(), preset: .markdown, instruction: "")
        XCTAssertThrowsError(try full.applying(proposal))
        XCTAssertNoThrow(try full.applying(.init(text: "/goal " + formatted + "\n其他内容")))
    }

    func testMarkdownRequestOnlyOffersFormattingAndCompose() async throws {
        var doc = PromptDocument(entries: [.init(title: "库内示例")], draft: [.init(text: "标题")],
                                 memory: [.init(operation: "优化提示词", instruction: "本稿之前的要求")])
        doc.instructions.general = "写作前先向我提问"
        doc.instructions.markdown = "使用二级标题"
        let scope = try PromptScope(doc, selection: .init(), preset: .markdown, instruction: "保留标题")
        let provider = ScriptedProvider([tool("compose", "{\"text\":\"## 标题\"}")])
        _ = try await PromptSession(scope).run(provider: provider, key: "test")
        let tools = await provider.offered
        let requests = await provider.requests
        XCTAssertEqual(tools, [[.compose]])
        let sent = try XCTUnwrap(requests.first).compactMap(\.content).joined()
        XCTAssertTrue(sent.contains("使用二级标题"))
        XCTAssertTrue(sent.contains("保留标题"))
        for excluded in ["写作前先向我提问", "本稿之前的要求", "库内示例"] {
            XCTAssertFalse(sent.contains(excluded))
        }
    }
}
