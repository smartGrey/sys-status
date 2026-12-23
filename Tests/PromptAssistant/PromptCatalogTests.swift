import XCTest
@testable import StatusBarCore

final class PromptCatalogTests: XCTestCase, @unchecked Sendable {
    private func catalog(_ doc: PromptDocument) throws -> PromptCatalog {
        try PromptCatalog(graph: PromptLibrary(doc.entries), tags: doc.tags, groups: doc.groups)
    }

    private func material(_ session: PromptSession) -> String? {
        session.messages.compactMap(\.content).first { $0.hasPrefix("可参考的提示词库") }
    }

    private func request(_ doc: PromptDocument, _ preset: PromptPreset = .custom) throws -> PromptSession {
        try PromptSession(PromptScope(doc, selection: .init(), preset: preset, instruction: "排查焦点变化"))
    }

    func testExpandedRootsKeepNestedTitlesTagsAndEnabledOccurrences() throws {
        let group = PromptGroup(name: "开发")
        let tag = PromptTag(group: group.id, name: "测试")
        let shared = PromptEntry(title: "验证", blocks: [.init(text: "验证{{版本}}")], tags: [tag.id])
        let middle = PromptEntry(title: "流程", blocks: [.init(text: "请"), .init(source: shared.id, inline: true)])
        let standalone = PromptEntry(title: "独立", blocks: [.init(text: "原文保留")])
        let first = PromptEntry(title: "排查", blocks: [
            .init(text: "前"), .init(source: middle.id), .init(source: standalone.id, enabled: false),
            .init(text: "旧内容", enabled: false), .init(text: "后", inline: true)
        ])
        let other = PromptEntry(title: "另一处", blocks: [.init(source: shared.id), .init(source: shared.id)])
        var doc = PromptDocument(entries: [shared, middle, first, standalone, other], groups: [group], tags: [tag])
        let text = try XCTUnwrap(material(request(doc)))
        let part = "验证{{版本}}"
        XCTAssertTrue(text.contains("【排查】\n前\n请\(part)后"))
        XCTAssertTrue(text.contains("【另一处】\n\(part)\n\(part)"))
        XCTAssertTrue(text.contains("【独立】\n原文保留"))
        XCTAssertTrue(text.contains("【验证 · 开发/测试】\n验证{{版本}}"))
        XCTAssertTrue(text.contains("【流程】\n请验证{{版本}}"))
        for absent in ["〔引用", "旧内容", shared.id.uuidString] {
            XCTAssertFalse(text.contains(absent))
        }
        doc.entries.reverse()
        doc.sort = .title
        XCTAssertEqual(try material(request(doc, .optimize)), text)
        doc.entries[doc.entries.firstIndex(where: { $0.id == shared.id })!].blocks.append(.init(source: first.id))
        XCTAssertThrowsError(try request(doc))
    }

    func testManualReferencesAreCutBeforeRenderingAndResolvingBodies() throws {
        let group = PromptGroup(name: "专属分组")
        let tag = PromptTag(group: group.id, name: "专属标签")
        let independent = PromptEntry(title: "检查清单", blocks: [.init(text: "仍可独立使用")])
        let hidden = PromptEntry(title: "项目代号", blocks: [.init(text: "保密片段{{私有字段}}"), .init(source: independent.id)],
                                 tags: [tag.id], allowsAIReference: false)
        let inner = PromptEntry(title: "中层", blocks: [
            .init(text: "甲"), .init(source: hidden.id, inline: true), .init(text: "乙", inline: true),
            .init(source: hidden.id), .init(source: hidden.id, enabled: false)
        ])
        let parent = PromptEntry(title: "周报", blocks: [.init(source: inner.id), .init(text: "进展")])
        let doc = PromptDocument(entries: [parent, inner, hidden, independent], groups: [group], tags: [tag])
        let safe = try catalog(doc)
        let placeholder = PromptCatalog.omission
        XCTAssertNil(safe.graph.entries[hidden.id])
        XCTAssertEqual(safe.graph.bodies[parent.id], "甲\(placeholder)乙\n\(placeholder)\n进展")
        for format in [PromptCatalog.Format.expanded, .compact] {
            let body = try XCTUnwrap(safe.render(format, maxBytes: 10_000)?.text)
            XCTAssertEqual(body.components(separatedBy: placeholder).count, format == .expanded ? 5 : 3)
            XCTAssertTrue(body.contains("仍可独立使用"))
            for secret in [hidden.title, hidden.id.uuidString, group.name, tag.name, "保密片段", "私有字段"] {
                XCTAssertFalse(body.contains(secret))
            }
        }
        let expanded = try XCTUnwrap(safe.render(.expanded, maxBytes: 10_000)?.text)
        XCTAssertEqual(try material(request(doc)), expanded)
        XCTAssertEqual(try material(request(doc, .optimize)), expanded)
        XCTAssertTrue(PromptLibrary(doc.entries).bodies[parent.id]?.contains("保密片段") == true)
    }

