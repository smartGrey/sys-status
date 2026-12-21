import SwiftUI

struct PromptMemoryPanel: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var agent: PromptAgent
    @State private var removing: UUID?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本稿记忆").font(.headline)
                Text("\(owner.document.memory.count) 轮").foregroundStyle(.secondary)
                Spacer()
                Button("完成") { owner.dialog = nil }.keyboardShortcut(.defaultAction)
            }
            Divider()
            if owner.document.memory.isEmpty {
                ContentUnavailableView("暂无记忆", systemImage: "clock.arrow.circlepath", description: Text("发送的指令和澄清问答会保留至重置草稿"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    ForEach(owner.document.memory) { turn in
                        HStack(alignment: .top) {
                            Text(turn.summary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            if removing == turn.id {
                                Button("取消") { removing = nil }
                                Button("确认移除", role: .destructive) {
                                    owner.document.memory.removeAll { $0.id == turn.id }
                                    removing = nil
                                }
                            } else {
                                Button("移除") { removing = turn.id }.disabled(agent.active)
                            }
                        }.padding(.vertical, 6)
                        Divider()
                    }
                }
            }
        }.padding(20).frame(width: 500, height: 370)
    }
}

private struct PromptRuleTabs: View {
    typealias Page = PromptInstructions.Page
    @Binding var page: Page
    let rules: PromptInstructions
    let saved: PromptInstructions
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focused: Bool
    @State private var lastAction = Page.custom

    var body: some View {
        let track = Color.black.opacity(scheme == .dark ? 0.26 : 0.055)
        HStack(spacing: 9) {
            VStack(spacing: 3) {
                tab(.general)
                HStack(spacing: 3) {
                    tab(.custom)
                    tab(.optimize)
                }
            }
            .padding(3).background(track, in: RoundedRectangle(cornerRadius: 10))
            tab(.markdown)
                .padding(3).frame(width: 167)
                .background(track, in: RoundedRectangle(cornerRadius: 10))
        }
        .frame(height: 65)
        .focusable().focused($focused)
        .onMoveCommand { direction in
            switch (page, direction) {
            case (.custom, .right), (.markdown, .left): page = .optimize
            case (.optimize, .left): page = .custom
            case (.general, .right), (.optimize, .right): page = .markdown
            case (.custom, .up), (.optimize, .up): page = .general
            case (.general, .down): page = lastAction
            default: break
            }
        }
        .onChange(of: page) { if page.usesGeneral { lastAction = page } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("系统提示词")
    }

    private func tab(_ item: Page) -> some View {
        let active = item == page
        let linked = item == .general && page.usesGeneral
        let shape = RoundedRectangle(cornerRadius: 7)
        return Button {
            page = item
            focused = true
        } label: {
            HStack(spacing: 6) {
                icon(item).accessibilityHidden(true)
                Text(item.rawValue).fontWeight(active ? .semibold : .medium)
            }
            .foregroundStyle(linked ? Color(nsColor: .linkColor) : .primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if active {
                    shape.fill(.white.opacity(scheme == .dark ? 0.23 : 1))
                        .overlay(shape.stroke(.white.opacity(0.12)))
                        .shadow(color: .black.opacity(0.14), radius: 1.5, y: 1)
                } else if linked {
                    shape.fill(.blue.opacity(scheme == .dark ? 0.13 : 0.08))
                }
            }
            .overlay(alignment: .trailing) {
                if rules[keyPath: item.key] != saved[keyPath: item.key] {
                    Circle().fill(Color.accentColor).frame(width: 5, height: 5).padding(.trailing, 8)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityHint(item.usesGeneral ? "同时使用共用写作规则" : "")
    }

    @ViewBuilder private func icon(_ item: Page) -> some View {
        switch item {
        case .general:
            Path { path in
                for x in [1, 10] {
                    path.addRoundedRect(in: CGRect(x: x, y: 10, width: 4, height: 4), cornerSize: CGSize(width: 1, height: 1))
                }
                path.addRoundedRect(in: CGRect(x: 5, y: 1, width: 5, height: 3), cornerSize: CGSize(width: 1, height: 1))
                path.move(to: CGPoint(x: 7.5, y: 4))
                path.addLine(to: CGPoint(x: 7.5, y: 7))
                path.move(to: CGPoint(x: 3, y: 10))
                path.addLine(to: CGPoint(x: 3, y: 7))
                path.addLine(to: CGPoint(x: 12, y: 7))
                path.addLine(to: CGPoint(x: 12, y: 10))
            }.stroke(lineWidth: 1.15).frame(width: 15, height: 15)
        case .custom: Image(systemName: "arrow.up.circle")
        case .optimize: Image(systemName: "sparkles")
        case .markdown:
            HStack(spacing: 0) {
                Text("M").font(.system(size: 8, weight: .heavy))
                Image(systemName: "arrow.down").font(.system(size: 7, weight: .bold))
            }
            .frame(width: 18, height: 12)
            .overlay(RoundedRectangle(cornerRadius: 2).stroke(lineWidth: 1))
        }
    }
}

struct PromptRulesEditor: View {
    private typealias Page = PromptInstructions.Page
    @ObservedObject var owner: PromptController
    @Environment(\.dismiss) private var dismiss
    @State private var rules: PromptInstructions
    @State private var page = Page.general
    @State private var error = ""

    init(owner: PromptController) {
        self.owner = owner
        _rules = State(initialValue: owner.document.instructions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("系统提示词设置").font(.headline)
            PromptRuleTabs(page: $page, rules: rules, saved: owner.document.instructions)
            // Keep each native editor alive so tabs retain their selection and scroll position.
            ZStack {
                ForEach(Page.allCases, id: \.self) { tab in
                    TextEditor(text: $rules[dynamicMember: tab.key])
                        .font(.body).lineSpacing(3).scrollContentBackground(.hidden)
                        .accessibilityLabel(tab.rawValue)
                        .opacity(page == tab ? 1 : 0)
                        .disabled(page != tab).allowsHitTesting(page == tab).accessibilityHidden(page != tab)
                }
            }
            .padding(8).background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.55)))
            HStack {
                let value = PromptInstructions()[keyPath: page.key]
                Button("恢复默认") { rules[keyPath: page.key] = value }
                    .disabled(rules[keyPath: page.key] == value)
                if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    var next = owner.document
                    next.instructions = rules
                    do {
                        try owner.commitDocument(next)
                        dismiss()
                    } catch {
                        self.error = "保存失败，\(error.localizedDescription)"
                    }
                }.keyboardShortcut(.defaultAction).disabled(rules == owner.document.instructions)
            }
        }.padding(20).frame(width: 550, height: 480)
    }
}
