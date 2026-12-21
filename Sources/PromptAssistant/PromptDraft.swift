import SwiftUI

struct PromptInput: View {
    let field: PromptField
    @Binding var values: [String: String]
    var body: some View {
        let binding = Binding(get: { values[field.name] ?? field.fallback }, set: { values[field.name] = $0 })
        if field.options.isEmpty {
            TextField(field.name, text: binding).textFieldStyle(.roundedBorder)
        } else {
            Picker(field.name, selection: binding) {
                if !field.options.contains(binding.wrappedValue) {
                    Text(binding.wrappedValue.isEmpty ? "选择" : binding.wrappedValue).tag(binding.wrappedValue)
                }
                ForEach(field.options, id: \.self) { Text($0).tag($0) }
            }.labelsHidden()
        }
    }
}

struct PromptDraft: View {
    @ObservedObject var owner: PromptController
    @State private var resetting = false
    private var draft: String { owner.document.composition.raw }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .overlay(alignment: .bottom) {
                    Divider().opacity(0.55).allowsHitTesting(false)
                }
            ZStack(alignment: .topLeading) {
                PromptCanvas(owner: owner)
                if draft.isEmpty {
                    Text("直接写下需求").font(.system(size: 16)).foregroundStyle(.tertiary)
                        .padding(.leading, 22).padding(.top, 14).allowsHitTesting(false)
                }
            }
            if owner.document.connection != nil {
                PromptAgentBar(owner: owner, agent: owner.agent)
            }
        }.alert("重置草稿？", isPresented: $resetting) {
            Button("取消", role: .cancel) {}
            Button("重置", role: .destructive) { owner.resetDraft() }
        } message: {
            Text("清除正文、填空、指令记忆和撤回记录，并停止当前请求。此操作无法撤回。")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if owner.document.connection == nil { PromptGoalButton(owner: owner) }
            Button { owner.undoDraft() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(owner.history.back.isEmpty).help(owner.history.canUndoAI ? "撤回 AI 改写" : "撤回上一步")
            Button { owner.redoDraft() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(owner.history.forward.isEmpty).help("重做")
            if owner.document.draft.contains(where: { $0.marks?.isEmpty == false }) {
                Button(owner.showMarks ? "隐藏改动" : "显示改动") { owner.showMarks.toggle() }
            }
            Spacer(minLength: 0)
            Button("重置") { resetting = true }.foregroundStyle(.secondary)
            Menu {
                Button("将草稿存为提示词") { save(draft) }.disabled(draft.promptTrimmed.isEmpty)
                Button("选区另存为提示词") {
                    let raw = draft as NSString
                    save(raw.substring(with: owner.selection.clipped(to: raw.length)))
                }.disabled(owner.selection.length == 0)
                if !owner.document.recovered.isEmpty {
                    Button("查看旧版未启用内容") {
                        save(PromptComposition(owner.document.recovered).raw)
                    }
                }
                if owner.document.connection == nil {
                    Divider()
                    Button("本稿记忆") { owner.present(.memory) }
                    Button("用量统计") { owner.present(.usage) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            Button(owner.copied == owner.document.draftID ? "已复制 ✓" : owner.selection.length > 0 ? "复制选区" : "复制全文") {
                owner.copyDraft()
            }.buttonStyle(.borderedProminent).disabled(draft.isEmpty).help("⌘ Enter")
        }.buttonStyle(.borderless).font(.system(size: 12)).controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 12)
    }

    private func save(_ text: String) {
        owner.present(.editor(.init(title: String(text.promptTrimmed.prefix(16)), blocks: [.init(text: text)])))
    }
}

struct PromptInspector: View {
    @ObservedObject var owner: PromptController
    @FocusState private var fieldFocus: String?
    @State private var comparing: UUID?
    @State private var position = [UUID: Int]()

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    let fields = PromptField.unique(in: owner.document.draft)
                    if !fields.isEmpty {
                        inputs(fields)
                        Divider().padding(.horizontal, 9).padding(.vertical, 7)
                    }
                    HStack {
                        Text("草稿匹配").font(.headline)
                        Text("\(owner.matchesInDraft.count)").foregroundStyle(.secondary)
                    }.padding(.horizontal, 9)
                    if owner.matchesInDraft.isEmpty {
                        Text("暂无匹配").foregroundStyle(.tertiary).padding(.horizontal, 9)
                    }
                    VStack(spacing: 0) {
                        ForEach(Array(owner.matchesInDraft.enumerated()), id: \.element.id) { index, match in
                            row(match, index)
                            if index + 1 < owner.matchesInDraft.count { PromptRowDivider() }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 16)
            }
            .onChange(of: owner.missing, initial: true) {
                guard let name = owner.missing else { return }
                proxy.scrollTo(name)
                fieldFocus = name
                owner.missing = nil
            }
        }
    }

    private func inputs(_ fields: [PromptField]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let missing = fields.filter { (owner.document.values[$0.name] ?? $0.fallback).promptTrimmed.isEmpty }
            HStack {
                Text("填空").font(.headline)
                if !missing.isEmpty { Text("\(missing.count) 处待填").font(.caption).foregroundStyle(.orange) }
            }
            ForEach(fields) { field in
                VStack(alignment: .leading, spacing: 5) {
                    Text(field.name).font(.caption).foregroundStyle(.secondary)
                    PromptInput(field: field, values: Binding(get: { owner.document.values }, set: { v in
                        owner.change(.field(field.name)) { $0.values = v }
                    })).focused($fieldFocus, equals: field.name)
                }.id(field.name)
            }
        }.padding(.horizontal, 9)
    }

    private func row(_ match: PromptMatch, _ index: Int) -> some View {
        let active = owner.hoveredMatch == match.id
        let color = Color(nsColor: PromptInk.color(index))
        return HStack(spacing: 5) {
            Button {
                let offset = position[match.id, default: 0] % match.ranges.count
                owner.select(match.ranges[offset].clipped(to: owner.document.composition.length))
                position[match.id] = offset + 1
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Capsule().fill(color).frame(width: 14, height: 3).offset(y: -4)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(match.name).lineLimit(2).multilineTextAlignment(.leading)
                        if match.partial || match.ranges.count > 1 {
                            Text((match.partial ? "局部匹配" : "完整匹配") + (match.ranges.count > 1 ? " · \(match.ranges.count) 处" : ""))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.help("定位匹配内容，多次点击切换位置")
            Button { comparing = match.id } label: {
                Image(systemName: "ellipsis").font(.caption2).frame(width: 17, height: 18).contentShape(Rectangle())
            }.opacity(active ? 1 : 0.32).help("对比原文")
                .popover(isPresented: Binding(get: { comparing == match.id }, set: { if !$0 { comparing = nil } })) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 9) {
                            Text("库中原文").font(.headline)
                            Text(owner.library.bodies[match.id] ?? "")
                            Divider()
                            Text("草稿匹配").font(.headline)
                            let raw = owner.document.composition.raw as NSString
                            ForEach(match.ranges, id: \.self) { r in Text(raw.substring(with: r.clipped(to: raw.length))) }
                        }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }.frame(width: 310, height: 260).padding()
                }
        }.buttonStyle(.plain).padding(.horizontal, 9).padding(.vertical, 6)
            .background(active ? color.opacity(0.11) : .clear)
            .onHover { over in
                if over { owner.hoveredMatch = match.id }
                else if active { owner.hoveredMatch = nil }
            }
    }
}

struct PromptGoalButton: View {
    @ObservedObject var owner: PromptController

    var body: some View {
        Button(owner.goal ? "取消 goal" : "/goal") { owner.toggleGoal() }
            .buttonStyle(PromptActionStyle(selected: owner.goal))
    }
}

struct PromptActionStyle: ButtonStyle {
    var selected = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12))
            .fixedSize().padding(.horizontal, 9).padding(.vertical, 5)
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .background((selected ? Color.accentColor : Color.secondary)
                .opacity(configuration.isPressed ? 0.25 : 0.13), in: RoundedRectangle(cornerRadius: 6))
            .opacity(enabled ? 1 : 0.45)
    }
}
