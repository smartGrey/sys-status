import SwiftUI

struct PromptMemoryPanel: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var agent: PromptAgent
    @State private var removing: UUID?
    @State private var expanded: Set<UUID>

    init(owner: PromptController, agent: PromptAgent) {
        self.owner = owner
        self.agent = agent
        let latest = owner.document.memory.last { $0.hasDialogue }
        _expanded = State(initialValue: latest.map { [$0.id] } ?? [])
    }

    var body: some View {
        let memory = owner.document.memory
        let size = owner.memoryPanelSize
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("本稿记忆").font(.system(size: 15, weight: .semibold))
                Text("\(owner.document.effectiveMemory.count) 轮有效")
                    .font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
                    .help("直接发送和优化提示词时会参考有效记忆")
                Spacer()
                Button("完成") { owner.dialog = nil }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20).frame(height: 56)
            Divider()
            if memory.isEmpty {
                ContentUnavailableView("暂无记忆", systemImage: "clock.arrow.circlepath", description: Text("指令和助手回复会保留至重置草稿"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(memory.reversed()) { turn in
                            PromptMemoryRow(turn: turn, first: turn.id == memory.last?.id, last: turn.id == memory.first?.id,
                                            copied: owner.copied == turn.id, canRemove: !agent.active,
                                            expanded: $expanded, removing: $removing) {
                                owner.write(turn.copyText, id: turn.id, to: .general)
                            } remove: {
                                guard !agent.active else { return }
                                owner.document.memory.removeAll { $0.id == turn.id }
                                removing = nil
                            }
                        }
                    }.padding(.horizontal, 20).padding(.vertical, 5)
                }
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

private struct PromptMemoryRow: View {
    let turn: PromptTurn
    let first, last, copied, canRemove: Bool
    @Binding var expanded: Set<UUID>
    @Binding var removing: UUID?
    let copy: () -> Void
    let remove: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var symbol: String {
        switch turn.title {
        case PromptPreset.optimize.title: "sparkles"
        case PromptPreset.markdown.title: "text.badge.checkmark"
        default: "arrow.up.circle"
        }
    }

    private var badge: (text: String, symbol: String)? {
        switch turn.status {
        case .completed:
            if turn.feedback?.replyOnly == true { return ("仅回复", "text.bubble") }
            return turn.isEffective ? nil : ("仅操作", "doc.plaintext")
        case .undone: return ("已撤回", "arrow.uturn.backward")
        case .cancelled: return ("已取消", "nosign")
        case .failed: return ("失败", "exclamationmark.circle")
        case .running: return (turn.work?.question != nil ? "待回答" : "进行中", "clock")
        }
    }

    var body: some View {
        let open = expanded.contains(turn.id)
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 15)).frame(width: 22, height: 22)
                .foregroundStyle(turn.isEffective ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 9) {
                    Text(turn.title).fontWeight(.medium)
                    if let badge {
                        HStack(spacing: 4) {
                            Image(systemName: badge.symbol).imageScale(.small)
                            Text(badge.text)
                        }
                        .foregroundStyle(turn.status == .failed ? Color.red : Color.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                        .help(turn.status == .running ? "本轮尚未结束" : (turn.isEffective ? "仅交流，未修改草稿" : "仅供查阅，不会发给 AI"))
                    }
                    if turn.hasDialogue {
                        Button {
                            if open { expanded.remove(turn.id) } else { expanded.insert(turn.id) }
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(turn.messageCount) 条消息")
                                Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .medium))
                            }
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).help(open ? "收起交流" : "展开交流")
                    }
                    Spacer(minLength: 0)
                    actions
                }
                .font(.system(size: 12)).foregroundStyle(.secondary).frame(height: 22)
                if turn.hasInstruction {
                    Text(verbatim: turn.instruction).font(.system(size: 14)).lineSpacing(4)
                        .foregroundStyle(turn.isEffective ? Color.primary : Color.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if open {
                    ForEach(turn.answers.indices, id: \.self) { index in
                        let answer = turn.answers[index]
                        exchange(answer.question, answer: answer.displayText, options: answer.options)
                    }
                    if let question = turn.work?.question {
                        exchange(question.displayText, options: question.options)
                    }
                    if let feedback = turn.feedback {
                        exchange(feedback.text)
                    }
                }
            }
        }
        .padding(.vertical, 10)
        .background(alignment: .leading) {
            VStack(spacing: 0) {
                Rectangle().fill(.separator).frame(height: 9).opacity(first ? 0 : 0.65)
                Color.clear.frame(height: 24)
                Rectangle().fill(.separator).opacity(last ? 0 : 0.65)
            }.frame(width: 1).padding(.leading, 10).allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private func exchange(_ text: String, answer: String? = nil, options: [String]? = nil) -> some View {
        var item = AttributedString("助手  ")
        item.foregroundColor = turn.isEffective || turn.status == .running ? .accentColor : .secondary
        var question = AttributedString(text)
        question.foregroundColor = .secondary
        item += question
        if let options, !options.isEmpty {
            var choices = AttributedString("\n" + options.joined(separator: "  /  "))
            choices.foregroundColor = .secondary
            item += choices
        }
        if let answer {
            var name = AttributedString("\n我  ")
            name.foregroundColor = .secondary
            item += name
            var reply = AttributedString(answer)
            reply.foregroundColor = turn.isEffective || turn.status == .running ? .primary : .secondary
            item += reply
        }
        return Text(item).font(.system(size: 13)).lineSpacing(5)
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 12)
            .overlay(alignment: .leading) { Rectangle().fill(.tint.opacity(0.3)).frame(width: 2) }
            .padding(.top, 5)
    }

    @ViewBuilder private var actions: some View {
        if removing == turn.id {
            HStack(spacing: 10) {
                Button("取消") { removing = nil }
                Button("确认移除", role: .destructive, action: remove).disabled(!canRemove)
            }.buttonStyle(.borderless).controlSize(.small)
        } else {
            HStack(spacing: 4) {
                if turn.hasContent {
                    Button(action: copy) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 21, height: 21)
                    }.help(copied ? "已复制" : "复制本轮").accessibilityLabel("复制本轮")
                }
                Button { removing = turn.id } label: {
                    Image(systemName: "trash").frame(width: 21, height: 21)
                }.help("移除本轮").accessibilityLabel("移除本轮").disabled(!canRemove)
            }
            .buttonStyle(.borderless).focused($focused)
            .opacity(hovering || copied || focused ? 1 : 0)
        }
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
        .focusable().focusEffectDisabled().focused($focused)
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
    typealias Page = PromptInstructions.Page
    @Binding var rules: PromptInstructions
    @Binding var page: Page
    let saved: PromptInstructions

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            PromptRuleTabs(page: $page, rules: rules, saved: saved)
            // Keep each native editor alive so tabs retain their selection and scroll position.
            ZStack {
                ForEach(Page.allCases, id: \.self) { tab in
                    PromptInputCanvas(value: Binding(
                        get: { PromptMessageInput(display: rules[keyPath: tab.key]) },
                        set: { rules[keyPath: tab.key] = $0.expanded }
                    ), label: tab.rawValue)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(page == tab ? 1 : 0)
                        .disabled(page != tab).allowsHitTesting(page == tab).accessibilityHidden(page != tab)
                }
            }
            .padding(8).background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.55)))
        }.padding(16)
    }
}
