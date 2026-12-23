import SwiftUI

struct PromptDraft: View {
    @ObservedObject var owner: PromptController
    @State private var resetting = false
    private var draft: String { owner.composition.raw }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if owner.find.isOpen { PromptFindBar(owner: owner) }
                else { toolbar }
            }
            .padding(.horizontal, 12).frame(height: 48)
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
            Text("清除正文、指令记忆和撤回记录，并停止当前请求。此操作无法撤回。")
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
            Button { owner.find.open(owner) } label: {
                Image(systemName: "magnifyingglass").frame(width: 22, height: 24).contentShape(Rectangle())
            }.help("查找草稿（⌘F）").accessibilityLabel("查找草稿")
            Button("重置") { resetting = true }.foregroundStyle(.secondary)
            Menu {
                Button("将草稿存为提示词") { save(owner.composition.full) }.disabled(draft.promptTrimmed.isEmpty)
                Button("选区另存为提示词") {
                    save(owner.selection)
                }.disabled(owner.selection.length == 0)
                if !owner.document.recovered.isEmpty {
                    Button("查看旧版未启用内容") {
                        present([.init(text: PromptComposition(owner.document.recovered).raw)])
                    }
                }
                if owner.document.connection == nil {
                    Divider()
                    Button("本稿记忆") { owner.present(.memory) }
                    Button("用量统计") { owner.present(.usage) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            copyButton
        }.buttonStyle(.borderless).font(.system(size: 12)).controlSize(.small)
    }

    private var copyButton: some View {
        let title = owner.selection.length > 0 ? "复制选区" : "复制全文"
        let feedback = "已复制 ✓"
        let copied = owner.copied == owner.document.draftID
        return Button { owner.copyDraft() } label: {
            // Reserve both labels' natural widths so feedback never shifts nearby controls.
            ZStack {
                Text(title).opacity(copied ? 0 : 1)
                Text(feedback).opacity(copied ? 1 : 0)
            }.fixedSize()
        }
        .promptPanelPrimaryAction()
        .accessibilityLabel(copied ? feedback : title)
        .disabled(draft.isEmpty).help("⌘ Enter")
    }

    private func save(_ range: NSRange) {
        present(owner.composition.extract(range))
    }

    private func present(_ blocks: [PromptBlock]) {
        let text = PromptComposition(blocks, library: owner.library).raw
        owner.present(.editor(.init(title: String(text.promptTrimmed.prefix(16)), blocks: blocks)))
    }
}

struct PromptInspector: View {
    @ObservedObject var owner: PromptController
    @State private var comparing: UUID?
    @State private var position = [UUID: Int]()

    @State private var folded = Set<[UUID]>()

