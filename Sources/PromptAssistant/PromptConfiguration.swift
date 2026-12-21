import Foundation

enum PromptEffort: String, Codable, CaseIterable, Identifiable, Sendable {
    case none, low, medium, high, xhigh, max
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: "关闭"
        case .low: "低"
        case .medium: "中"
        case .high: "高"
        case .xhigh: "很高"
        case .max: "最高"
        }
    }
}

struct PromptModelCapabilities: Codable, Equatable, Sendable {
    var context: Int?
    var output: Int?
    var efforts: [PromptEffort] = []
    var streams: Bool?
    var tools: Bool?
}

struct PromptModel: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String?
    var capabilities = PromptModelCapabilities()
    var effort = PromptEffort.high
    var title: String { name?.isEmpty == false ? name! : id }
    var selectedEffort: PromptEffort? {
        let supported = capabilities.efforts
        if supported.contains(effort) { return effort }
        return [PromptEffort.high, .medium, .low, .xhigh, .max, .none].first { supported.contains($0) }
    }
    static var flash: Self {
        .init(id: "deepseek-flash", name: "DeepSeek Flash",
              capabilities: .init(context: 1_048_576, output: 393_216, efforts: [.none, .low, .high, .max], streams: true))
    }
}

enum PromptService: String, CaseIterable, Sendable {
    case custom = "自定义"
    case deepSeek = "DeepSeek"
    case miniMax = "MiniMax"
    case kimi = "Kimi"
    case glm = "智谱 GLM"
    case bailian = "阿里云百炼（北京）"
    case ark = "火山方舟（北京）"
    case siliconFlow = "硅基流动"
    case openAI = "OpenAI"
    case gemini = "Gemini"
    case openRouter = "OpenRouter"

    static let domestic: [Self] = [.deepSeek, .miniMax, .kimi, .glm, .bailian, .ark, .siliconFlow]
    static let international: [Self] = [.openAI, .gemini, .openRouter]

    var address: String {
        switch self {
        case .custom: ""
        case .deepSeek: PromptConnection.deepSeekURL
        case .miniMax: "https://api.minimax.cn/v1"
        case .kimi: "https://api.moonshot.cn/v1"
        case .glm: "https://open.bigmodel.cn/api/paas/v4"
        case .bailian: "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .ark: "https://ark.cn-beijing.volces.com/api/v3"
        case .siliconFlow: "https://api.siliconflow.cn/v1"
        case .openAI: "https://api.openai.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .openRouter: "https://openrouter.ai/api/v1"
        }
    }
}

struct PromptConnection: Identifiable, Codable, Equatable, Sendable {
    static let originalID = UUID(uuidString: "7087EDC5-0D46-4E42-89C8-48BB77179AA1")!
    static let deepSeekURL = "https://api.deepseek.com"
    var id = UUID()
    var name = "DeepSeek"
    var address = deepSeekURL
    var models: [PromptModel] = [.flash]
    var selected = "deepseek-flash"
    var credentialID: UUID?
    var keySuffix: String?
    var model: PromptModel? { models.first { $0.id == selected } }
    var credentials: PromptKeychain {
        PromptKeychain(account: credentialID?.uuidString ?? (id == Self.originalID ? "deepseek" : id.uuidString))
    }
    var baseURL: URL? {
        guard var parts = URLComponents(string: address.promptTrimmed), let host = parts.host, !host.isEmpty,
              parts.scheme == "https" || (parts.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        if parts.path.hasSuffix("/chat/completions") { parts.path.removeLast("/chat/completions".count) }
        return parts.url
    }

    static var blank: Self { Self(name: "", address: "", models: [], selected: "") }

    var service: PromptService {
        guard let url = baseURL?.absoluteString else { return .custom }
        if url == Self.deepSeekURL + "/v1" { return .deepSeek }
        return PromptService.allCases.first { $0.address == url } ?? .custom
    }

    func canReuseKey(from saved: Self?) -> Bool {
        guard let saved, let baseURL else { return false }
        return saved.id == id && saved.baseURL == baseURL
    }

    func replacingAddress(_ address: String, preset: PromptService? = nil) -> Self {
        var updated = self
        if let preset, name.promptTrimmed.isEmpty || name == service.rawValue {
            updated.name = preset == .custom ? "" : preset.rawValue
        }
        updated.address = address
        guard updated.baseURL != baseURL else { return updated }
        updated.models = preset == .deepSeek ? [.flash] : []
        updated.selected = updated.models.first?.id ?? ""
        updated.keySuffix = nil
        return updated
    }


    var isDeepSeek: Bool { baseURL?.host == "api.deepseek.com" }
    var isOpenAI: Bool { baseURL?.host == "api.openai.com" }
}

struct PromptInstructions: Codable, Equatable, Sendable {
    enum Page: String, CaseIterable, Sendable {
        case general = "共用写作规则"
        case custom = "直接发送"
        case optimize = "优化提示词"
        case markdown = "转 Markdown"

