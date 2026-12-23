import Foundation

struct PromptSession: Sendable {
    private(set) var context: PromptContext
    var scope: PromptScope { context.scope }
    private(set) var messages: [PromptMessage] = []
    private var index: PromptIndex?
    private var names: [UUID: String] = [:]
    private var items: [String: PromptEntry] = [:]
    private var library = PromptLibrary([])
    private var advertised = Set<String>()
    private(set) var initialMatches: [String] = []
    private var report: @Sendable (PromptEvent) async -> Void

    enum Response: Sendable {
        case question(PromptQuestion)
        case reply(String)
        case finished(PromptResult)
    }

    init(_ scope: PromptScope, report: @escaping @Sendable (PromptEvent) async -> Void = { _ in }) throws {
        try self.init(context: PromptContext(scope), report: report)
    }

    private init(context: PromptContext, report: @escaping @Sendable (PromptEvent) async -> Void) throws {
        self.context = context
        self.report = report
        messages = context.input.messages
        guard context.compression == nil else { return }
        guard PromptRequestInput.cost(messages) < scope.inputBudget else { throw PromptFailure.tooLarge }
        guard let catalog = context.lookup else { return }
        library = catalog.graph
        for item in catalog.ordered {
            names[item.id] = catalog.searchHeader(item)
            items[item.id.uuidString] = item
        }
        index = PromptIndex(document: scope.doc, entries: catalog.ordered, library: library, includeFolders: false)
        let latest = scope.turn?.answers.last?.text ?? ""
        let query = String((String(latest.prefix(400)) + " " + scope.instruction + " " + scope.text).prefix(1200))
        let related = search(query, budget: context.searchBudget)
        self.context.input.related = related
        messages = self.context.input.messages
    }

    private mutating func search(_ query: String, budget: Int) -> String {
        let results = index?.rank(query, semantic: true) ?? []
        var output = "", left = budget
        for id in results.prefix(8) {
            guard let name = names[id], let text = library.bodies[id], left > 60 else { break }
            let header = name + "\n"
            let suffix = "…（可分段读取）"
            let room = left - PromptRequestInput.cost([.init(role: "tool", content: header + suffix + "\n\n")])
            var length = min(1800, room)
            while length > 0 {
                let body = text.prefix(length)
                let line = header + body + (body.endIndex < text.endIndex ? suffix : "") + "\n\n"
                let cost = PromptRequestInput.cost([.init(role: "tool", content: line)])
                // Escapes and multi-scalar characters can still exceed the estimate.
                guard cost <= left else { length /= 2; continue }
                output += line
                left -= cost
                advertised.insert(id.uuidString)
                if let item = items[id.uuidString] { initialMatches.append(item.title) }
                break
            }
        }
        return output
    }

    private func copiedMarker(_ text: String) -> Bool {
        if scope.preset.library, text.contains(PromptCatalog.omission),
           !scope.text.contains(PromptCatalog.omission), !scope.instruction.contains(PromptCatalog.omission) {
            return true
        }
        guard !context.markers.isEmpty, text.contains("〔引用") else { return false }
        return context.markers.contains { text.contains($0) && !scope.text.contains($0) && !scope.instruction.contains($0) }
    }

    func run(provider: any PromptProvider, key: String) async throws -> Response {
        var session = self
        if let job = context.compression {
            await report(.stage("正在压缩上下文"))
            var digest: PromptDigest?
            do {
                digest = try await job.run(provider: provider, key: key)
            } catch {
                try Task.checkCancellation()
                await report(.stage("压缩未完成，保留原有记忆"))
            }
            try Task.checkCancellation()
            session = try PromptSession(context: PromptContext(scope, digest: digest, automatic: false), report: report)
            if let digest { await report(.digest(digest)) }
        }
        if !session.initialMatches.isEmpty {
            await report(.stage("检索到 " + session.initialMatches.joined(separator: "、")))
        } else if !session.context.input.catalog.isEmpty || session.context.lookup != nil {
            await report(.stage("已准备提示词库"))
        }
        await report(.stage("正在请求模型"))
        return try await session.advance(provider: provider, key: key)
    }

