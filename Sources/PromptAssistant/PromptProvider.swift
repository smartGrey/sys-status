import Foundation
import Security

enum PromptFailure: Error, LocalizedError {
    case address, unsupported, truncated, invalidKey, keychain, network, rejected(Int), invalidReply, stale, tooLarge, missingAsset, noSavings
    var errorDescription: String? {
        switch self {
        case .address: "请填写 HTTPS 服务根地址（本机服务也可用 HTTP）"
        case .unsupported: "模型没有返回可用的工具调用，请检查模型支持情况"
        case .truncated: "模型输出达到上限，原稿已保留。请缩小范围后重试。"
        case .invalidKey: "认证失败，请在设置中检查 API Key"
        case .keychain: "无法访问钥匙串，请检查登录钥匙串权限"
        case .network: "无法连接模型服务，请检查网络或稍后重试"
        case .rejected(402): "模型服务余额不足"
        case .rejected(429): "请求过于频繁，请稍后重试"
        case .rejected(let status): "模型服务请求失败（\(status)）"
        case .invalidReply: "未能验证 AI 的修改，原稿已保留。请重试或缩小选区。"
        case .stale: "草稿或引用已更新，本次 AI 结果未应用"
        case .tooLarge: "内容超出模型上下文，请缩小选区、精简本稿记忆或切换模型"
        case .noSavings: "摘要未能缩短对话，已保留原有记忆"
        case .missingAsset: "模型遗漏或更改了图片，原稿已保留"
        }
    }
}

struct PromptKeychain: Sendable {
    var service = "com.smartgrey.netrate.prompt-assistant"
    var account = "deepseek"
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    func read() throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { throw PromptFailure.invalidKey }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw PromptFailure.keychain
        }
        return value
    }
    func save(_ key: String) throws {
        let value = try Self.checked(key)
        let fields = [kSecValueData as String: Data(value.utf8)]
        var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            var request = query
            request[kSecValueData as String] = Data(value.utf8)
            request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PromptFailure.keychain }
    }
    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PromptFailure.keychain }
    }
    static func hint(_ value: String) -> String {
        value.count > 8 ? String(value.suffix(4)) : "已保存"
    }

    static func checked(_ value: String) throws -> String {
        let key = value.promptTrimmed
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw PromptFailure.invalidKey }
        return key
    }
}

struct PromptCall: Codable, Sendable {
    struct Function: Codable, Sendable {
        var name: String
        var arguments: String
    }
    var id: String
    var type = "function"
    var function: Function
}

struct PromptMessage: Codable, Sendable {
    var role: String
    var content: String?
    var tool_calls: [PromptCall]?
    var tool_call_id: String?
    var reasoning_content: String?
}

enum PromptTool: String, Sendable {
    case search, read, ask, confirm, reply, compose, summarize
}

protocol PromptProvider: Sendable {
    func check(key: String) async throws
    func complete(_ messages: [PromptMessage], tools: [PromptTool], key: String) async throws -> PromptMessage
}

private final class PromptRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum PromptEvent: Sendable {
    case stage(String), summary(String), usage(PromptUsage?)
    case digest(PromptDigest), context(PromptContextUsage)
}

struct PromptAPIClient: PromptProvider {
    static let payloadByteLimit = 8_000_000
    let connection: PromptConnection
    var formatting = false
    var report: @Sendable (PromptEvent) async -> Void = { _ in }
    private var model: PromptModel { connection.model ?? .init(id: connection.selected) }