        var usesGeneral: Bool { self == .custom || self == .optimize }

        var key: WritableKeyPath<PromptInstructions, String> {
            switch self {
            case .general: \.general
            case .custom: \.custom
            case .optimize: \.optimize
            case .markdown: \.markdown
            }
        }
    }

    var general = """
    围绕我的实际目标组织提示词，保留我的表达习惯、已有事实、约束条件，以及当前处于讨论还是执行阶段。

    当关键信息不足时，优先利用已有上下文。确实需要我决定的问题，逐个向我澄清。需要查看项目才能确定的问题，留给下游智能体处理。

    可以灵活借鉴、组合或忽略提示词库中的内容，不必照搬原文。保留我要求下游智能体进一步分析、讨论或提问的意图。
    """
    var optimize = """
    在保留原意的基础上，检查目标、背景、约束和交付要求是否完整清晰。

    合并重复表达，保留有价值的细节，适当调整语序和结构。已经准确自然的表达尽量保留，避免不必要的扩写和过度格式化。
    """
    var custom = """
    根据我本次提出的要求起草或调整提示词，优先满足本轮明确的修改意图。

    尽量保留未涉及的内容和原有表达。需要补充素材时，可以参考提示词库中相关的内容，保持整体自然、连贯。
    """
    var markdown = """
    根据内容层次选择合适的标题、列表、加粗和段落间距，让信息结构更清晰。

    优先使用简洁的 Markdown 语法，避免过度分级、过多加粗和不必要的装饰。已有格式合理时尽量保留。
    """

    // Only pre-49 documents used empty strings to mean the built-in defaults.
    private var version: Int? = 1

    mutating func migrateDefaults() -> Bool {
        guard version == nil else { return false }
        let defaults = Self()
        let oldGeneral = """
        围绕用户当前目标撰写给另一个智能体的消息。保留事实、约束、讨论或执行阶段和用户自然的表达习惯。
        可以自由借鉴、重组或忽略提示词库中的素材，不必照搬。草稿里让下游智能体提问的要求保留在成稿里。
        需要查阅项目才能决定的问题留给下游智能体。只在关键方向不明确时向用户澄清，每次只问一个问题。
        """
        let oldMarkdown = """
        请实际给未排版的文字加入 Markdown 格式，按内容使用标题、加粗标签、列表和换行。
        例如「现象：异常。」可排为「**现象：** 异常。」。不得改写、添加或删减原文、编号与原始标点，不要套整体代码围栏。
        已有 Markdown 不要重复加标记。保留路径、链接、命令及代码原样。
        """
        if general.isEmpty || general == oldGeneral { general = defaults.general }
        if optimize.isEmpty || optimize == "围绕原始目标检查遗漏，仅补充必要信息。可自由取用素材，合并重复要求、保留各自的细节，调整语序和结构。保留准确自然的原话，不为改而改。" {
            optimize = defaults.optimize
        }
        if custom.isEmpty || custom == "按照本次编辑指令创作或调整提示词。仅在有帮助时查找和使用库内素材。" {
            custom = defaults.custom
        }
        if markdown.isEmpty || markdown == oldMarkdown { markdown = defaults.markdown }
        version = defaults.version
        return true
    }

