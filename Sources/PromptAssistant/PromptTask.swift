import Foundation

struct PromptPreset: Identifiable, Equatable, Sendable {
    let id: String
    let page: PromptInstructions.Page
    var title: String { page.rawValue }
    var formattingOnly: Bool { page == .markdown }
    var library: Bool { !formattingOnly }
    var questions: Bool { !formattingOnly }

    static let optimize = Self(id: "optimize", page: .optimize)
    static let markdown = Self(id: "markdown", page: .markdown)
    static let custom = Self(id: "custom", page: .custom)
    static let buttons = [optimize, markdown]
}

struct PromptProposal: Codable, Sendable {
    let text: String
    var authorization: String?
    var note: String?
}

struct PromptResult: Sendable {
    let blocks: [PromptBlock]
    var note: String?
}

struct PromptScope: Sendable {
    let doc: PromptDocument
    let range: NSRange
    let text: String
    let preset: PromptPreset
    let instruction: String
    let inputBudget: Int
    let turn: PromptTurn?
    var mode: PromptRequestMode { turn?.work?.mode ?? .normal }

    init(_ doc: PromptDocument, selection: NSRange, preset: PromptPreset, instruction: String,
         turn: PromptTurn? = nil, preview: Bool = false) throws {
        self.turn = turn
        self.doc = doc
        self.preset = preset
        self.instruction = instruction
        let layout = doc.composition
        let r = selection.length == 0 ? layout.full : selection
        guard r == r.clipped(to: layout.length), Range(r, in: layout.raw) != nil,
              layout.normalized(r) == r, layout.rawRange(layout.displayRange(r)) == r else { throw PromptFailure.invalidReply }
        range = r
        text = (layout.raw as NSString).substring(with: r)
        if !preview && text.promptTrimmed.isEmpty && (preset.formattingOnly ||
            (instruction.promptTrimmed.isEmpty && turn?.answers.isEmpty != false)) {
            throw PromptFailure.invalidReply
        }
        inputBudget = Self.budget(model: doc.connection?.model, formatting: preset.formattingOnly)
    }

    static func budget(model: PromptModel?, formatting: Bool) -> Int {
        let context = min(8_000_000, max(1, model?.capabilities.context ?? 65536))
        let thinking = !formatting && model?.selectedEffort != PromptEffort.none
        let maxOutput = max(1, model?.capabilities.output ?? 16_384)
        let reserved = min(thinking ? 65_536 : 16_384, maxOutput, context / 2)
        return min(PromptAPIClient.payloadByteLimit / 3, max(0, context - reserved - 2300))
    }

    // Conservative, provider-independent approximation. Actual billing uses API usage.
    static func tokens(bytes: Int) -> Int {
        (bytes + 2) / 3
    }

    func messages(catalog: String, dynamic: String = "", browsing: Bool = false) throws -> [PromptMessage] {
        var parts = try input(browsing: browsing)
        if preset.library {
            parts.catalog = catalog
            parts.related = dynamic
        }
        return parts.messages
    }

    func tools(browsing: Bool) -> [PromptTool] {
        var tools: [PromptTool] = mode == .review ? [] : [.compose]
        if preset.questions && mode != .direct { tools += [.ask, .confirm, .reply] }
        if browsing { tools += [.read, .search] }
        return tools
    }

    func input(browsing: Bool = false, digest: PromptDigest? = nil) throws -> PromptRequestInput {
        let rules = PromptRules.system(formattingOnly: preset.formattingOnly, mode: mode, browsing: browsing)
        let target = range == doc.composition.full ? "全部正文" : "仅选区，不补写上下文"
        let data = try JSONSerialization.data(withJSONObject: ["正文": text],
                                              options: [.sortedKeys, .withoutEscapingSlashes])
        let draft = "编辑材料（\(target)）\n" + String(decoding: data, as: UTF8.self)
        let preferences = doc.instructions.guidance(for: preset)
        let history = preset.formattingOnly ? "" : PromptDigest.history(doc.effectiveMemory, digest: digest ?? doc.digest)
        var parts = ["当前编辑要求", instruction]
        if let turn, !preset.formattingOnly {
            if !turn.answers.isEmpty {
                parts.append("本轮交流（按时间顺序，以最新回答为准）")
                parts += turn.answers.map { $0.context(current: true) }
            }
            if turn.work?.changed == true {
                parts.append("用户已更新草稿。请重读最新编辑材料，忽略已经失效的决定和旧写入授权。")
            }
        }
        if mode == .normal, turn?.answers.last?.action == .supplement {
            parts.append("本次是补充说明。更新理解后用 confirm 再次核对，或就关键问题用 ask。只有用户在这次补充中明确说「就写吧」等同意写入的话，才可调用 compose，且必须用 authorization 逐字引用授权原话。")
        }
        return PromptRequestInput(system: rules, shared: preferences.shared, history: history, draft: draft,
                                  operation: preferences.operation, current: parts.joined(separator: "\n"))
    }

    func applying(_ proposal: PromptProposal) throws -> PromptResult {
        let after = proposal.text
        guard !after.promptTrimmed.isEmpty else { throw PromptFailure.invalidReply }
        try validate(text, after)
        let layout = doc.composition
        let blocks: [PromptBlock]
        if text.utf8.elementsEqual(after.utf8) {
            blocks = doc.draft
        } else {
            blocks = layout.revising(range, with: after)
            let raw = PromptComposition(blocks, library: layout.library).raw
            try validate(layout.raw, raw)
        }
        return PromptResult(blocks: blocks, note: preset.formattingOnly ? nil : proposal.note?.promptTrimmed)
    }

    private func validate(_ before: String, _ after: String) throws {
        guard PromptComposition.images(in: before) == PromptComposition.images(in: after),
              before.hasPrefix("/goal ") == after.hasPrefix("/goal ") else { throw PromptFailure.missingAsset }
    }
}
