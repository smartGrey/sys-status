import XCTest
@testable import StatusBarCore

private actor ScriptedProvider: PromptProvider {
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

private func tool(_ name: String, _ args: String) -> PromptCall {
    .init(id: UUID().uuidString, function: .init(name: name, arguments: args))
}

final class PromptAgentTests: XCTestCase, @unchecked Sendable {
    func testSelectionOnlyAndProtectedTokens() throws {
        var doc = PromptDocument()
        doc.draft = [.init(text: "不发送这部分🍏原话。剩下不变")]
        let r = (doc.draft[0].text as NSString).range(of: "原话")
        let scope = try PromptScope(doc, selection: r, preset: .custom, instruction: "润色")
        let input = try PromptSession(scope).messages.last?.content
        XCTAssertFalse(try XCTUnwrap(input).contains("不发送这部分"))
        let changed = try scope.applying(.init(text: "新话"))
        XCTAssertEqual(changed.blocks[0].text, "不发送这部分🍏新话。剩下不变")
        doc.draft = [.init(text: "现象：{{项目}}⟦图:ABC⟧")]
        doc.pictures = ["⟦图:ABC⟧":"/仅本机.png"]
        doc.entries = [.init(title:"无关标题")]
        let format = try PromptScope(doc, selection: .init(), preset: .markdown, instruction: "")
        let content = try XCTUnwrap(PromptSession(format).messages.last?.content)
        XCTAssertFalse(content.contains("无关标题"))
        XCTAssertFalse(content.contains("仅本机"))
        for invalid in ["原文：{{项目}}⟦图:ABC⟧", "现象：{{其他}}⟦图:ABC⟧", "现象：{{项目}}", "现象：{{项目}}⟦图:DEAD⟧"] {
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
        XCTAssertEqual(PromptField.unique(in: result.blocks).first?.name,"版本")
        let bad = ScriptedProvider([tool("runCommand","{}")])
        do { _ = try await session.run(provider:bad,key:"test"); XCTFail("unknown tool accepted") }
        catch { XCTAssertTrue(error is PromptFailure) }
    }

    func testRepeatedQuestionsAndCustomNoteThenFinish() async throws {
        let first = try PromptScope(.init(), selection: .init(), preset: .custom, instruction:"做手册")
        var session = try PromptSession(first)
        var calls = (1...4).map { tool("ask", "{\"question\":\"问题\($0)\",\"options\":[\"甲\",\"乙\"]}") }
        calls.append(tool("compose", #"{"text":"成稿 {{项目}}"}"#))
        let provider = ScriptedProvider(calls)
        for n in 1...4 {
            guard case .question(let q,let pending) = try await session.run(provider:provider,key:"test") else { return XCTFail() }
            XCTAssertEqual(q.question, "问题\(n)")
            session = pending
            session.answer("甲\n自定义说明",finish:n == 4)
        }
        guard case .finished(let draft) = try await session.run(provider:provider,key:"test") else { return XCTFail() }
        let requests = await provider.requests, tools = await provider.offered
        XCTAssertEqual(draft.blocks.first?.text,"成稿 {{项目}}")
        XCTAssertEqual(requests.last?.last?.content,"甲\n自定义说明")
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

    func testFreeFormQuestionAndFieldAssignments() async throws {
        let raw = "检查{{模块}}里的滚动条"
        let source = PromptEntry(title: "检查", blocks: [.init(text: raw)])
        let doc = PromptDocument(entries: [source], draft: [.init(text: raw)],
                                 memory: [.init(operation: "优化", instruction: "这次看桌面助手")])
        let scope = try PromptScope(doc, selection: .init(), preset: .custom, instruction: "换个控件")
        let provider = ScriptedProvider([
            tool("ask", #"{"question":"这次看哪个控件？","options":[]}"#),
            tool("compose", #"{"text":"检查{{模块}}里的{{控件}}","fills":[{"name":"模块","value":"桌面助手"},{"name":"控件","value":"删除按钮"}]}"#)
        ])
        guard case .question(let question, var pending) = try await PromptSession(scope).run(provider: provider, key: "test")
        else { return XCTFail("expected a free-form question") }
        XCTAssertTrue(question.options.isEmpty)
        pending.answer("删除按钮", finish: false)
        guard case .finished(let result) = try await pending.run(provider: provider, key: "test")
        else { return XCTFail("expected a complete draft") }
        XCTAssertEqual(PromptField.render(result.blocks, values: result.values), "检查桌面助手里的删除按钮")
        XCTAssertEqual(result.blocks[0].text, "检查{{模块}}里的{{控件}}")
        XCTAssertEqual(doc.entries, [source])
        let requests = await provider.requests
        XCTAssertTrue(requests[0].contains { $0.content?.contains("这次看桌面助手") == true })
        XCTAssertEqual(requests[1].last?.content, "删除按钮")
    }

    @MainActor func testFillOnlyTurnClearsStaleEditsAndUndoRestoresThem() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        var previous = PromptBlock(text: "旧标题\n{{城市}}")
        previous.revise(.init(location: 0, length: 1), to: "新")
        owner.change(.ai) { $0.draft = [previous] }
        let scope = try PromptScope(owner.document, selection: .init(), preset: .custom, instruction: "填成都")
        let result = try scope.applying(.init(text: scope.text, fills: [.init(name: "城市", value: "成都")]))
        XCTAssertTrue(owner.applyAgentResult(result))
        XCTAssertNil(owner.document.draft.first?.marks)
        XCTAssertEqual(owner.selection.location, "新标题\n".utf16.count)
        owner.undoDraft()
        XCTAssertEqual(owner.document.draft, [previous])
        XCTAssertTrue(owner.document.values.isEmpty)
        owner.redoDraft()
        XCTAssertNil(owner.document.draft.first?.marks)
        XCTAssertEqual(owner.document.values["城市"], "成都")
    }

    @MainActor func testValueOnlyResultAndCompleteUndo() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        owner.type("{{模块}}和{{模块}}", range: .init())
        let original = owner.document.draft
        let scope = try PromptScope(owner.document, selection: .init(), preset: .optimize, instruction: "")
        let result = try scope.applying(.init(text: scope.text, fills: [.init(name: "模块", value: "桌面助手")]))
        XCTAssertEqual(result.blocks, original)
        XCTAssertTrue(owner.applyAgentResult(result))
        XCTAssertFalse(owner.applyAgentResult(result))
        XCTAssertTrue(owner.history.canUndoAI)
        XCTAssertEqual(owner.document.values, ["模块": "桌面助手"])
        owner.undoDraft()
        XCTAssertTrue(owner.document.values.isEmpty)
        owner.redoDraft()
        XCTAssertEqual(owner.document.values["模块"], "桌面助手")
        let next = try PromptScope(owner.document, selection: .init(), preset: .custom, instruction: "改为正文")
        let plain = try next.applying(.init(text: "检查桌面助手的{{控件}}"))
        XCTAssertTrue(plain.values.isEmpty)
        XCTAssertTrue(owner.applyAgentResult(plain))
        owner.undoDraft()
        XCTAssertEqual(owner.document.draft, original)
        XCTAssertEqual(owner.document.values["模块"], "桌面助手")
    }

    func testScopedValuesCannotAffectUnselectedTextOrDefaults() throws {
        let value = "选中{{模块=桌面助手}}"
        let raw = value + "，另一个{{模块}}，{{位置}}"
        let doc = PromptDocument(draft: [.init(text: raw)], values: ["位置":"右上角"])
        let scope = try PromptScope(doc, selection: NSRange(location: 0, length: value.utf16.count),
                                    preset: .custom, instruction: "只改选区")
        XCTAssertThrowsError(try scope.applying(.init(text: value, fills: [.init(name:"位置", value:"左")])))
        XCTAssertThrowsError(try scope.applying(.init(text: value, fills: [.init(name:"模块", value:"其他")])))
        XCTAssertThrowsError(try scope.applying(.init(text: "选中{{模块=其他}}")))
        let independent = try scope.applying(.init(text: value + "{{新位置}}", fills: [.init(name: "新位置", value: "左")]))
        XCTAssertEqual(independent.values, ["位置":"右上角", "新位置":"左"])
        XCTAssertThrowsError(try scope.applying(.init(text: value, fills: [.init(name: "未知", value: "")])))
        let format = try PromptScope(doc, selection: .init(), preset: .markdown, instruction: "")
        XCTAssertThrowsError(try format.applying(.init(text: raw, fills: [.init(name: "位置", value: "左")])))
    }

    func testInvalidFieldAssignmentRetriesAndPlainTextReplyRemainsSupported() async throws {
        let doc = PromptDocument(draft: [.init(text: "/goal {{名称}}⟦图:ABC⟧")])
        let scope = try PromptScope(doc, selection: .init(), preset: .custom, instruction: "名称换成示例")
        let provider = ScriptedProvider([
            tool("compose", #"{"text":"/goal 示例⟦图:ABC⟧","fills":[{"name":"漏掉","value":"示例"}]}"#),
            tool("compose", #"{"text":"/goal 示例⟦图:ABC⟧"}"#)
        ])
        guard case .finished(let result) = try await PromptSession(scope).run(provider: provider, key: "test")
        else { return XCTFail() }
        XCTAssertEqual(result.blocks[0].text, "/goal 示例⟦图:ABC⟧")
        XCTAssertThrowsError(try scope.applying(.init(text: "示例⟦图:ABC⟧")))
        XCTAssertThrowsError(try scope.applying(.init(text: "/goal 示例")))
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
        XCTAssertTrue(messages[0].content?.contains("fills") == true)
        XCTAssertFalse(messages[0].content?.contains("偏好自然表达") == true)
        XCTAssertTrue(messages[1].content?.contains("偏好自然表达") == true)
        loaded.instructions.general = ""
        loaded.instructions.custom = ""
        try store.save(loaded)
        let again = try store.load()
        XCTAssertEqual(again.instructions, loaded.instructions)
        let cleared = try PromptScope(again, selection: .init(), preset: .custom, instruction: "润色").messages(catalog: "")
        XCTAssertEqual(cleared.count, 2)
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
            let preferences = try XCTUnwrap(messages[1].content)
            XCTAssertEqual(messages[1].role, "user")
            XCTAssertTrue(system.contains("本轮要求和澄清回答优先于用户偏好"))
            XCTAssertEqual(system.contains("专用规则优先于共用写作规则"), preset != .markdown)
            XCTAssertFalse(system.contains(own))
            XCTAssertEqual(preferences.contains(defaults.general), preset != .markdown)
            XCTAssertTrue(preferences.contains(own))
            XCTAssertTrue(messages.last?.content?.contains("本轮补充要求") == true)
            for (other, excluded) in operations where other != preset {
                XCTAssertFalse(preferences.contains(excluded))
            }
        }
        doc.instructions.optimize = "保留所有重复"
        let modified = try PromptScope(doc, selection: .init(), preset: .optimize, instruction: "").messages(catalog: "")
        XCTAssertTrue(modified[1].content?.contains(doc.instructions.optimize) == true)
        XCTAssertFalse(modified.compactMap(\.content).joined().contains("合并重复"))
    }

    func testBlankAndConflictingPreferencesStayWithinTheirScope() throws {
        var doc = PromptDocument(draft: [.init(text: "测试")])
        doc.instructions.general = "保留原有段落"
        doc.instructions.optimize = "合并所有段落"
        doc.instructions.custom = " \n"
        doc.instructions.markdown = ""
        XCTAssertEqual(doc.instructions.guidance(.custom), "共用写作规则\n保留原有段落")
        XCTAssertEqual(doc.instructions.guidance(.optimize), "共用写作规则\n保留原有段落\n\n「优化提示词」专用规则\n合并所有段落")
        let scope = try PromptScope(doc, selection: .init(), preset: .markdown, instruction: "只调整标题")
        let messages = try scope.messages(catalog: "库内素材", dynamic: "检索素材")
        XCTAssertEqual(messages.map(\.role), ["system", "user"])
        XCTAssertTrue(messages.last?.content?.contains("只调整标题") == true)
        doc.instructions.general = ""
        XCTAssertEqual(doc.instructions.guidance(.optimize), "「优化提示词」专用规则\n合并所有段落")
        let oldTurn = PromptTurn(operation: "自由指令", instruction: "草稿")
        XCTAssertTrue(oldTurn.summary.hasPrefix("直接发送"))
        XCTAssertEqual(oldTurn.operation, "自由指令")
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
