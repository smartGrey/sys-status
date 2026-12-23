import Foundation

/// The same message boundaries are used for the provider, budget checks and UI.
struct PromptRequestInput: Sendable {
    let system: String
    let shared: String
    var history: String
    let draft: String
    let operation: String
    let current: String
    var catalog = ""
    var related = ""

    var historyText: String { history.isEmpty ? "" : "本稿历史要求\n" + history }
    var relatedText: String { related.isEmpty ? "" : "本地检索结果\n" + related }
    var messages: [PromptMessage] {
        // Keep the shared prefix intact when switching writing actions or answering a question.
        let sections = [shared, catalog, historyText, relatedText, draft, operation, current]
        return [PromptMessage(role: "system", content: system)] + sections.compactMap {
            $0.isEmpty ? nil : PromptMessage(role: "user", content: $0)
        }
    }

    static func cost(_ messages: [PromptMessage]) -> Int {
        messages.reduce(0) { sum, message in
            let bytes = (try? JSONEncoder().encode(message).count) ?? 0
            return sum + PromptScope.tokens(bytes: bytes) + 8
        }
    }
}

struct PromptContext: Sendable {
    let scope: PromptScope
    var input: PromptRequestInput
    private(set) var markers = Set<String>()
    private(set) var lookup: PromptCatalog?
    private(set) var searchBudget = 0
    private(set) var compression: PromptCompaction?
    var tools: [PromptTool] { scope.tools(browsing: lookup != nil) }

    init(_ scope: PromptScope, graph: PromptLibrary? = nil, digest: PromptDigest? = nil,
         automatic: Bool = true) throws {
        self.scope = scope
        var base = try scope.input(digest: digest)
        let cost = PromptRequestInput.cost(base.messages)
        let budget = scope.inputBudget
        let remaining = max(0, budget - cost - 1200)
        let doc = scope.doc
        let planning = automatic && scope.preset.library && doc.canCompact
        let pressure = cost * 10 >= budget * 9
        if planning && pressure { compression = PromptCompaction(doc) }
        input = base
        // Library pressure, retrieval and preview all start from the same set of
        // allowed entries. Manual-only libraries cost nothing, even at a tiny budget.
        guard scope.preset.library, doc.entries.contains(where: \.allowsAIReference) else { return }
        let catalog = try PromptCatalog(graph: graph ?? PromptLibrary(doc.entries), tags: doc.tags, groups: doc.groups)
        func material(_ format: PromptCatalog.Format, limit: Int) throws -> (text: String, markers: Set<String>)? {
            guard limit > 0, let item = try catalog.render(format, maxBytes: limit * 3),
                  PromptRequestInput.cost([.init(role: "user", content: item.text)]) <= limit else { return nil }
            return item
        }
        for format in [PromptCatalog.Format.expanded, .compact] {
            if let item = try material(format, limit: remaining) {
                input.catalog = item.text
                markers = item.markers
                return
            }
        }
        // Only spend a request on behalf of the library if a reasonable summary
        // would restore complete coverage. Never discard a recent turn to do it.
        if planning && !pressure, let candidate = PromptCompaction(doc) {
            base.history = doc.effectiveMemory.suffix(PromptDigest.recent).map(\.summary).joined(separator: "\n\n")
            let projected = budget - PromptRequestInput.cost(base.messages) - candidate.target - 40 - 1200
            if projected > remaining,
               try material(.expanded, limit: projected) != nil || material(.compact, limit: projected) != nil {
                compression = candidate
            }
        }
        lookup = catalog
        searchBudget = min(8_000, remaining / 2)
        input = try scope.input(browsing: true, digest: digest)
    }
}

struct PromptContextUsage: Equatable, Sendable {
    let operation: String
    let history: Int
    let rules: Int
    let current: Int
    let library: Int
    let browsing: Bool
    let preview: Bool
    let nearLimit: Bool
    var total: Int { history + rules + current + library }

    @concurrent static func estimate(_ doc: PromptDocument, graph: PromptLibrary, selection: NSRange,
                                     instruction: String, turn: PromptTurn?) async throws -> Self {
        let preset = PromptPreset.buttons.first { $0.title == turn?.title } ?? .custom
        let range = turn?.work?.needsSelection == true ? selection : (turn?.work?.selection ?? (turn == nil ? selection : NSRange()))
        let scope = try PromptScope(doc, selection: range, preset: preset, instruction: turn?.instruction ?? instruction,
                                    turn: turn, preview: true)
        let context = try PromptContext(scope, graph: graph, automatic: false)
        try Task.checkCancellation()
        return try Self(context, preview: true)
    }

    init(_ context: PromptContext, preview: Bool = false, tools: [PromptTool]? = nil,
         extra: ArraySlice<PromptMessage> = []) throws {
        let scope = context.scope, input = context.input
        operation = scope.preset.title
        self.preview = preview
        browsing = context.lookup != nil
        history = PromptTokenEstimate.count(input.historyText)
        var editing = PromptTokenEstimate()
        editing.add(input.draft)
        editing.add(input.current)
        current = editing.tokens
        // Count only what was serialized, including omission markers. Text inserted
        // manually is already in the editing range and needs no library lookup.
        var material = PromptTokenEstimate()
        material.add(input.catalog)
        material.add(input.relatedText)
        var fixed = PromptTokenEstimate()
        fixed.add(input.system)
        fixed.add(input.shared)
        fixed.add(input.operation)
        if let connection = scope.doc.connection {
            let client = PromptAPIClient(connection: connection, formatting: scope.preset.formattingOnly)
            fixed.add(try client.toolText(tools ?? context.tools))
        }
        let reads = Set(extra.flatMap { $0.tool_calls ?? [] }.filter {
            $0.function.name == PromptTool.read.rawValue || $0.function.name == PromptTool.search.rawValue
        }.map(\.id))
        for message in extra {
            if let id = message.tool_call_id, reads.contains(id) {
                material.add(message.content ?? "")
            } else {
                fixed.add(String(decoding: try JSONEncoder().encode(message), as: UTF8.self))
            }
        }
        library = material.tokens
        rules = fixed.tokens
        nearLimit = PromptRequestInput.cost(input.messages + extra) * 10 >= scope.inputBudget * 9
    }
}
