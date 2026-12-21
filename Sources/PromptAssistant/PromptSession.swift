import Foundation

struct PromptQuestion: Decodable, Sendable, Equatable {
    let question: String
    let options: [String]
}

struct PromptSession: Sendable {
    let scope: PromptScope
    private(set) var messages: [PromptMessage] = []
    private var pending: String?
    private var direct = false
    private var index: PromptIndex?
    private var names: [UUID: String] = [:]
    private var items: [String: PromptEntry] = [:]
    private var library = PromptLibrary([])
    private var advertised = Set<String>()
    private(set) var initialMatches: [String] = []
    private var canBrowse = false
    private var report: @Sendable (PromptEvent) async -> Void

    enum Response: Sendable {
        case question(PromptQuestion, PromptSession)
        case finished(PromptResult)
    }

    init(_ scope: PromptScope, report: @escaping @Sendable (PromptEvent) async -> Void = { _ in }) throws {
        self.scope = scope
        self.report = report
        messages = try scope.messages(catalog: "")
        let remaining = scope.inputBudget - Self.cost(messages)
        guard remaining > 0 else { throw PromptFailure.tooLarge }
        let doc = scope.doc
        guard scope.preset.library, !doc.entries.isEmpty else { return }
        library = PromptLibrary(doc.entries)
        guard !library.invalid else { throw PromptFailure.missingAsset }
        let ordered = doc.entries.sorted { $0.id.uuidString < $1.id.uuidString }
        var metadata: [UUID: String] = [:]
        for tag in doc.tags {
            let group = doc.groups.first { $0.id == tag.group }?.name ?? ""
            metadata[tag.id] = group + "/" + tag.name
        }
        for item in ordered {
            let key = item.id.uuidString
            names[item.id] = ([key, item.title] + item.tags.compactMap { metadata[$0] }.sorted()).joined(separator: " ")
            items[key] = item
        }
        var catalog = ""
        let budget = min(32_000, max(0, remaining - 1200))
        var used = 0
        for item in ordered {
            try Task.checkCancellation()
            var body = ""
            for part in item.blocks where part.enabled {
                if !body.isEmpty && part.inline != true { body += "\n" }
                body += part.source.map { "〔引用 \($0.uuidString)〕" } ?? part.text
            }
            let line = (names[item.id] ?? "") + "\n" + body + "\n\n"
            used += PromptScope.tokens(line)
            if used > budget { canBrowse = true; break }
            catalog += line
        }
        if canBrowse {
            index = PromptIndex(document: doc, entries: ordered, library: library)
            let query = String((scope.instruction + " " + scope.text).prefix(1200))
            let related = search(query, budget: min(8000, budget / 2))
            messages = try scope.messages(catalog: "", dynamic: related)
        } else {
            messages = try scope.messages(catalog: catalog)
        }
    }

    private static func cost(_ messages: [PromptMessage]) -> Int {
        messages.reduce(0) { sum, message in
            let bytes = (try? JSONEncoder().encode(message).count) ?? 0
            return sum + (bytes + 2) / 3 + 8
        }
    }

    private mutating func search(_ query: String, budget: Int) -> String {
        let results = index?.rank(query, semantic: true) ?? []
        var output = "", left = budget
        for id in results.prefix(8) {
            guard let name = names[id], let text = library.bodies[id], left > 60 else { break }
            let header = name + "\n"
            let body = String(text.prefix(min(1800, max(0, left - PromptScope.tokens(header)))))
            let line = header + body + (body.count < text.count ? "…（可分段读取）" : "") + "\n\n"
            let cost = PromptScope.tokens(line)
            guard left >= cost else { continue }
            output += line
            left -= cost
            advertised.insert(id.uuidString)
            if let item = items[id.uuidString] { initialMatches.append(item.title) }
        }
        return output
    }