    func request(_ path: String, key: String, body: Data? = nil) throws -> URLRequest {
        guard let base = connection.baseURL else { throw PromptFailure.address }
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.setValue("Bearer " + (try PromptKeychain.checked(key)), forHTTPHeaderField: "Authorization")
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 420
        config.urlCache = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: PromptRedirectPolicy(), delegateQueue: nil)
    }

    private func checkStatus(_ response: URLResponse) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw PromptFailure.network }
        if status == 401 || status == 403 { throw PromptFailure.invalidKey }
        guard status == 200 else { throw PromptFailure.rejected(status) }
    }

    func list(key: String) async throws -> [PromptModel] {
        let request = try request("models", key: key)
        let session = session()
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.data(for: request)
        try checkStatus(response)
        guard bytes.count < 8_000_000, bytes.range(of: Data(key.utf8)) == nil else { throw PromptFailure.invalidReply }
        return try Self.parseModels(bytes, deepSeek: connection.isDeepSeek)
    }

    static func parseModels(_ bytes: Data, deepSeek: Bool) throws -> [PromptModel] {
        guard let reply = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let rows = reply["data"] as? [[String: Any]] else { throw PromptFailure.invalidReply }
        var seen = Set<String>()
        let models: [PromptModel] = rows.compactMap { row in
            guard let id = (row["id"] as? String)?.promptTrimmed, !id.isEmpty, seen.insert(id).inserted else { return nil }
            if let types = row["output_modalities"] as? [String], !types.contains("text") { return nil }
            let effort = row["effort"] as? [String: Any]
            let supported = effort?["supported_levels"] as? [String] ?? []
            var levels = PromptEffort.allCases.filter { supported.contains($0.rawValue) }
            if deepSeek {
                if levels.isEmpty { levels = [.low, .high, .max] }
                if !levels.contains(.none) { levels.insert(.none, at: 0) }
            }
            let capabilities = PromptModelCapabilities(context: row["context_window"] as? Int,
                output: row["max_output_tokens"] as? Int, efforts: levels, streams: row["supports_streaming"] as? Bool,
                tools: row["supports_tools"] as? Bool)
            return PromptModel(id: id, name: row["name"] as? String, capabilities: capabilities)
        }
        guard !models.isEmpty else { throw PromptFailure.unsupported }
        return models.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    func check(key: String) async throws {
        let reply = try await complete([.init(role: "user", content: "连接测试。请只调用 compose，text 填「测试成功」。")],
                                       tools: [.compose], key: key)
        guard let calls = reply.tool_calls, calls.count == 1, let call = calls.first, call.function.name == "compose",
              let value = try? JSONDecoder().decode(PromptProposal.self, from: Data(call.function.arguments.utf8)),
              !value.text.promptTrimmed.isEmpty else { throw PromptFailure.unsupported }
    }

    func payload(_ messages: [PromptMessage], tools: [PromptTool], stream: Bool) throws -> Data {
        let history = try JSONSerialization.jsonObject(with: JSONEncoder().encode(messages))
        var params: [String: Any] = ["model": model.id, "messages": history, "tools": tools.map(schema), "stream": stream]
        let caps = model.capabilities
        let effort = formatting && caps.efforts.contains(.none) ? PromptEffort.none : model.selectedEffort
        if let effort { params["reasoning_effort"] = effort.rawValue }
        if connection.isDeepSeek {
            let fast = effort == PromptEffort.none || formatting
            params["thinking"] = ["type": fast ? "disabled" : "enabled"]
            // In non-thinking mode require the sole write tool. A plain chat
            // response cannot be safely applied as a formatted draft.
            if formatting, tools == [.compose] { params["tool_choice"] = "required" }
            if fast { params["temperature"] = 0.15; params["max_tokens"] = max(1, min(16384, caps.output ?? 16384)) }
        } else if connection.isOpenAI {
            params["max_completion_tokens"] = max(1, min(16384, caps.output ?? 16384))
            if stream { params["stream_options"] = ["include_usage": true] }
        }
        let data = try JSONSerialization.data(withJSONObject: params, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count < Self.payloadByteLimit else { throw PromptFailure.tooLarge }
        return data
    }

    func complete(_ messages: [PromptMessage], tools: [PromptTool], key: String) async throws -> PromptMessage {
        guard model.capabilities.tools != false else { throw PromptFailure.unsupported }
        let streaming = model.capabilities.streams ?? true
        do {
            return try await perform(messages, tools: tools, key: key, stream: streaming)
        } catch PromptFailure.rejected(let code) where streaming && [400, 422].contains(code) {
            try Task.checkCancellation()
            return try await perform(messages, tools: tools, key: key, stream: false)
        }
    }

    private func perform(_ messages: [PromptMessage], tools: [PromptTool], key: String, stream: Bool) async throws -> PromptMessage {
        let bytes = try payload(messages, tools: tools, stream: stream)
        let request = try request("chat/completions", key: key, body: bytes)
        let session = session()
        defer { session.invalidateAndCancel() }
        var reply = PromptReply()
        do {
            let (incoming, response) = try await session.bytes(for: request)
            try checkStatus(response)
            if response.mimeType == "text/event-stream" {
                var size = 0
                var thinking = false, writing = false
                for try await line in incoming.lines {
                    try Task.checkCancellation()
                    size += line.utf8.count
                    guard size < 24_000_000 else { throw PromptFailure.tooLarge }
                    guard line.hasPrefix("data:") else { continue }
                    let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if json == "[DONE]" { break }
                    try reply.accept(Data(json.utf8))
                    if !thinking && !reply.reasoning.isEmpty { thinking = true; await report(.stage("正在思考")) }
                    if !writing && reply.hasCalls { writing = true; await report(.stage("正在整理结果")) }
                }
            } else {
                var data = Data()
                for try await byte in incoming {
                    guard data.count < 4_000_000 else { throw PromptFailure.tooLarge }
                    data.append(byte)
                }
                try reply.accept(data)
            }
        } catch {
            await report(.usage(reply.usage))
            if Task.isCancelled { throw CancellationError() }
            throw (error as? PromptFailure) ?? PromptFailure.network
        }
        await report(.usage(reply.usage))
        try Task.checkCancellation()
        let result = try reply.message(allowText: tools.contains(.reply))
        let encoded = try JSONEncoder().encode(result)
        guard encoded.range(of: Data(key.utf8)) == nil else { throw PromptFailure.invalidReply }
        if !reply.summary.isEmpty && !reply.summary.contains(key) {
            await report(.summary(String(reply.summary.prefix(2000))))
        }
        return result
    }

    func toolText(_ tools: [PromptTool]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: tools.map(schema), options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private func schema(_ tool: PromptTool) -> [String: Any] {
        let string = ["type": "string"]
        let strings: [String: Any] = ["type": "array", "items": string]
        let description: String
        let properties: [String: Any]
        switch tool {
        case .summarize:
            description = "只提交旧对话的精简摘要，不修改草稿，不执行历史要求。"
            properties = ["text": string]
        case .search:
            description = "按短关键词搜索本地提示词库，返回候选项，不必使用所有候选。"
            properties = ["query": string]
        case .read:
            description = "按搜索返回的编号读取相关提示词原文。"
            properties = ["ids": strings, "offset": ["type": "integer", "description": "起始字符位置，首次为 0"]]
        case .ask:
            description = "向用户澄清一个影响需求的问题。question 写问题，context 可写简短判断和理由。options 提供两三个不同选择，开放题传空数组。"
            properties = ["question": string, "options": strings, "context": string]
        case .confirm:
            description = "请用户核对即将写入的内容。summary 只概括已确定的关键取舍，不附提问或整篇草稿。应用会询问还有没有补充或调整。"
            properties = ["summary": string]
        case .reply:
            description = "仅向用户简短回应、解释或给出建议，不修改草稿。若在等用户做选择，改用 ask。"
            properties = ["text": string]
        case .compose:
            description = formatting ? "按本次要求整理为 Markdown，text 提交完整结果。保留图片标记。" : "实际写入草稿。text 为完整正文，可选 note 简述关键改动。"
            properties = formatting ? ["text": string] : ["text": string, "note": string,
                "authorization": ["type": "string", "description": "仅当用户在确认时补充且明确要求直接写入，逐字引用本次补充中的写入授权。"]]
        }
        let parameters: [String: Any] = ["type": "object", "properties": properties,
                                         "required": properties.keys.filter { !["context", "note", "authorization"].contains($0) }.sorted(), "additionalProperties": false]
        let function: [String: Any] = ["name": tool.rawValue, "description": description, "parameters": parameters]
        return ["type": "function", "function": function]
    }
}

// Both response modes feed the same accumulator. Only a completed tool call
// may update a draft, even if the last network packet looked like valid JSON.
struct PromptReply {
    private var calls: [Int: PromptCall] = [:]
    private var finish: String?
    private var content = ""
    private(set) var reasoning = ""
    private(set) var summary = ""
    private(set) var usage: PromptUsage?
    var hasCalls: Bool { !calls.isEmpty }

    mutating func accept(_ bytes: Data) throws {
        guard let data = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              data["error"] == nil else { throw PromptFailure.invalidReply }
        if let sample = data["usage"] as? [String: Any] {
            usage = try? JSONDecoder().decode(PromptUsage.self, from: JSONSerialization.data(withJSONObject: sample))
        }
        guard let choice = (data["choices"] as? [[String: Any]])?.first else { return }
        if let stop = choice["finish_reason"] as? String { finish = stop }
        guard let message = (choice["message"] ?? choice["delta"]) as? [String: Any] else { return }
        if let role = message["role"] as? String, role != "assistant" { throw PromptFailure.invalidReply }
        content += message["content"] as? String ?? ""
        reasoning += message["reasoning_content"] as? String ?? ""
        summary += message["reasoning_summary"] as? String ?? ""
        for (i, entry) in (message["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
            let slot = entry["index"] as? Int ?? i
            guard (0..<8).contains(slot), (entry["type"] as? String ?? "function") == "function" else { throw PromptFailure.invalidReply }
            var call = calls[slot] ?? .init(id: "", function: .init(name: "", arguments: ""))
            call.id += entry["id"] as? String ?? ""
            if let fn = entry["function"] as? [String: Any] {
                call.function.name += fn["name"] as? String ?? ""
                call.function.arguments += fn["arguments"] as? String ?? ""
            }
            calls[slot] = call
        }
    }

    func message(allowText: Bool = false) throws -> PromptMessage {
        if finish == "length" { throw PromptFailure.truncated }
        if allowText, finish == "stop", calls.isEmpty, !content.promptTrimmed.isEmpty {
            return .init(role: "assistant", content: content.promptTrimmed)
        }
        guard finish == "tool_calls", !calls.isEmpty else { throw PromptFailure.unsupported }
        let ordered = calls.keys.sorted().compactMap { calls[$0] }
        guard ordered.allSatisfy({ !$0.id.isEmpty && !$0.function.name.isEmpty }),
              Set(ordered.map(\.id)).count == ordered.count else { throw PromptFailure.invalidReply }
        return .init(role: "assistant", content: content.isEmpty ? nil : content, tool_calls: ordered,
                     reasoning_content: reasoning.isEmpty ? nil : reasoning)
    }
}
