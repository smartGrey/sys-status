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
    先理解我希望达成什么、谁来做、现在处于探索、讨论还是执行阶段。保留我的表达习惯、事实、约束和不确定性。区分我已经决定的事和你提出的建议。

    我要求先聊、需求模糊或复杂且有关键取舍时，先与我梳理。每次只问一个最影响目标、范围、重要约束或交付方式的问题。合适时简短说出你的判断和理由，给出真正有区别的选择，也允许自由回答。不要把猜测当成事实，也不要机械地追问每个细节。

    先利用当前草稿、已有回答和相关记忆。需要读项目、看截图或实测才能判断的事留给下游智能体。普通措辞和排版自行判断。能够忠实表达我的意图时就结束澄清，不为凑问题继续问。尊重我明确指定的提问数量和范围，不自行把问题扩展到未要求的使用场景。

    只要这轮进行过澄清，最后都要先核对再写。大幅改写、复杂起草、改变任务方向或重要决定，即使信息已足，也先核对一次。用几句话概括已确定的要点，问我还有没有补充或调整。补充不等于同意写入，更新理解后再次核对。若有新的关键歧义，先澄清再核对。确认后直接写，不重复确认。

    简单明确的小改动可以直接写。若我明确说直接成稿、无需再问或加上补充就写，按本轮授权处理。只问看法或说「我再想想」时，简短回应，不动草稿。不要把「继续讨论」理解为同意写入。

    起草或修改提示词时，结合我这次的目标，充分借鉴提示词库中有帮助的内容和思路。

    需要下游结合实际情况判断的事项，按需写明判断依据和目的。缺少关键信息时请向我澄清，不虚构事实或留下占位符。避免凭空增加工作量、固定模板或无关要求。
    """
    var optimize = """
    检查目标、背景、已知事实、关键约束、当前阶段和期望交付是否清晰一致。优先解决会导致下游误解的地方，不擅自补全尚未决定的需求。

    合并重复表达，理顺顺序和指代。保留有价值的例子、语气、否定条件和适用范围，尤其是「先分析」「暂不修改」等限制。不要把请对方讨论的开放问题改成确定结论。准确自然的部分尽量不动，不为了显得专业而扩写。
    """
    var custom = """
    判断我是在从零起草、修改已有内容、继续上轮讨论，还是单纯征求建议。按本次要求行动，不默认每句话都需要改稿。

    起草时组织成可以直接交给目标智能体的自然表达。修改时聚焦我指定的部分，保留未涉及的内容。讨论时给出有理由的判断，明确尚未决定的地方。用一两句纯文本表达判断和建议，不必重复我的问题。成稿后只在有帮助时说明关键改动。
    """
    var markdown = """
    先充分理解全文的语义、表达意图、信息之间的关系和重要程度，再选择合适的 Markdown 结构，让内容层次清晰、易于阅读和理解。

    根据内容主动提炼简洁、准确的标题和小标题，即使原文没有标题，也可以在有助于阅读时自行补充。将并列事项整理为列表，有明确先后关系的内容使用有序列表。合理使用段落间距、加粗和行内代码，突出真正重要的信息。

    可以将散落在不同位置、属于同一主题的内容适当归组，拆分过长的段落，精简重复的过渡表达，并适当调整措辞，使内容与新的结构自然衔接。

    所有调整都应建立在准确理解原意的基础上。保留原有事实、细节、示例、语气、否定条件、适用范围、优先级和不确定性。区分已经确定的要求、尚待讨论的问题和交由对方判断的事项。不要擅自补充需求、替用户做决定或改变任务阶段。

    根据内容的长度和复杂程度灵活排版。短小、简单的内容保持简洁，已有合理结构的内容尽量沿用。避免机械套用模板、过度分级、过多加粗和不必要的装饰。

    本次有明确的额外要求时，优先按要求处理，其余内容继续遵循上述原则。
    """

    private var version: Int? = 5

    private static let generalV3 = """
    先理解我希望达成什么、谁来做、现在处于探索、讨论还是执行阶段。保留我的表达习惯、事实、约束和不确定性。区分我已经决定的事和你提出的建议。

    我要求先聊、需求模糊或复杂且有关键取舍时，先与我梳理。每次只问一个最影响目标、范围、重要约束或交付方式的问题。合适时简短说出你的判断和理由，给出真正有区别的选择，也允许自由回答。不要把猜测当成事实，也不要机械地追问每个细节。

    先利用当前草稿、已有回答和相关记忆。需要读项目、看截图或实测才能判断的事留给下游智能体。普通措辞和排版自行判断。能够忠实表达我的意图时就结束澄清，不为凑问题继续问。尊重我明确指定的提问数量和范围，不自行把问题扩展到未要求的使用场景。

    只要这轮进行过澄清，最后都要先核对再写。大幅改写、复杂起草、改变任务方向或重要决定，即使信息已足，也先核对一次。用几句话概括已确定的要点，问我还有没有补充或调整。补充不等于同意写入，更新理解后再次核对。若有新的关键歧义，先澄清再核对。确认后直接写，不重复确认。

    简单明确的小改动可以直接写。若我明确说直接成稿、无需再问或加上补充就写，按本轮授权处理。只问看法或说「我再想想」时，简短回应，不动草稿。不要把「继续讨论」理解为同意写入。

    可灵活选用、改写、组合或忽略提示词库的材料。固定事实可以直接写进正文，方便以后替换的值可做成填空。避免凭空增加工作量、固定模板或无关要求。
    """

    private static let markdownV2 = "按原文层次使用简洁的标题、列表、段落间距和少量加粗。优先保持阅读顺序和列表层级，原文有独立标题或并列事项时，实际添加相应的 Markdown 标记，不给没有标题的短句硬加标题。已有 Markdown 合理时保留，避免重复标记和过度装饰。"

    private enum Previous {
        static let general = """
        围绕我的实际目标组织提示词，保留我的表达习惯、已有事实、约束条件，以及当前处于讨论还是执行阶段。

        当关键信息不足时，优先利用已有上下文。确实需要我决定的问题，逐个向我澄清。需要查看项目才能确定的问题，留给下游智能体处理。

        可以灵活借鉴、组合或忽略提示词库中的内容，不必照搬原文。保留我要求下游智能体进一步分析、讨论或提问的意图。
        """
        static let optimize = """
        在保留原意的基础上，检查目标、背景、约束和交付要求是否完整清晰。

        合并重复表达，保留有价值的细节，适当调整语序和结构。已经准确自然的表达尽量保留，避免不必要的扩写和过度格式化。
        """
        static let custom = """
        根据我本次提出的要求起草或调整提示词，优先满足本轮明确的修改意图。

        尽量保留未涉及的内容和原有表达。需要补充素材时，可以参考提示词库中相关的内容，保持整体自然、连贯。
        """
        static let markdown = """
        根据内容层次选择合适的标题、列表、加粗和段落间距，让信息结构更清晰。

        优先使用简洁的 Markdown 语法，避免过度分级、过多加粗和不必要的装饰。已有格式合理时尽量保留。
        """
    }

    mutating func migrateDefaults() -> Bool {
        let defaults = Self()
        let saved = version ?? 0
        guard saved < 5 else { return false }
        if saved < 2 { migrateLegacyPreferences(defaults) }
        if saved < 3, markdown == Self.markdownV2 { markdown = defaults.markdown }
        let previous = defaults.general.replacingOccurrences(
            of: "需要下游结合实际情况判断的事项，按需写明判断依据和目的。缺少关键信息时请向我澄清，不虚构事实或留下占位符。",
            with: "固定事实可以直接写进正文，方便以后替换的值可做成填空。")
        if general == Self.generalV3 || general == previous { general = defaults.general }
        version = defaults.version
        return true
    }

    private mutating func migrateLegacyPreferences(_ defaults: Self) {
        // Only pre-49 documents used empty strings to mean built-in defaults.
        if version == nil {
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
        }
        if general == Previous.general { general = defaults.general }
        if custom == Previous.custom { custom = defaults.custom }
        if optimize == Previous.optimize { optimize = defaults.optimize }
        if markdown == Previous.markdown { markdown = defaults.markdown }
    }

    func guidance(for preset: PromptPreset) -> (shared: String, operation: String) {
        let shared = preset.page.usesGeneral && !general.promptTrimmed.isEmpty
            ? "用户偏好\n\(Page.general.rawValue)\n\(general)" : ""
        let specific = self[keyPath: preset.page.key]
        var operation = "当前操作「\(preset.title)」"
        if !specific.promptTrimmed.isEmpty {
            operation += "\n用户偏好（专用规则）\n\(specific)"
        }
        return (shared, operation)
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
        var aiEnabled: Bool?

        func migrate() -> PromptDocument {
            var result = PromptDocument(enabled: enabled, size: size, pictures: pictures,
                                        sort: sort == "首次添加" ? .created : PromptSort(rawValue: sort) ?? .updated,
                                        entries: entries, groups: groups, tags: tags)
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
        var document = try legacy ? decoder.decode(Legacy.self, from: data).migrate() :
            decoder.decode(PromptDocument.self, from: data)
        try document.validate()
        document.validateDigest()
        return (document, legacy)
    }

    func load() throws -> PromptDocument {
        let data = try Data(contentsOf: url)
        let (loaded, legacy) = try decode(data)
        var document = loaded
        for i in document.draft.indices { document.draft[i].alignLineEdits() }
        // Legacy requests have no recoverable discussion or editing scope.
        for i in document.memory.indices where document.memory[i].status == .running {
            if i == document.memory.indices.last, document.memory[i].work != nil { continue }
            document.memory[i].status = .cancelled
        }
        if legacy {
            if !FileManager.default.fileExists(atPath: migrationBackup.path) {
                try data.write(to: migrationBackup, options: .atomic)
            }
        }
        if document.instructions.migrateDefaults() || legacy || document.memory != loaded.memory { try save(document) }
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
