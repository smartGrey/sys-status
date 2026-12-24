import SwiftUI

// Only offer sources that cannot lead back to an open editor.
// The main browser's selection, filters and preview stay untouched.
@MainActor @Observable
final class PromptReferenceSearch: Identifiable {
    struct Row: Identifiable {
        let id: UUID
        let title: String
        let summary: String
        let allowsAIReference: Bool
        let manual: Bool
    }

    private let candidates: [Row]
    private let byID: [UUID: Row]
    private let index: PromptIndex
    private let frequency: [UUID: Double]
    private(set) var rows: [Row]
    private(set) var position = 0
    var current: UUID? { rows.indices.contains(position) ? rows[position].id : nil }
    var isEmpty: Bool { candidates.isEmpty }
    var visibleRowCount: Int { min(5, max(1, candidates.count)) }

    convenience init(edit: PromptLibraryEdit, document: PromptDocument, frequency: [UUID: Double] = [:]) {
        self.init(document: document, graph: edit.graph, excluding: edit.excluded, frequency: frequency)
    }

    convenience init(owner: PromptController) {
        self.init(document: owner.document, graph: owner.library, index: owner.libraryIndex, frequency: owner.frequency.scores())
    }

    private init(document: PromptDocument, graph: PromptLibrary, excluding excluded: Set<UUID> = [],
                 index shared: PromptIndex? = nil, frequency: [UUID: Double]) {
        self.frequency = frequency
        var snapshot = document
        // Keep the document order for a newly enabled manual sort.
        snapshot.entries = document.entries.compactMap { graph.entries[$0.id] }.filter {
            !excluded.contains($0.id) && graph.bodies[$0.id]?.promptTrimmed.isEmpty == false
        }
        let sorted = snapshot.matches(search: "", filter: [], library: graph).sorted {
            frequency[$0.id, default: 0] > frequency[$1.id, default: 0]
        }
        index = shared ?? PromptIndex(document: snapshot, entries: sorted, library: graph)
        let items = sorted.map { entry in
            let text = document.summary(graph.bodies[entry.id] ?? "")
            return Row(id: entry.id, title: entry.title,
                       summary: text.split(whereSeparator: \.isWhitespace).joined(separator: " "),
                       allowsAIReference: entry.allowsAIReference, manual: graph.containsManualText.contains(entry.id))
        }
        candidates = items
        byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        rows = items
    }

    func search(_ query: String) {
        rows = query.promptTrimmed.isEmpty ? candidates : index.rank(query, frequency: frequency).compactMap { byID[$0] }
        position = 0
    }

    func select(_ id: UUID) {
        if let index = rows.firstIndex(where: { $0.id == id }) { position = index }
    }

    func move(_ delta: Int) {
        position = max(0, min(position + delta, rows.count - 1))
    }
}

struct PromptReferenceRows: View {
    let search: PromptReferenceSearch
    var quickAnchors: NSMapTable<NSUUID, NSView>?
    private var quick: Bool { quickAnchors != nil }
    let finish: (UUID) -> Void

    var body: some View {
        Group {
            if search.rows.isEmpty {
                Text(search.isEmpty ? "暂无可引用的提示词" : "没有匹配的提示词")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(search.rows) { row in
                                Button { finish(row.id) } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 4) {
                                            Text(verbatim: row.title).fontWeight(.medium)
                                            if row.manual {
                                                PromptManualBadge(label: row.allowsAIReference ? "包含仅手动使用的内容" : "仅手动使用")
                                            }
                                        }
                                        Text(verbatim: row.summary).font(.callout).foregroundStyle(.secondary)
                                    }
                                    .lineLimit(1).padding(.horizontal, 9)
                                    .frame(maxWidth: .infinity, minHeight: quick ? 52 : 46, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(ReferenceRowStyle(selected: row.id == search.current))
                                .background {
                                    if let quickAnchors { PromptRowAnchor(id: row.id, table: quickAnchors) }
                                }
                                .focusable(!quick)
                                .accessibilityAddTraits(row.id == search.current ? .isSelected : [])
                                .id(row.id)
                            }
                        }
                    }
                    .onChange(of: search.current) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }
            }
        }
        .controlSize(.regular).font(.body)
    }

    private struct ReferenceRowStyle: ButtonStyle {
        let selected: Bool
        @State private var hover = false

        func makeBody(configuration: Configuration) -> some View {
            configuration.label.background(
                selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(hover ? 0.06 : 0),
                in: RoundedRectangle(cornerRadius: 7)
            ).onHover { hover = $0 }
        }
    }
}
