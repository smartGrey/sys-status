import SwiftUI

struct PromptContextIndicator: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var agent: PromptAgent
    let preview: PromptContextUsage?
    let compact: Bool
    @State private var open = false

    private var usage: PromptContextUsage? { agent.requestUsage ?? preview }
    private var capacity: Int? { owner.document.contextCapacity }
    private var fraction: Double? {
        guard let capacity, let usage else { return nil }
        return Double(usage.total) / Double(capacity)
    }
    private var label: String {
        guard let usage else { return "—" }
        guard let fraction else {
            return "≈" + usage.total.formatted(.number.notation(.compactName).precision(.significantDigits(1...2))) + " Token"
        }
        if fraction < 0.0001 { return "<0.01%" }
        if fraction > 1 { return ">100%" }
        return fraction.formatted(.percent.precision(.fractionLength(0...(fraction < 0.01 ? 2 : 1))))
    }
    private var help: String {
        guard let usage else { return "上下文占用" }
        let limit = capacity.map { " / \($0.formatted())" } ?? ""
        let lookup = usage.preview && usage.browsing ? "\n未计入发送时的检索结果" : ""
        return "\(usage.operation) · 约 \(usage.total.formatted())\(limit) Token" + lookup
    }

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 4) {
                if capacity != nil {
                    ZStack {
                        Circle().stroke(.secondary.opacity(0.32), lineWidth: 2)
                        Circle().trim(from: 0, to: min(1, fraction ?? 0))
                            .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
                    }.frame(width: 12, height: 12)
                }
                if !compact || capacity == nil {
                    Text(label).monospacedDigit().font(.system(size: 11)).lineLimit(1)
                        .frame(width: capacity == nil ? 78 : 40, alignment: .leading)
                }
            }
            .padding(.horizontal, 3).frame(height: 20).contentShape(Rectangle())
            .foregroundStyle(usage?.nearLimit == true ? Color.orange : Color.secondary)
        }
        .buttonStyle(.plain).fixedSize()
        .help(help).accessibilityLabel("上下文占用").accessibilityValue(help)
        .popover(isPresented: $open, arrowEdge: .top) {
            PromptContextDetails(owner: owner, agent: agent, usage: usage, capacity: capacity, label: label) {
                open = false
                agent.compact(owner)
            }
        }
    }
}

struct PromptContextDetails: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var agent: PromptAgent
    let usage: PromptContextUsage?
    let capacity: Int?
    let label: String
    let compact: () -> Void
    @State private var expanded = false

    var body: some View {
        let count = owner.document.effectiveMemory.count
        let digest = agent.pendingDigest ?? owner.document.digest
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("上下文占用").font(.headline)
                Spacer()
                if capacity != nil { Text(label).fontWeight(.medium) }
            }
            if let usage {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text(usage.operation)
                        Spacer()
                        if let capacity {
                            Text("约 \(usage.total.formatted()) / \(capacity.formatted()) Token")
                        } else { Text("约 \(usage.total.formatted()) Token") }
                    }.foregroundStyle(.secondary)
                    if let capacity {
                        ProgressView(value: min(1, Double(usage.total) / Double(capacity)))
                            .tint(usage.nearLimit ? .orange : .accentColor)
                    }
                }
                VStack(spacing: 7) {
                    item("本稿记忆", usage.history)
                    item("系统规则与工具", usage.rules)
                    item("草稿与当前要求", usage.current)
                    Group {
                        if usage.preview && usage.browsing {
                            HStack { Text("提示词库"); Spacer(); Text("发送时检索").foregroundStyle(.secondary) }
                        } else { item("提示词库", usage.library) }
                    }
                    .help("仅统计本次提供给 AI 的素材。省略的引用只计算标记，手动插入的文字按草稿范围计算。")
                }
                if usage.nearLimit {
                    Text("预留输出空间后，可用输入空间已接近上限")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else { Text("正在估算").foregroundStyle(.secondary) }
            Divider()
            if let digest {
                DisclosureGroup("前 \(digest.count) 轮摘要", isExpanded: $expanded) {
                    ScrollView {
                        Text(verbatim: digest.text).lineSpacing(3).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxHeight: 145).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                }
            }
            HStack {
                Text("\(count) 轮有效记忆").foregroundStyle(.secondary)
                Spacer()
                Button("压缩对话", action: compact)
                    .disabled(agent.active || !owner.document.canCompact)
                    .help("使用当前模型摘要较早的对话，保留最近 3 轮原文")
            }
        }
        .font(.system(size: 12)).controlSize(.small).monospacedDigit()
        .padding(16).frame(width: 298)
    }

    private func item(_ title: String, _ tokens: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(tokens.formatted()).foregroundStyle(.secondary)
        }
    }
}
