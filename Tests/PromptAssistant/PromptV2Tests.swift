import AppKit
import XCTest
@testable import StatusBarCore

final class PromptV2Tests: XCTestCase {
    func testV1UpgradePreservesDraftAndOldKeychainIdentity() throws {
        let url = AppDataFile.prompts.url(in: try temporaryDirectory())
        let store = PromptStore(url: url)
        let group = PromptGroup(name: "用途")
        let tag = PromptTag(group: group.id, name: "复查")
        let old = PromptEntry(title: "通用", blocks: [.init(text: "引用正文")], tags: [tag.id])
        let combined = PromptEntry(title: "两段", blocks: [.init(text: "首段"), .init(source: old.id)])
        let fixture = PromptDocument(enabled: true, entries: [old, combined], groups: [group], tags: [tag],
            draft: [.init(source: old.id, text: "本次改写{{字段}}"), .init(text: "停用段落", enabled: false)])
        var v1 = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture)) as? [String: Any])
        for key in ["memory", "instructions", "draftID", "connections", "recovered"] { v1.removeValue(forKey: key) }
        v1["version"] = 1
        v1["sort"] = "最近使用"
        v1["aiEnabled"] = true
        v1["shortcut"] = ["keyCode": 48]
        var entries = try XCTUnwrap(v1["entries"] as? [[String: Any]])
        entries[0]["template"] = false
        entries[1]["template"] = true
        v1["entries"] = entries
        let original = try JSONSerialization.data(withJSONObject: v1)
        try original.write(to: url)
        var document = try store.load()
        XCTAssertEqual(try Data(contentsOf: store.migrationBackup), original)
        XCTAssertEqual(document.version, 2)
        XCTAssertEqual(document.connection?.credentials.account, "deepseek")
        XCTAssertEqual(document.sort, .updated)
        XCTAssertEqual(document.tags, [tag])
        XCTAssertEqual(document.entries, [old, combined])
        XCTAssertEqual(document.composition.raw, "本次改写{{字段}}")
        XCTAssertNil(document.draft.first?.source)
        XCTAssertEqual(PromptComposition(document.recovered).raw, "停用段落")
        document.memory.append(.init(operation: "优化", instruction: "保留原文"))
        try store.save(document)
        let again = try store.load()
        XCTAssertEqual(again.draftID, document.draftID)
        XCTAssertEqual(again.memory, document.memory)
        XCTAssertEqual(try Data(contentsOf: store.migrationBackup), original)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("shortcut"))
    }

    func testNestedReferenceEdgesCycleProtectionAndDeletion() throws {
        let leaf = PromptEntry(title: "底层", blocks: [.init(text: "正文"), .init(text: "停用", enabled: false)])
        let mid = PromptEntry(title: "中层", blocks: [.init(text: "之前"), .init(source: leaf.id, inline: true)])
        let top = PromptEntry(title: "上层", blocks: [.init(source: mid.id), .init(source: leaf.id, enabled: false), .init(source: mid.id)])
        var doc = PromptDocument(entries: [top, mid, leaf])
        try doc.validate()
        let graph = PromptLibrary(doc.entries)
        XCTAssertEqual(graph.circularChoices(for: leaf.id), [top.id, mid.id, leaf.id])
        XCTAssertEqual(graph.bodies[top.id], "之前正文\n之前正文")
        var bad = doc
        bad.entries[2].blocks.append(.init(source: top.id, enabled: false))
        XCTAssertThrowsError(try bad.validate())
        doc.remove(mid)
        XCTAssertEqual(PromptLibrary(doc.entries).bodies[top.id], graph.bodies[top.id])
        XCTAssertEqual(doc.entries[0].sources, [leaf.id])
        try doc.validate()
    }

    func testLocalMatchChoosesWholeKeepsOccurrencesAndSkipsWeakEvidence() throws {
        let part = PromptEntry(title: "条目", blocks: [.init(text: "请说明你的判断依据")])
        let whole = PromptEntry(title: "组合", blocks: [.init(source: part.id), .init(text: "逐个向我提问")])
        let weak = PromptEntry(title: "泛句", blocks: [.init(text: "你帮我看一下")])
        let index = PromptMatcher(.init([part, whole, weak]))
        let sample = "请说明你的判断依据，逐个向我提问"
        let draft = "🌳\(sample)！\(sample)。"
        let hits = index.matches(draft)
        XCTAssertEqual(hits.map(\.source), [whole.id, whole.id])
        XCTAssertEqual(Set(hits.map(\.id)).count, 2)
        XCTAssertEqual(hits.map(\.sourceIndex), [0, 0])
        XCTAssertEqual(hits.map(\.partial), [false, false])
        XCTAssertEqual(hits.map { (draft as NSString).substring(with: $0.range) }, [sample, sample])
        XCTAssertEqual(index.matches("请说明你的判断依据，逐个向他提问").first?.source, part.id)
        XCTAssertTrue(index.matches("你帮我看一下 /Users/请说明你的判断依据").isEmpty)
        let long = PromptEntry(title: "局部", blocks: [.init(text: "请说明你的判断依据并且逐个向我提问")])
        XCTAssertEqual(PromptMatcher(.init([long])).matches("请说明你的判断依据并且逐个向他提问").first?.partial, true)
    }

    @MainActor func testAIDeletionsStayOutOfCopyAndNextEdit() throws {
        let owner = PromptController(url: AppDataFile.prompts.url(in: try temporaryDirectory()))
        owner.restore()
        defer { owner.stop() }
        let sample = "🍏原话{{字段}}句末旧文"
        owner.type(sample, range: .init())
        let scope = try PromptScope(owner.document, selection: .init(), preset: .custom, instruction: "润色")
        let changed = try scope.applying(.init(text: "🍏新句{{字段}}句末"))
        owner.change(.ai(UUID())) { $0.draft = changed.blocks }
        let doc = owner.document
        let shown = PromptDisplay(doc.composition, show: true)
        XCTAssertEqual(shown.removals.map(\.text), ["原话", "旧文"])
        XCTAssertEqual(shown.rawRange(shown.removals[0].range).length, 0)
        XCTAssertEqual(shown.rawRange(shown.displayRange(doc.composition.full)), doc.composition.full)
        XCTAssertTrue(PromptDisplay(doc.composition, show: false).removals.isEmpty)
        let view = PromptTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 300))
        view.configure(owner)
        XCTAssertTrue(view.string.contains("原话"))
        view.selectAll(nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(owner.copyDraft(to: board))
        XCTAssertEqual(board.string(forType: .string), "🍏新句{{字段}}句末")
        owner.select(.init(location: doc.composition.length, length: 0))
        owner.type("！", range: owner.selection)
        XCTAssertEqual(owner.document.draft[0].marks?.compactMap(\.removed), ["原话", "旧文"])
        let next = try PromptScope(owner.document, selection: .init(), preset: .custom, instruction: "继续")
        XCTAssertEqual(next.text, "🍏新句{{字段}}句末！")
        owner.undoDraft()
        owner.undoDraft()
        XCTAssertEqual(owner.document.composition.raw, sample)
        owner.redoDraft()
        XCTAssertEqual(owner.document.composition.raw, doc.composition.raw)
    }

    @MainActor func testRepeatedInsertionAndResetKeepLibrarySettingsAndUsage() throws {
        let url = AppDataFile.prompts.url(in: try temporaryDirectory())
        let owner = PromptController(url: url)
        owner.restore()
        defer { owner.stop() }
        let entry = PromptEntry(title: "引用", blocks: [.init(text: "多次插入{{城市}}")])
        let turn = PromptTurn(operation: "优化", instruction: "强调目标")
        let connection = PromptConnection()
        owner.document = PromptDocument(entries: [entry], connections: [connection], selectedConnection: connection.id, memory: [turn])
        owner.insert(entry)
        owner.insert(entry)
        owner.type("首次", range: .init(location: 0, length: 2))
        XCTAssertEqual(owner.document.composition.raw, "首次\n多次插入{{城市}}")
        let draft = owner.document.draftID
        owner.usage.record(nil, connection: connection, draft: draft, turn: turn.id)
        owner.agent.question = .init(question: "测试", options: ["甲","乙"])
        owner.resetDraft()
        let saved = try owner.store.load()
        XCTAssertFalse(owner.agent.active)
        XCTAssertNotEqual(saved.draftID, draft)
        XCTAssertTrue(saved.draft.isEmpty && saved.memory.isEmpty)
        XCTAssertTrue(owner.history.back.isEmpty && owner.history.forward.isEmpty)
        XCTAssertEqual(saved.entries, [entry])
        XCTAssertEqual(saved.connection, connection)
        let stats = PromptUsageStore(url: url.deletingPathExtension().appendingPathExtension("usage.json"))
        XCTAssertEqual(stats.totals(.draft, draft: saved.draftID, connection: nil, model: nil).requests, 0)
        XCTAssertEqual(stats.totals(.today, draft: saved.draftID, connection: nil, model: nil).requests, 1)
    }

    func testRulesHistoryAndStableLibraryPrefixOnlySendSelection() throws {
        let group = PromptGroup(name: "讨论")
        let tag = PromptTag(group: group.id, name: "追问")
        let item = PromptEntry(title: "示例", blocks: [.init(text: "不必照搬的材料")], tags: [tag.id])
        let nested = PromptEntry(title: "组合", blocks: [.init(source: item.id), .init(text: "隐藏的材料", enabled: false)])
        let turn = PromptTurn(operation: "优化", instruction: "原始建议", answers: [.init(question: "问题一", text: "回答一")])
        let sample = "不相关的内容{{地点}}。修改{{主题}}"
        var doc = PromptDocument(entries: [item,nested], groups: [group], tags: [tag], draft: [.init(text: sample)],
                                 memory: [turn])
        doc.instructions.general = "通用规则"
        doc.instructions.custom = "自定义规则"
        let range = (sample as NSString).range(of: "修改{{主题}}")
        func messages(_ preset: PromptPreset) throws -> [String] {
            try PromptSession(PromptScope(doc, selection: range, preset: preset, instruction: "补充一下")).messages.compactMap(\.content)
        }
        let first = try messages(.custom)
        let all = first.joined()
        for included in ["通用规则", "自定义规则", "示例", "讨论/追问", "【组合】\n不必照搬的材料",
                         "原始建议", "问题一", "回答一", "修改{{主题}}"] {
            XCTAssertTrue(all.contains(included), included)
        }
        for excluded in ["不相关的内容", "不相关的值", "隐藏的材料"] { XCTAssertFalse(all.contains(excluded)) }
        let markdown = try messages(.markdown).joined()
        XCTAssertFalse(markdown.contains("不必照搬的材料"))
        XCTAssertFalse(markdown.contains("原始建议"))
        XCTAssertFalse(markdown.contains("通用规则"))
        XCTAssertFalse(markdown.contains("自定义规则"))
        XCTAssertTrue(markdown.contains(doc.instructions.markdown))
        doc.memory = []
        doc.entries.reverse()
        XCTAssertEqual(Array(try messages(.custom).prefix(3)), Array(first.prefix(3)))
        let scope = try PromptScope(doc, selection: range, preset: .custom, instruction: "润色")
        XCTAssertEqual(try scope.applying(.init(text: "改动看花")).blocks.first?.text, "不相关的内容{{地点}}。改动看花")
        XCTAssertThrowsError(try scope.applying(.init(text: "/goal 修改{{主题}}")))
        XCTAssertNoThrow(try PromptScope(doc, selection: .init(location: range.location + 3, length: 1), preset: .custom, instruction: "润色"))
    }

    func testProviderConfigurationAndCapabilitySpecificRequests() throws {
        let list = Data(#"{"data":[{"id":"m","context_window":65536,"max_output_tokens":8192,"effort":{"supported_levels":["low","high"]}},{"id":"m"},{"id":"other","output_modalities":["image"]}]}"#.utf8)
        let models = try PromptAPIClient.parseModels(list, deepSeek: true)
        XCTAssertEqual(models.map(\.id), ["m"])
        XCTAssertEqual(models.first?.capabilities.context, 65536)
        XCTAssertEqual(models.first?.capabilities.efforts, [.none, .low, .high])
        let first = PromptConnection(models: models, selected: "m")
        let other = PromptConnection(name: "本机", address: "http://127.0.0.1:8000/v1/chat/completions/",
                                     models: [.init(id: "custom")], selected: "custom")
        XCTAssertNotEqual(first.credentials.account, other.credentials.account)
        XCTAssertEqual(other.baseURL?.absoluteString, "http://127.0.0.1:8000/v1")
        for unsafe in ["http://remote.example", "https://x@remote.example", "https://host?key=123", "file:///tmp"] {
            XCTAssertNil(PromptConnection(address: unsafe).baseURL)
        }
        func payload(_ connection: PromptConnection, fast: Bool) throws -> [String: Any] {
            let client = PromptAPIClient(connection: connection, formatting: fast)
            let bytes = try client.payload([.init(role: "user", content: "测试")], tools: [.compose], stream: true)
            let request = try client.request("chat/completions", key: "test-token", body: bytes)
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("test-token"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        }
        XCTAssertEqual(try payload(first, fast: false)["reasoning_effort"] as? String, "high")
        XCTAssertEqual(try payload(first, fast: true)["reasoning_effort"] as? String, "none")
        XCTAssertEqual(try payload(first, fast: true)["tool_choice"] as? String, "required")
        XCTAssertNil(try payload(first, fast: false)["tool_choice"])
        XCTAssertNil(try payload(other, fast: true)["tool_choice"])
        XCTAssertNil(try payload(other, fast: false)["thinking"])
        XCTAssertNil(try payload(other, fast: false)["reasoning_effort"])
    }

    func testStreamingToolArgumentsAndIncompleteResponses() throws {
        var reply = PromptReply()
        try reply.accept(Data(#"{"choices":[{"delta":{"role":"assistant","reasoning_content":"internal","reasoning_summary":"public","tool_calls":[{"index":0,"id":"call","function":{"name":"compose","arguments":"{\"text\":"}}]}}]}"#.utf8))
        XCTAssertThrowsError(try reply.message())
        try reply.accept(Data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"成稿\"}"}}]},"finish_reason":"tool_calls"}]}"#.utf8))
        try reply.accept(Data(#"{"choices":[],"usage":{"prompt_tokens":88,"completion_tokens":24,"prompt_tokens_details":{"cached_tokens":48}}}"#.utf8))
        XCTAssertEqual(try reply.message().tool_calls?.first?.function.arguments, #"{"text":"成稿"}"#)
        XCTAssertEqual(reply.summary, "public")
        XCTAssertEqual(reply.usage?.cached, 48)
        var truncated = PromptReply()
        try truncated.accept(Data(#"{"choices":[{"finish_reason":"length","message":{"role":"assistant","tool_calls":[{"id":"call","function":{"name":"compose","arguments":"{}"}}]}}]}"#.utf8))
        XCTAssertThrowsError(try truncated.message()) { error in
            guard case PromptFailure.truncated = error else { return XCTFail() }
        }
        var normal = PromptReply()
        try normal.accept(Data(#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"call","function":{"name":"compose","arguments":"{}"}}]}}]}"#.utf8))
        XCTAssertEqual(try normal.message().tool_calls?.first?.function.name, "compose")
        XCTAssertNil(normal.usage)
    }

    @MainActor func testUsageTalliesOnlyMeasuredSamplesAndFiltersByTurn() throws {
        let url = try temporaryDirectory().appendingPathComponent("usage.json")
        let store = PromptUsageStore(url: url)
        let draft = UUID(), first = UUID(), second = UUID()
        let a = PromptConnection(), b = PromptConnection(selected: "other")
        let sample = try JSONDecoder().decode(PromptUsage.self, from: Data(#"{"prompt_cache_hit_tokens":30,"prompt_cache_miss_tokens":50,"completion_tokens":40}"#.utf8))
        let limited = try JSONDecoder().decode(PromptUsage.self, from: Data(#"{"prompt_tokens":50}"#.utf8))
        store.record(sample, connection: a, draft: draft, turn: first)
        store.record(limited, connection: a, draft: draft, turn: first)
        store.record(nil, connection: b, draft: draft, turn: second)
        store.record(sample, connection: b, draft: nil, turn: nil)
        let total = store.totals(.draft, draft: draft, connection: nil, model: nil)
        XCTAssertEqual(total.requests, 3)
        XCTAssertEqual(total.input, 130)
        XCTAssertEqual(total.output, 40)
        XCTAssertEqual(total.hitRate, 0.375)
        XCTAssertEqual(total.miss, 50)
        XCTAssertEqual(total.cachedRequests, 1)
        XCTAssertNil(store.totals(.round, draft: draft, connection: nil, model: nil).hitRate)
        XCTAssertEqual(store.totals(.round, draft: draft, connection: a.id, model: nil).requests, 0)
        XCTAssertEqual(store.totals(.month, draft: draft, connection: nil, model: "other").requests, 2)
    }
}
