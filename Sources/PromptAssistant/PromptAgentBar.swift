import SwiftUI

struct PromptAgentBar: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var agent: PromptAgent
    @State private var expanded = false
    @State private var estimate: PromptContextUsage?

    private struct PreviewKey: Equatable {
        let revision: Int
        let selection: NSRange
        let instruction: String
        let answer: String
        let choice: String?
        let busy: Bool
    }

    private var previewKey: PreviewKey {
        PreviewKey(revision: owner.contextRevision, selection: owner.selection.length > 0 ? owner.selection : .init(),
                   instruction: agent.instruction, answer: agent.note, choice: agent.choice, busy: agent.busy)
    }
    @State private var previewingInput = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if agent.question == nil, !agent.interrupted, (agent.busy || feedback == nil), let started = agent.started {
                HStack {
                    if agent.busy { ProgressView().controlSize(.small) }
                    Button {
                        expanded.toggle()
                    } label: {
                        TimelineView(.periodic(from: .now, by: 1)) { time in
                            let seconds = max(0, Int((agent.ended ?? time.date).timeIntervalSince(started)))
                            let status = agent.busy ? agent.steps.last ?? "正在准备" : agent.message ?? "已完成"
                            Text("\(status) · \(seconds) 秒").lineLimit(1).truncationMode(.middle).monospacedDigit()
                        }
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if agent.busy { Button("取消") { agent.cancel(owner) }.controlSize(.small) }
                }
                if expanded {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(agent.steps.enumerated()), id: \.offset) { _, text in
                                Text(text).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 110).font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, 10).overlay(alignment: .leading) { Rectangle().fill(.tint.opacity(0.3)).frame(width: 2) }
                }
            }
            conversation
            if agent.question == nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) { actions; Spacer(minLength: 4); options(compact: false) }
                    HStack(spacing: 5) { actions; Spacer(minLength: 4); options(compact: true) }
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) { actions }
                        HStack(spacing: 5) { options(compact: true) }
                    }
                }.controlSize(.small).font(.caption)
            }
        }
        .task(id: previewKey) {
            guard !agent.busy else { return }
            if estimate != nil { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            let result = try? await PromptContextUsage.estimate(owner.document, graph: owner.library,
                selection: owner.selection, instruction: agent.instruction, turn: agent.previewTurn(owner))
            if !Task.isCancelled { estimate = result }
        }
        .onChange(of: agent.started) { expanded = false }
        .onChange(of: agent.ended) { expanded = false }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    private var work: PromptTurn.Work? { owner.document.memory.last?.work }

    private var feedback: PromptTurn.Feedback? {
        guard let last = owner.document.memory.last, last.status == .completed,
              let value = last.feedback, !value.dismissed else { return nil }
        return value
    }

    @ViewBuilder private var conversation: some View {
        if work?.needsSelection == true {
            HStack {
                Text("原选区已变化，请重新选择").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { agent.cancel(owner) }.buttonStyle(.borderless)
                Button("使用当前选区") { agent.useSelection(owner) }
                    .disabled(owner.selection.length == 0)
            }.controlSize(.small)
        } else if agent.interrupted {
            HStack {
                Text(work?.changed == true ? "草稿已更新" : "上次请求未完成").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { agent.cancel(owner) }.buttonStyle(.borderless)
                Button(work?.changed == true ? "按新稿继续" : "继续上次请求") { agent.retry(owner) }
                    .promptPanelPrimaryAction()
            }.controlSize(.small)
        } else if let q = agent.question {
            questionView(q)
        } else if !agent.busy {
            if let feedback {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "sparkles").foregroundStyle(.tint)
                    ScrollView {
                        Text(verbatim: feedback.text).lineSpacing(3).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxHeight: 92).fixedSize(horizontal: false, vertical: true)
                    Button {
                        if let i = owner.document.memory.indices.last { owner.document.memory[i].feedback?.dismissed = true }
                    } label: {
                        Image(systemName: "xmark").font(.caption).foregroundStyle(.secondary).frame(width: 16, height: 16)
                    }.buttonStyle(.plain).help("收起回复").accessibilityLabel("收起回复")
                }
                Divider().opacity(0.65)
            }
            instructionField
        }
    }

    private func questionView(_ q: PromptQuestion) -> some View {
        let changed = work?.changed == true
        let hasNote = !agent.note.promptTrimmed.isEmpty
        let confirmTitle = hasNote ? "补充说明" : (changed ? "重新核对" : "确认写入")
        let placeholder = q.confirmation ? "有补充可以直接写在这里" : (q.options.isEmpty ? "输入回答" : "补充细节，或直接写自己的回答")
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.tint)
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        if changed || q.confirmation {
                            Text(changed ? "草稿已更新" : "写入前确认").font(.caption).foregroundStyle(.secondary)
                        }
                        if let context = q.context, !context.isEmpty {
                            Text(verbatim: context).lineSpacing(3).textSelection(.enabled).foregroundStyle(.secondary)
                        }
                        Text(verbatim: q.question).fontWeight(.medium).textSelection(.enabled)
                        ForEach(q.options, id: \.self) { option in
                            Button { agent.choice = agent.choice == option ? nil : option } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 7) {
                                    Image(systemName: agent.choice == option ? "largecircle.fill.circle" : "circle").foregroundStyle(.tint)
                                    Text(verbatim: option).multilineTextAlignment(.leading)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 7)
                }.frame(maxHeight: 135).fixedSize(horizontal: false, vertical: true)
            }
            Divider().opacity(0.65)
            HStack {
                PromptInputCanvas(value: $agent.noteInput, label: placeholder, owner: owner, lines: 3,
                                  autoFocus: q.options.isEmpty, submit: { agent.respond(owner) })
                    .frame(minWidth: 60, maxWidth: .infinity)
                mentionButtons(agent.noteInput)
                if q.confirmation {
                    Button(confirmTitle) { agent.respond(owner, confirm: true) }
                        .promptPanelPrimaryAction().controlSize(.small)
                }
            }
            HStack {
                Button("取消") { agent.cancel(owner) }.buttonStyle(.borderless)
                ViewThatFits(in: .horizontal) {
                    indicator(compact: false)
                    indicator(compact: true)
                }
                memoryButton
                Spacer()
                if !q.confirmation {
                    Button("继续") { agent.respond(owner) }.promptPanelPrimaryAction().keyboardShortcut(.defaultAction)
                        .disabled(agent.choice == nil && !hasNote)
                }
            }.controlSize(.small)
        }
    }

    private var instructionField: some View {
        HStack {
            if owner.selection.length > 0 {
                Button("选区 ×") { owner.select(.init(location: NSMaxRange(owner.selection), length: 0)) }
                    .buttonStyle(.borderless).font(.caption)
            }
            PromptInputCanvas(value: $agent.instructionInput,
                              label: owner.selection.length == 0 ? "描述需求，或告诉我想怎么改" : "只改选中内容",
                              owner: owner, lines: 4, submit: {
                if !agent.instruction.promptTrimmed.isEmpty { agent.start(.custom, owner: owner) }
            }).frame(minWidth: 60, maxWidth: .infinity)
            mentionButtons(agent.instructionInput)
            Button { agent.start(.custom, owner: owner) } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 23)).foregroundStyle(.tint)
            }.buttonStyle(.plain).disabled(agent.instruction.promptTrimmed.isEmpty)
                .help(PromptPreset.custom.title).accessibilityLabel(PromptPreset.custom.title)
        }
    }

    @ViewBuilder private func mentionButtons(_ value: PromptMessageInput) -> some View {
        if !value.references.isEmpty {
            Button { previewingInput = true } label: {
                Image(systemName: "doc.text.magnifyingglass").frame(width: 19, height: 22)
            }.buttonStyle(.plain).foregroundStyle(.secondary)
                .help("查看发送内容").accessibilityLabel("查看发送内容")
                .popover(isPresented: $previewingInput) {
                    PromptInputPreview(title: "将发送的指令",
                                       text: agent.question == nil ? agent.instruction : agent.answerText)
                }
        }
        Button { agent.inputView?.openPicker() } label: {
            Image(systemName: "at").font(.system(size: 15, weight: .medium)).frame(width: 21, height: 22)
        }.buttonStyle(.plain).foregroundStyle(.secondary)
            .help("引用提示词").accessibilityLabel("引用提示词")
    }

    @ViewBuilder private var actions: some View {
        ForEach(PromptPreset.buttons) { preset in
            Button(preset.title) { agent.start(preset, owner: owner) }
                .buttonStyle(PromptActionStyle())
                .disabled(agent.active || (owner.composition.raw.promptTrimmed.isEmpty &&
                    (agent.instruction.promptTrimmed.isEmpty || preset.formattingOnly)))
        }
        PromptGoalButton(owner: owner).disabled(agent.active)
    }

    private func indicator(compact: Bool) -> some View {
        PromptContextIndicator(owner: owner, agent: agent, preview: estimate, compact: compact)
    }

    @ViewBuilder private func options(compact: Bool) -> some View {
        if let connection = owner.document.connection, let model = connection.model {
            Menu {
                ForEach(connection.models) { option in
                    Button {
                        update { $0.selected = option.id }
                    } label: {
                        if option.id == model.id { Label(option.title, systemImage: "checkmark") }
                        else { Text(option.title) }
                    }
                }
            } label: {
                Text(model.title).lineLimit(1).truncationMode(.middle)
            }.menuStyle(.borderlessButton).frame(maxWidth: 128).fixedSize()
                .disabled(agent.active).help(connection.name + " · " + model.id)
            if let effort = model.selectedEffort {
                Menu {
                    ForEach(model.capabilities.efforts) { value in
                        Button(value.title) {
                            update { c in
                                if let i = c.models.firstIndex(where: { $0.id == c.selected }) { c.models[i].effort = value }
                            }
                        }
                    }
                } label: { Text("思考 · " + effort.title) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(agent.active)
            }
        }
        indicator(compact: compact)
        memoryButton
        Button { owner.present(.usage) } label: { Image(systemName: "chart.bar") }
            .buttonStyle(.borderless).help("用量统计")
    }

    private var memoryButton: some View {
        Button { owner.present(.memory) } label: {
            HStack(spacing: 3) {
                Image(systemName: "clock.arrow.circlepath")
                Text("\(owner.document.effectiveMemory.count)")
            }
        }.buttonStyle(.borderless).fixedSize().help("本稿记忆").accessibilityLabel("本稿记忆")
    }

    private func update(_ change: (inout PromptConnection) -> Void) {
        guard !agent.active, let i = owner.document.connections.firstIndex(where: { $0.id == owner.document.selectedConnection }) else { return }
        change(&owner.document.connections[i])
    }
}