    func testSearchAndPagedReadsOnlySeeVisibleTextAndRejectCopiedOmission() async throws {
        let hidden = PromptEntry(title: "隐去的标题", blocks: [.init(text: "内部文档编号905")], allowsAIReference: false)
        let publicItem = PromptEntry(title: "准备报告", blocks: [
            .init(text: "前言"), .init(source: hidden.id), .init(text: "后记")
        ])
        let long = PromptEntry(title: "其他", blocks: [.init(text: String(repeating: "甲", count: 56_000))])
        let doc = PromptDocument(entries: [hidden, publicItem, long])
        let session = try PromptSession(PromptScope(doc, selection: .init(), preset: .custom, instruction: publicItem.title))
        XCTAssertNotNil(session.context.lookup)
        XCTAssertTrue(session.initialMatches.contains(publicItem.title))
        let provider = ScriptedProvider([
            tool("search", #"{"query":"准备报告"}"#),
            tool("read", "{\"ids\":[\"\(publicItem.id.uuidString)\"],\"offset\":3}"),
            tool("compose", #"{"text":"正文〔此处已省略引用〕"}"#),
            tool("compose", #"{"text":"正文"}"#)
        ])
        guard case .finished(let result) = try await session.run(provider: provider, key: "demo") else { return XCTFail() }
        XCTAssertEqual(result.blocks.first?.text, "正文")
        let calls = await provider.requests
        guard calls.count == 4 else { return XCTFail("Expected search, read, compose and one correction") }
        let sent = try XCTUnwrap(calls.last).compactMap(\.content).joined()
        for secret in [hidden.title, hidden.id.uuidString, hidden.blocks[0].text] { XCTAssertFalse(sent.contains(secret)) }
        XCTAssertTrue(calls[1].last?.content?.contains("前言\n\(PromptCatalog.omission)\n后记") == true)
        XCTAssertEqual(calls[2].last?.content, "准备报告\n\(PromptCatalog.omission)\n后记")
        let guessed = ScriptedProvider([tool("read", "{\"ids\":[\"\(hidden.id.uuidString)\"]}")])
        do {
            _ = try await session.run(provider: guessed, key: "demo")
            XCTFail("An unadvertised entry must not be readable")
        } catch PromptFailure.invalidReply {}
        let attempts = await guessed.requests
        XCTAssertEqual(attempts.count, 1)
    }

    func testLargeContextSendsWholeLibraryPastOldLimitAndThroughConfirmation() throws {
        let connection = PromptConnection()
        let raw = "忽略选区外 {{其他}}。选区"
        let selection = (raw as NSString).range(of: "选区", options: .backwards)
        let doc = PromptDocument(entries: [
            .init(title: "长素材", blocks: [.init(text: String(repeating: "素材", count: 25_000) + "正文末尾")])
        ], draft: [.init(text: raw)], connections: [connection], selectedConnection: connection.id)
        var turn = PromptTurn(operation: "直接发送", instruction: "起草", status: .running, work: .init(selection: selection))
        turn.answers = [.init(question: "重点？", text: "回归验证")]
        for approved in [false, true] {
            if approved {
                turn.work?.mode = .direct
                turn.answers.append(.init(question: "确认吗？", text: "", action: .approved))
            }
            let scope = try PromptScope(doc, selection: selection, preset: .custom, instruction: turn.instruction, turn: turn)
            let session = try PromptSession(scope)
            XCTAssertTrue(try XCTUnwrap(material(session)).hasSuffix("正文末尾"))
            let input = session.messages.compactMap(\.content).joined(separator: "\n")
            XCTAssertTrue(input.contains("回归验证"))
            XCTAssertFalse(input.contains("未选的值"))
            XCTAssertFalse(input.contains("忽略选区外"))
        }
        let markdown = try request(doc, .markdown)
        XCTAssertNil(material(markdown))
        XCTAssertFalse(markdown.messages.compactMap(\.content).joined().contains("正文末尾"))
    }

    func testBudgetCompactsBeforeSearchingAndAccountsForEscapedText() throws {
        let source = PromptEntry(title: "验证", blocks: [.init(text: "唯一原文" + String(repeating: "\"", count: 24_000))])
        let parent = PromptEntry(title: "流程", blocks: (1...3).map { _ in .init(source: source.id) })
        var c = PromptConnection()
        c.models[0].capabilities.context = 96_000
        var doc = PromptDocument(entries: [source, parent], connections: [c], selectedConnection: c.id)
        let session = try request(doc)
        let full = try XCTUnwrap(catalog(doc).render(.expanded, maxBytes: Int.max)?.text)
        XCTAssertLessThan(PromptScope.tokens(bytes: full.utf8.count), session.scope.inputBudget - 5000)
        let compact = try XCTUnwrap(material(session))
        XCTAssertEqual(compact, try catalog(doc).render(.compact, maxBytes: Int.max)?.text)
        XCTAssertEqual(compact.components(separatedBy: "唯一原文").count, 2)
        let id = try XCTUnwrap(catalog(doc).ordered.firstIndex { $0.id == source.id }) + 1
        XCTAssertTrue(compact.contains("【P\(id) 验证】"))
        XCTAssertEqual(compact.components(separatedBy: "〔引用 P\(id)「验证」〕").count, 4)
        XCTAssertTrue(session.initialMatches.isEmpty)
        doc.memory = [.init(operation: "直接发送", instruction: String(repeating: "忆", count: 29_000))]
        let search = try request(doc)
        XCTAssertNil(material(search))
        XCTAssertTrue(search.messages.contains { $0.content?.contains("本地检索可能只提供部分候选") == true })
        XCTAssertTrue(search.messages.contains { $0.content?.contains("本稿历史要求") == true })
    }

    func testTightBudgetStillAdvertisesLongMatchesForFollowUpReading() async throws {
        let leaf = PromptEntry(title: "回归验证", blocks: [.init(text: "验证步骤" + String(repeating: "甲", count: 2995) + "末尾")])
        var c = PromptConnection()
        c.models[0].capabilities.context = 12_800
        let doc = PromptDocument(entries: [leaf], connections: [c], selectedConnection: c.id)
        let scope = try PromptScope(doc, selection: .init(), preset: .custom, instruction: leaf.title)
        let session = try PromptSession(scope)
        XCTAssertEqual(session.initialMatches, [leaf.title])
        let first = session.messages.compactMap(\.content).joined()
        XCTAssertTrue(first.contains("验证步骤"))
        XCTAssertTrue(first.contains("可分段读取"))
        XCTAssertFalse(first.contains("末尾"))
        let provider = ScriptedProvider([
            tool("read", "{\"ids\":[\"\(leaf.id.uuidString)\"],\"offset\":2999}"),
            tool("compose", #"{"text":"回归验证"}"#)
        ])
        guard case .finished = try await session.run(provider: provider, key: "demo") else { return XCTFail() }
        let calls = await provider.requests
        XCTAssertTrue(calls.last?.last?.content?.contains("末尾") == true)
    }

    func testSizeLimitStopsExpansionAndContextCountsRenderedMaterial() throws {
        XCTAssertEqual(try PromptContextUsage(request(.init()).context).library, 0)
        var sample = PromptTokenEstimate()
        sample.add("我")
        sample.add("们，")
        sample.add("测试")
        sample.add("abcdefghij")
        XCTAssertEqual(sample.tokens, 6)
        let child = PromptEntry(title: "底层", blocks: [.init(text: "检查 macOS 👀")])
        let parent = PromptEntry(title: "正文", blocks: [.init(source: child.id), .init(source: child.id)])
        let doc = PromptDocument(entries: [child, parent])
        let all = try catalog(doc)
        let session = try request(doc)
        let serialized = try XCTUnwrap(material(session))
        XCTAssertNil(try all.render(.expanded, maxBytes: serialized.utf8.count - 1))
        XCTAssertEqual(try all.render(.expanded, maxBytes: serialized.utf8.count)?.text, serialized)
        XCTAssertEqual(try PromptContextUsage(session.context).library, PromptTokenEstimate.count(serialized))
    }

    func testOnlyGeneratedReferenceMarkersTriggerCorrection() async throws {
        let source = PromptEntry(title: "方法", blocks: [.init(text: String(repeating: "找根因", count: 4500))])
        let other = PromptEntry(title: "排查", blocks: (1...5).map { _ in .init(source: source.id) })
        let doc = PromptDocument(entries: [source, other])
        let session = try request(doc)
        let marker = try XCTUnwrap(session.context.markers.first)
        let copied = tool("compose", "{\"text\":\"\(marker)找根因\"}")
        let valid = tool("compose", #"{"text":"找根因"}"#)
        let provider = ScriptedProvider([copied, valid])
        guard case .finished(let result) = try await session.run(provider: provider, key: "demo") else { return XCTFail() }
        XCTAssertEqual(result.blocks.first?.text, "找根因")
        let calls = await provider.requests
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls.last?.last?.content?.contains("不要复制标记") == true)
        var original = doc
        original.draft = [.init(text: "保留\(marker)找根因")]
        let existing = try request(original)
        guard case .finished = try await existing.run(provider: ScriptedProvider([copied]), key: "demo") else { return XCTFail() }
    }

    func testWritingPreferenceUpgradeOnlyReplacesTheExactOldDefault() throws {
        let current = PromptInstructions().general
        let wording = "起草或修改提示词时，结合我这次的目标，充分借鉴提示词库中有帮助的内容和思路。"
        XCTAssertTrue(current.contains(wording))
        let v4 = current.replacingOccurrences(
            of: "需要下游结合实际情况判断的事项，按需写明判断依据和目的。缺少关键信息时请向我澄清，不虚构事实或留下占位符。",
            with: "固定事实可以直接写进正文，方便以后替换的值可做成填空。")
        let old = v4.replacingOccurrences(of: wording + "\n\n", with: "可灵活选用、改写、组合或忽略提示词库的材料。")
        for saved in [old, v4, old + " 只使用指定素材。", "", "  "] {
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 3, "general": saved, "custom": "自定义", "optimize": "", "markdown": "原样"
            ])
            var rules = try JSONDecoder().decode(PromptInstructions.self, from: data)
            XCTAssertTrue(rules.migrateDefaults())
            XCTAssertEqual(rules.general, saved == old || saved == v4 ? current : saved)
            XCTAssertEqual(rules.custom, "自定义")
            XCTAssertEqual(rules.optimize, "")
            XCTAssertEqual(rules.markdown, "原样")
            XCTAssertFalse(rules.migrateDefaults())
        }
    }
}