    mutating func answer(_ text: String, finish: Bool) {
        guard let id = pending else { return }
        direct = finish
        pending = nil
        messages.append(.init(role: "tool", content: text, tool_call_id: id))
    }

    func run(provider: any PromptProvider, key: String) async throws -> Response {
        var session = self
        return try await session.advance(provider: provider, key: key)
    }

    private mutating func advance(provider: any PromptProvider, key: String) async throws -> Response {
        var tools: [PromptTool] = [.compose]
        if scope.preset.questions && !direct { tools.append(.ask) }
        if canBrowse { tools += [.read, .search] }
        var corrected = false
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard Self.cost(messages) <= scope.inputBudget else { throw PromptFailure.tooLarge }
            let reply = try await provider.complete(messages, tools: tools, key: key)
            try Task.checkCancellation()
            guard let calls = reply.tool_calls, !calls.isEmpty else { throw PromptFailure.invalidReply }
            messages.append(reply)
            for call in calls {
                guard let tool = PromptTool(rawValue: call.function.name), tools.contains(tool) else { throw PromptFailure.invalidReply }
                let data = Data(call.function.arguments.utf8)
                let decoder = JSONDecoder()
                var output: String
                switch tool {
                case .ask:
                    guard calls.count == 1, let q = try? decoder.decode(PromptQuestion.self, from: data),
                          !q.question.promptTrimmed.isEmpty, (q.options.isEmpty || (2...3).contains(q.options.count)),
                          Set(q.options).count == q.options.count, q.options.allSatisfy({ !$0.promptTrimmed.isEmpty })
                    else { throw PromptFailure.invalidReply }
                    pending = call.id
                    return .question(q, self)
                case .search:
                    struct Query: Decodable { let query: String }
                    guard let request = try? decoder.decode(Query.self, from: data), !request.query.promptTrimmed.isEmpty else { throw PromptFailure.invalidReply }
                    await report(.stage("搜索提示词库"))
                    initialMatches = []
                    output = search(request.query, budget: min(6000, scope.inputBudget - Self.cost(messages) - 256))
                    if !initialMatches.isEmpty { await report(.stage("查阅 " + initialMatches.joined(separator: "、"))) }
                case .read:
                    struct Read: Decodable { let ids: [String]; let offset: Int? }
                    guard let request = try? decoder.decode(Read.self, from: data), (1...8).contains(request.ids.count),
                          request.ids.allSatisfy({ advertised.contains($0) }), (request.offset ?? 0) >= 0 else { throw PromptFailure.invalidReply }
                    let entries = request.ids.compactMap { items[$0] }
                    await report(.stage("读取 " + entries.map(\.title).joined(separator: "、")))
                    let offset = request.offset ?? 0
                    let limit = max(1, min(12_000, scope.inputBudget - Self.cost(messages) - 256) / entries.count)
                    output = entries.map { item in
                        let text = (library.bodies[item.id] ?? "").dropFirst(offset)
                        return item.title + "\n" + String(text.prefix(limit)) + (text.count > limit ? "\n后续 offset=\(offset+limit)" : "")
                    }.joined(separator: "\n")
                case .compose:
                    guard calls.count == 1 else { throw PromptFailure.invalidReply }
                    do {
                        let proposal = try decoder.decode(PromptProposal.self, from: data)
                        await report(.stage("正在校验成稿"))
                        return .finished(try scope.applying(proposal))
                    } catch {
                        guard !corrected else { throw PromptFailure.invalidReply }
                        corrected = true
                        output = scope.preset.formattingOnly
                            ? "请用 compose 重试。严格保留文字、图片、填空与 /goal，只改排版。"
                            : "请用 compose 重试。保留图片与 /goal，fills 只能给结果中存在的字段赋值。选区外同名字段不能改值，请改用独立名称或正文。"
                    }
                }
                messages.append(.init(role: "tool", content: output, tool_call_id: call.id))
            }
        }
        throw PromptFailure.invalidReply
    }
}