    var body: some View {
        let references = owner.composition.references
        let roots = owner.composition.links.count
        let active = owner.hoveredReference ?? owner.locatedReference
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !references.isEmpty {
                        heading("草稿引用", roots)
                        ForEach(PromptBranch.visible(references, folded: folded)) { branch in
                            reference(branch, active: active)
                        }
                    }
                    if !owner.matchesInDraft.isEmpty {
                        if roots > 0 { Divider().padding(.vertical, 12) }
                        heading("文字匹配", owner.matchesInDraft.count)
                        ForEach(Array(owner.matchesInDraft.enumerated()), id: \.element.id) { index, match in
                            row(match, index)
                            if index + 1 < owner.matchesInDraft.count { PromptRowDivider() }
                        }
                    } else if references.isEmpty {
                        Text("草稿引用").font(.headline).padding(.horizontal, 9)
                        Text("暂无引用或匹配").foregroundStyle(.tertiary).font(.callout).padding(9)
                    }
                }.padding(.vertical, 16)
            }
            .onChange(of: owner.hoveredReference) { _, id in
                guard let id, owner.textView?.isUnderPointer == true else { return }
                let path = (1...id.count).map { Array(id.prefix($0)) }
                proxy.scrollTo(path.first(where: { folded.contains($0) }) ?? id)
            }
            .onChange(of: owner.document.draftID) { folded.removeAll(); position.removeAll() }
        }
    }

    private func heading(_ title: String, _ count: Int) -> some View {
        HStack {
            Text(title).font(.headline)
            Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
        }.padding(.horizontal, 9).padding(.bottom, 7)
    }

    private func reference(_ branch: PromptBranch, active: [UUID]?) -> some View {
        let ref = branch.ref
        let collapsed = folded.contains(ref.id)
        let path = active?.starts(with: ref.id) == true
        let selected = active == ref.id || (collapsed && path)
        let depth = min(ref.depth, 4)
        let ink = Color(nsColor: PromptInk.source)
        return HStack(spacing: 0) {
            if depth > 0 {
                Canvas { context, size in
                    var lines = Path()
                    for level in 0..<depth {
                        let x = CGFloat(level * 10) + 8.5
                        if level == depth - 1 || branch.rails.contains(level) {
                            lines.move(to: CGPoint(x: x, y: 0))
                            lines.addLine(to: CGPoint(x: x, y: level == depth - 1 && !branch.rails.contains(level) ? 13.5 : size.height))
                        }
                        if level == depth - 1 {
                            lines.move(to: CGPoint(x: x, y: 13.5))
                            lines.addLine(to: CGPoint(x: x + 6, y: 13.5))
                        }
                    }
                    context.stroke(lines, with: .color(ink.opacity(path ? 0.65 : 0.29)), lineWidth: 1)
                }.frame(width: CGFloat(depth * 10))
            }
            if branch.hasChildren {
                Button {
                    if collapsed { folded.remove(ref.id) } else { folded.insert(ref.id) }
                } label: {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 17, height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(collapsed ? "展开" : "折叠")
            } else { Color.clear.frame(width: depth > 0 ? 8 : 17) }
            HStack(spacing: 4) {
                if ref.depth == 0 { Text("@").fontWeight(.semibold).foregroundStyle(ink) }
                Text(verbatim: ref.path.last ?? "").lineLimit(1)
                    .fontWeight(ref.depth == 0 || path ? .medium : .regular)
                    .foregroundStyle(ref.depth == 0 || path ? ink : Color.primary.opacity(0.82))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).contentShape(Rectangle())
            .onTapGesture(count: 2) {
                if let entry = owner.library.entries[ref.source] { owner.present(.editor(entry)) }
            }
            .simultaneousGesture(TapGesture().onEnded { owner.locate(ref) })
            .accessibilityAddTraits(.isButton).accessibilityAction { owner.locate(ref) }
            .help(ref.path.joined(separator: " › ") + "\n单击定位，双击编辑原文")
        }.padding(.horizontal, 6).frame(height: 26)
            .background(ink.opacity(selected ? 0.14 : path ? 0.055 : 0))
            .contentShape(Rectangle())
            .onHover { over in
                if over { owner.hoveredReference = ref.id }
                else if owner.hoveredReference == ref.id { owner.hoveredReference = nil }
            }
    }

    private func row(_ match: PromptMatch, _ index: Int) -> some View {
        let active = owner.hoveredMatch == match.id
        let color = Color(nsColor: PromptInk.color(index))
        return HStack(spacing: 5) {
            Button {
                let offset = position[match.id, default: 0] % match.ranges.count
                owner.select(match.ranges[offset].clipped(to: owner.composition.length))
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
                            let raw = owner.composition.raw as NSString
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

extension Button {
    // The nonactivating panel stays usable while another window has focus.
    // Keep just its primary actions prominent, without changing keyboard focus.
    func promptPanelPrimaryAction() -> some View {
        buttonStyle(.borderedProminent).environment(\.appearsActive, true)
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

struct PromptBranch: Identifiable {
    let ref: PromptOccurrence
    var id: [UUID] { ref.id }
    let hasChildren: Bool
    let rails: IndexSet

    static func visible(_ refs: [PromptOccurrence], folded: Set<[UUID]>) -> [Self] {
        // The last child of each parent ends its vertical guide at the elbow.
        var last = [[UUID]: Int]()
        for (i, ref) in refs.enumerated() where ref.depth > 0 {
            last[Array(ref.id.dropLast())] = i
        }
        var rails = IndexSet(), hiddenBelow: Int?
        var result = [Self]()
        for (i, ref) in refs.enumerated() {
            if let hiddenBelow, ref.depth > hiddenBelow { continue }
            hiddenBelow = folded.contains(ref.id) ? ref.depth : nil
            if ref.depth > 0 {
                let level = min(4, ref.depth) - 1
                if last[Array(ref.id.dropLast())] != i { rails.insert(level) }
                else { rails.remove(level) }
            }
            result.append(.init(ref: ref, hasChildren: i + 1 < refs.count && refs[i + 1].depth > ref.depth, rails: rails))
        }
        return result
    }
}