    func guidance(_ preset: PromptPreset) -> String {
        let pages = preset.page.usesGeneral ? [.general, preset.page] : [preset.page]
        return pages.compactMap { page -> String? in
            let value = self[keyPath: page.key]
            guard !value.promptTrimmed.isEmpty else { return nil }
            let title = page == .general ? page.rawValue : "「\(page.rawValue)」专用规则"
            return "\(title)\n\(value)"
        }.joined(separator: "\n\n")
    }
}

struct PromptTurn: Identifiable, Codable, Equatable, Sendable {
    struct Answer: Codable, Equatable, Sendable {
        var question: String
        var text: String
    }
    var id = UUID()
    var operation: String
    var instruction: String
    var answers: [Answer] = []
    var summary: String {
        let title = operation == "自由指令" ? PromptPreset.custom.title : operation
        return ([title + "　" + instruction] + answers.map { $0.question + "\n" + $0.text }).joined(separator: "\n")
    }
}

struct PromptStore {
    let url: URL
    var backup: URL { url.appendingPathExtension("bak") }
    var migrationBackup: URL { url.appendingPathExtension("v1.bak") }

    // A separate decoder keeps legacy UI state and secrets out of the v2 schema.
    private struct Legacy: Decodable {
        var enabled: Bool
        var size: CGSize
        var pictures: [String: String]?
        var sort: String
        var entries: [PromptEntry]
        var groups: [PromptGroup]
        var tags: [PromptTag]
        var draft: [PromptBlock]
        var values: [String: String]
        var aiEnabled: Bool?

        func migrate() -> PromptDocument {
            var result = PromptDocument(enabled: enabled, size: size, pictures: pictures,
                                        sort: sort == "首次添加" ? .created : PromptSort(rawValue: sort) ?? .updated,
                                        entries: entries, groups: groups, tags: tags, values: values)
            let text = PromptComposition(draft).raw
            if !text.isEmpty { result.draft = [PromptBlock(text: text)] }
            result.recovered = draft.filter { !$0.enabled }.map { PromptBlock(text: $0.text, inline: $0.inline) }
            if aiEnabled != nil {
                let connection = PromptConnection(id: PromptConnection.originalID)
                result.connections = [connection]
                if aiEnabled == true { result.selectedConnection = connection.id }
            }
            return result
        }
    }

    private func decode(_ data: Data) throws -> (PromptDocument, Bool) {
        struct Header: Decodable { let version: Int }
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(Header.self, from: data).version == 1
        let document = try legacy ? decoder.decode(Legacy.self, from: data).migrate() :
            decoder.decode(PromptDocument.self, from: data)
        try document.validate()
        return (document, legacy)
    }

    func load() throws -> PromptDocument {
        let data = try Data(contentsOf: url)
        let (loaded, legacy) = try decode(data)
        var document = loaded
        for i in document.draft.indices { document.draft[i].alignLineEdits() }
        if legacy {
            if !FileManager.default.fileExists(atPath: migrationBackup.path) {
                try data.write(to: migrationBackup, options: .atomic)
            }
        }
        if document.instructions.migrateDefaults() || legacy { try save(document) }
        return document
    }

    func save(_ document: PromptDocument) throws {
        try document.validate()
        if FileManager.default.fileExists(atPath: url.path) {
            let previous = try Data(contentsOf: url)
            _ = try decode(previous)
            try previous.write(to: backup, options: .atomic)
        }
        try AppDataFile.write(document, to: url)
    }
}