    private mutating func advance(provider: any PromptProvider, key: String) async throws -> Response {
        var tools = context.tools
        let initialCount = messages.count
        var corrected = false
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard PromptRequestInput.cost(messages) <= scope.inputBudget else { throw PromptFailure.tooLarge }
            let usage = try PromptContextUsage(context, tools: tools, extra: messages.dropFirst(initialCount))
            await report(.context(usage))
            try Task.checkCancellation()
            let reply = try await provider.complete(messages, tools: tools, key: key)
            try Task.checkCancellation()
            guard let calls = reply.tool_calls, !calls.isEmpty else {
                guard tools.contains(.reply), reply.role == "assistant", let text = reply.content?.promptTrimmed,
                      !text.isEmpty else { throw PromptFailure.invalidReply }
                return .reply(text)
            }
            messages.append(reply)
            for call in calls {
                guard let tool = PromptTool(rawValue: call.function.name), tools.contains(tool) else { throw PromptFailure.invalidReply }
                let data = Data(call.function.arguments.utf8)
                let decoder = JSONDecoder()
                var output: String
                switch tool {
                case .summarize:
                    throw PromptFailure.invalidReply
                case .reply:
                    struct Reply: Decodable { let text: String }
                    guard calls.count == 1, let reply = try? decoder.decode(Reply.self, from: data),
                          !reply.text.promptTrimmed.isEmpty else { throw PromptFailure.invalidReply }
                    return .reply(reply.text.promptTrimmed)
                case .confirm:
                    struct Review: Decodable { let summary: String }
                    guard calls.count == 1, let review = try? decoder.decode(Review.self, from: data),
                          !review.summary.promptTrimmed.isEmpty else { throw PromptFailure.invalidReply }
                    return .question(.init(question: "还有要补充或调整的吗？", options: [],
                                           context: review.summary.promptTrimmed, confirmation: true))
                case .ask:
                    struct Ask: Decodable { let question: String; let options: [String]; let context: String? }
                    guard calls.count == 1, let q = try? decoder.decode(Ask.self, from: data),
                          !q.question.promptTrimmed.isEmpty, (q.options.isEmpty || (2...3).contains(q.options.count)),
                          Set(q.options).count == q.options.count, q.options.allSatisfy({ !$0.promptTrimmed.isEmpty })
                    else { throw PromptFailure.invalidReply }
                    return .question(.init(question: q.question.promptTrimmed, options: q.options, context: q.context))
                case .search:
                    struct Query: Decodable { let query: String }
                    guard let request = try? decoder.decode(Query.self, from: data), !request.query.promptTrimmed.isEmpty else { throw PromptFailure.invalidReply }
                    await report(.stage("搜索提示词库"))
                    initialMatches = []
                    output = search(request.query, budget: min(6000, scope.inputBudget - PromptRequestInput.cost(messages) - 256))
                    if !initialMatches.isEmpty { await report(.stage("查阅 " + initialMatches.joined(separator: "、"))) }
                case .read:
                    struct Read: Decodable { let ids: [String]; let offset: Int? }
                    guard let request = try? decoder.decode(Read.self, from: data), (1...8).contains(request.ids.count),
                          request.ids.allSatisfy({ advertised.contains($0) }), (request.offset ?? 0) >= 0 else { throw PromptFailure.invalidReply }
                    let entries = request.ids.compactMap { items[$0] }
                    await report(.stage("读取 " + entries.map(\.title).joined(separator: "、")))
                    let offset = request.offset ?? 0
                    let limit = max(1, min(12_000, scope.inputBudget - PromptRequestInput.cost(messages) - 256) / entries.count)
                    output = entries.map { item in
                        let text = (library.bodies[item.id] ?? "").dropFirst(offset)
                        return item.title + "\n" + String(text.prefix(limit)) + (text.count > limit ? "\n后续 offset=\(offset+limit)" : "")
                    }.joined(separator: "\n")
                case .compose:
                    guard calls.count == 1 else { throw PromptFailure.invalidReply }
                    do {
                        let proposal = try decoder.decode(PromptProposal.self, from: data)
                        if let answer = scope.turn?.answers.last, answer.action == .supplement,
                           scope.mode != .direct {
                            let quote = proposal.authorization?.promptTrimmed ?? ""
                            if quote.isEmpty || !answer.text.contains(quote) {
                                tools.removeAll { $0 == .compose }
                                output = "补充说明尚未确认，请用 confirm 核对更新后的要求。"
                                break
                            }
                        }
                        await report(.stage("正在校验成稿"))
                        if copiedMarker(proposal.text) {
                            guard !corrected else { throw PromptFailure.invalidReply }
                            corrected = true
                            output = "请用 compose 重试。请将有用的内容直接写入正文，不要复制标记，也不要猜测已省略的内容。"
                            break
                        }
                        return .finished(try scope.applying(proposal))
                    } catch {
                        guard !corrected else { throw PromptFailure.invalidReply }
                        corrected = true
                        output = scope.preset.formattingOnly
                            ? "请用 compose 重试，只提交「编辑材料」JSON 中「正文」字段按本次要求整理后的 Markdown。保留未要求改变的原意，原样保留图片及其顺序和开头的 /goal。"
                            : "请用 compose 重试。保留图片与 /goal，只提交范围内的正文。"
                    }
                }
                messages.append(.init(role: "tool", content: output, tool_call_id: call.id))
            }
        }
        throw PromptFailure.invalidReply
    }
}
