import SwiftUI

// The confirmation applies to the reviewed source, its expanded content and
// the specific parents which would start exposing manual-only passages.
struct PromptRemoval: Equatable {
    let item: PromptEntry
    let body: String
    let impact: PromptImpact
    let exposed: [String]

    init?(_ id: UUID, document: PromptDocument, graph: PromptLibrary) {
        guard let item = graph.entries[id], let text = graph.bodies[id], !graph.invalid else { return nil }
        self.item = item
        body = text
        impact = PromptImpact(id, document: document, graph: graph)
        exposed = impact.direct.filter { graph.exposesTextOnRemoval(of: id, in: $0) }.map(\.title)
    }

    var referenced: Bool { !impact.direct.isEmpty || !impact.indirect.isEmpty || impact.draft }

    var warning: String? {
        guard !exposed.isEmpty else { return nil }
        let names = exposed.prefix(2).map { "「\($0)」" }.joined(separator: "、")
        let parents = names + (exposed.count > 2 ? "等 \(exposed.count) 条提示词" : "")
        return "转换后，AI 可通过\(parents)自动参考原本仅供手动使用的内容。"
    }

    var draftMessage: String {
        var parts = [String]()
        if impact.draft { parts.append("直接引用转为普通正文") }
        if !impact.via.isEmpty {
            parts.append("保留对" + impact.via.map { "「\($0.title)」" }.joined(separator: "、") + "的引用")
        }
        return parts.joined(separator: "\n")
    }
}

struct PromptRemovalDialog: View {
    let owner: PromptController
    let plan: PromptRemoval
    let review: Bool

    private var title: String {
        if review { return "「\(plan.item.title)」仍被引用" }
        return plan.referenced ? "转换引用并删除「\(plan.item.title)」？" : "删除「\(plan.item.title)」？"
    }

    private var summary: String {
        if review { return "直接引用会转为普通正文。间接引用的关系保持不变。" }
        return plan.referenced ? "引用处将保留当前展开的正文。删除后无法撤销。" :
            "这条提示词没有被引用。删除后无法撤销。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            ViewThatFits(in: .vertical) {
                details.fixedSize(horizontal: false, vertical: true)
                ScrollView { details }.frame(height: 320)
            }.frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Spacer()
                Button("取消", role: .cancel) { owner.dialog = nil }
                    .keyboardShortcut(.cancelAction)
                if review {
                    Button("继续…") { owner.continueRemoval() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(plan.referenced ? "转换并删除" : "删除", role: .destructive) { owner.confirmRemoval() }
                        .buttonStyle(.borderedProminent).tint(.red)
                }
            }.controlSize(.large)
        }
        .padding(24)
        .frame(width: 460)
        .interactiveDismissDisabled()
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: title).font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(verbatim: summary).font(.system(size: 14)).foregroundStyle(.secondary).lineSpacing(3)
            if let message = plan.warning {
                PromptReferenceWarning(message: message).lineSpacing(3)
            }
            if review {
                VStack(alignment: .leading, spacing: 10) {
                    if !plan.impact.direct.isEmpty {
                        row("直接引用", plan.impact.direct.map(\.title).joined(separator: "、"))
                    }
                    if !plan.impact.indirect.isEmpty {
                        Divider()
                        row("间接引用", plan.impact.indirect.map(\.title).joined(separator: "、"))
                    }
                    if !plan.draftMessage.isEmpty {
                        if !plan.impact.direct.isEmpty { Divider() }
                        row("当前草稿", plan.draftMessage)
                    }
                }
                .padding(13)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: name).foregroundStyle(.secondary).frame(width: 66, alignment: .leading)
            Text(verbatim: value).lineSpacing(3)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
