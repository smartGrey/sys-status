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

enum PromptDraftRow: Identifiable {
    enum ID: Hashable {
        case reference([UUID])
        case match(PromptMatch.ID)

        var referencePath: [UUID]? {
            if case .reference(let path) = self { return path }
            return nil
        }
    }

    case reference(PromptOccurrence, rails: IndexSet)
    case match(PromptMatch)

    var id: ID {
        switch self {
        case .reference(let ref, _): .reference(ref.id)
        case .match(let hit): .match(hit.id)
        }
    }

    // Both inputs follow the draft's UTF-16 offsets. Keep the original traversal
    // order for references that start together, including identical parent/child ranges.
    static func ordered(_ refs: [PromptOccurrence], matches: [PromptMatch]) -> [Self] {
        var lastChild = [[UUID]: Int]()
        for (i, ref) in refs.enumerated() where ref.depth > 0 {
            lastChild[Array(ref.id.dropLast())] = i
        }
        var rows = [Self](), rails = IndexSet()
        var pending = matches[...]
        for (i, ref) in refs.enumerated() {
            while let hit = pending.first, hit.range.location < ref.range.location {
                rows.append(.match(hit))
                pending.removeFirst()
            }
            if ref.depth == 0 {
                rails.removeAll()
            } else {
                let level = ref.depth - 1
                if lastChild[Array(ref.id.dropLast())] == i { rails.remove(level) }
                else { rails.insert(level) }
            }
            rows.append(.reference(ref, rails: rails))
        }
        rows.append(contentsOf: pending.map(Self.match))
        return rows
    }
}

struct PromptInspector: View {
    @ObservedObject var owner: PromptController
    @State private var comparing: PromptMatch.ID?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if owner.draftRows.isEmpty {
                        Text("暂无引用或匹配").foregroundStyle(.tertiary).font(.callout).padding(6)
                    }
                    ForEach(owner.draftRows) { row in
                        item(row)
                            .frame(height: 26)
                            .contentShape(Rectangle())
                            .onHover { over in
                                if over { owner.hoveredTarget = row.id }
                                else if owner.hoveredTarget == row.id { owner.hoveredTarget = nil }
                            }
                    }
                }.padding(.horizontal, 5).padding(.vertical, 11)
            }
            .onChange(of: owner.hoveredTarget) { _, target in
                guard let target, owner.textView?.isUnderPointer == true else { return }
                proxy.scrollTo(target)
            }
            .onChange(of: owner.matchesInDraft) { _, matches in
                if let comparing, !matches.contains(where: { $0.id == comparing }) { self.comparing = nil }
            }
        }
    }

    @ViewBuilder
    private func item(_ row: PromptDraftRow) -> some View {
        switch row {
        case .reference(let ref, let rails):
            reference(ref, rails: rails)
        case .match(let hit):
            match(hit)
        }
    }

    private func reference(_ ref: PromptOccurrence, rails: IndexSet) -> some View {
        let ink = Color(nsColor: PromptInk.source)
        let selected = owner.activeTarget == .reference(ref.id)
        let path = owner.activeTarget?.referencePath?.starts(with: ref.id) == true
        return HStack(spacing: 0) {
            if ref.depth == 0 {
                Text("@").fontWeight(.semibold).foregroundStyle(ink).frame(width: 21)
            } else {
                guides(depth: ref.depth, rails: rails, ink: ink.opacity(path ? 0.65 : 0.31))
            }
            Text(verbatim: ref.path.last ?? "").lineLimit(1)
                .fontWeight(ref.depth == 0 || path ? .medium : .regular)
                .foregroundStyle(ref.depth == 0 || path ? ink : Color.primary.opacity(0.82))
        }
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(ink.opacity(selected ? 0.14 : path ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if let entry = owner.library.entries[ref.source] { owner.present(.editor(entry)) }
        }
        .simultaneousGesture(TapGesture().onEnded { owner.locate(.reference(ref.id)) })
        .accessibilityElement(children: .combine)
        .accessibilityLabel("引用，" + ref.path.joined(separator: "，"))
        .accessibilityAddTraits(.isButton).accessibilityAction { owner.locate(.reference(ref.id)) }
        .help(ref.path.joined(separator: " › ") + "\n单击定位，双击编辑原文")
    }

    private func guides(depth: Int, rails: IndexSet, ink: Color) -> some View {
        let indent = min(depth, 4)
        return Canvas { context, size in
            var lines = Path()
            for level in 0..<indent {
                let x = CGFloat(level * 12) + 20.5
                let elbow = level == indent - 1
                let continues = rails.contains(elbow ? depth - 1 : level)
                if elbow || continues {
                    lines.move(to: CGPoint(x: x, y: 0))
                    lines.addLine(to: CGPoint(x: x, y: continues ? size.height : 13.5))
                }
                if elbow {
                    lines.move(to: CGPoint(x: x, y: 13.5))
                    lines.addLine(to: CGPoint(x: x + 7, y: 13.5))
                }
            }
            context.stroke(lines, with: .color(ink), lineWidth: 1)
        }.frame(width: CGFloat(21 + indent * 12))
    }

    private func match(_ hit: PromptMatch) -> some View {
        let active = owner.activeTarget == .match(hit.id)
        let color = Color(nsColor: PromptInk.color(hit.sourceIndex))
        let type = hit.partial ? "局部匹配" : "完整匹配"
        return HStack(spacing: 0) {
            Button { owner.locate(.match(hit.id)) } label: {
                HStack(spacing: 0) {
                    Capsule().fill(color).frame(width: 13, height: 3).frame(width: 21)
                    Text(verbatim: hit.name).lineLimit(1)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .accessibilityLabel(type + "，" + hit.name)
            .help(hit.name + " · " + type + "\n单击定位")
            Button { comparing = hit.id } label: {
                Image(systemName: "ellipsis").font(.caption2).frame(width: 19, height: 20).contentShape(Rectangle())
            }
            .foregroundStyle(.secondary)
            .opacity(active || comparing == hit.id ? 1 : 0)
            .help("对比原文")
            .accessibilityLabel("对比原文")
            .popover(isPresented: Binding(get: { comparing == hit.id }, set: {
                if !$0 && comparing == hit.id { comparing = nil }
            })) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("库中原文").font(.headline)
                        Text(verbatim: owner.library.bodies[hit.source] ?? "")
                        Divider()
                        Text("草稿片段 · " + type).font(.headline)
                        let raw = owner.composition.raw as NSString
                        Text(verbatim: raw.substring(with: hit.range.clipped(to: raw.length)))
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(width: 310, height: 260).padding()
            }
        }
        .buttonStyle(.plain).padding(.horizontal, 3)
        .background(color.opacity(active ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 6))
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
