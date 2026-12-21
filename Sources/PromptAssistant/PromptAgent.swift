import SwiftUI

@MainActor
final class PromptAgent: ObservableObject {
    @Published var instruction = ""
    @Published var question: PromptQuestion?
    @Published var choice: String?
    @Published var note = ""
    @Published var busy = false
    @Published var message: String?
    @Published var steps: [String] = []
    @Published var started: Date?
    @Published var ended: Date?
    private var session: PromptSession?
    private var run: Task<Void, Never>?
    private var revision = 0
    private var generation = UUID()
    private var client: PromptAPIClient?
    var active: Bool { busy || question != nil }

    func start(_ preset: PromptPreset, owner: PromptController) {
        guard !active, let connection = owner.document.connection, owner.textView?.hasMarkedText() != true else { return }
        do {
            let scope = try PromptScope(owner.document, selection: owner.selection, preset: preset, instruction: instruction)
            cancel()
            let turn = PromptTurn(operation: preset.title, instruction: instruction)
            let draft = owner.document.draftID
            let id = generation
            revision = owner.revision
            started = Date()
            let store = owner.usage
            let report: @Sendable (PromptEvent) async -> Void = { [weak self] event in
                if case .usage(let usage) = event {
                    await store.record(usage, connection: connection, draft: draft, turn: turn.id)
                } else { await self?.receive(event, id: id) }
            }
            client = .init(connection: connection, formatting: preset.formattingOnly, report: report)
            owner.document.memory.append(turn)
            steps = preset.formattingOnly ? [] : ["本稿已有 \(scope.doc.memory.count) 轮要求"]
            advance(owner, scope: scope)
        } catch { owner.issue = "请先写下需求或输入编辑指令" }
    }

    private func receive(_ event: PromptEvent, id: UUID) {
        guard generation == id else { return }
        switch event {
        case .stage(let text), .summary(let text):
            if steps.last != text { steps.append(text) }
        case .usage: break
        }
    }

    func respond(_ owner: PromptController, skip: Bool = false, finish: Bool = false) {
        let value = [choice, note.promptTrimmed].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        guard let question, !busy, skip || finish || !value.isEmpty else { return }
        let answer = skip ? "这项留空，在成稿中设为填空，不要重复提问。" : (finish ? value + "\n直接成稿，不再提问，缺少的必要信息留为填空。" : value)
        session?.answer(answer, finish: finish)
        if let index = owner.document.memory.indices.last {
            owner.document.memory[index].answers.append(.init(question: question.question, text: answer))
        }
        advance(owner)
    }

    func cancel() {
        generation = UUID()
        run?.cancel()
        run = nil
        session = nil
        client = nil
        question = nil
        choice = nil
        note = ""
        message = nil
        busy = false
        started = nil
        ended = nil
        steps = []
    }

    private func advance(_ owner: PromptController, scope: PromptScope? = nil) {
        guard let client else { return }
        owner.issue = nil
        message = nil
        busy = true
        question = nil
        choice = nil
        note = ""
        let id = generation
        let previous = session
        let expected = revision
        run = Task { [weak self, weak owner] in
            do {
                let session: PromptSession
                if let scope {
                    let preparation = Task.detached(priority: .userInitiated) {
                        try PromptSession(scope, report: client.report)
                    }
                    session = try await withTaskCancellationHandler(operation: { try await preparation.value },
                                                                    onCancel: { preparation.cancel() })
                    if !session.initialMatches.isEmpty {
                        await client.report(.stage("检索到 " + session.initialMatches.joined(separator: "、")))
                    } else if scope.preset.library && !scope.doc.entries.isEmpty {
                        await client.report(.stage("已准备提示词库"))
                    }
                } else if let previous { session = previous }
                else { throw PromptFailure.stale }
                try Task.checkCancellation()
                let key = try await Task.detached { try client.connection.credentials.read() }.value
                try Task.checkCancellation()
                await client.report(.stage("正在请求模型"))
                let result = try await session.run(provider: client, key: key)
                try Task.checkCancellation()
                guard let self, let owner, generation == id else { return }
                guard owner.revision == expected, owner.textView?.hasMarkedText() != true else { throw PromptFailure.stale }
                self.busy = false
                switch result {
                case .question(let question, let next):
                    self.session = next
                    self.question = question
                case .finished(let result):
                    self.session = nil
                    self.client = nil
                    self.instruction = ""
                    self.ended = Date()
                    guard owner.applyAgentResult(result) else {
                        self.message = "原稿已合适，无需修改"
                        return
                    }
                    if let view = owner.textView, let window = view.window, window.isKeyWindow {
                        window.makeFirstResponder(view)
                    }
                }
            } catch {
                guard !Task.isCancelled, let self, self.generation == id else { return }
                self.cancel()
                owner?.issue = (error as? PromptFailure)?.localizedDescription ?? PromptFailure.invalidReply.localizedDescription
            }
        }
    }
}

struct PromptAgentBar: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var agent: PromptAgent
    @State private var expanded = false
    @FocusState private var answering: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if agent.question == nil, let started = agent.started {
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
                    if agent.busy { Button("取消") { agent.cancel() }.controlSize(.small) }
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
            if let q = agent.question {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(q.question).fontWeight(.medium).textSelection(.enabled)
                        ForEach(q.options, id: \.self) { option in
                            Button { agent.choice = agent.choice == option ? nil : option } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 7) {
                                    Image(systemName: agent.choice == option ? "largecircle.fill.circle" : "circle").foregroundStyle(.tint)
                                    Text(option).multilineTextAlignment(.leading)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }.padding(3)
                }.frame(maxHeight: 108).fixedSize(horizontal: false, vertical: true)
                TextField(q.options.isEmpty ? "输入回答" : "补充细节，或直接写自己的回答", text: $agent.note, axis: .vertical)
                    .lineLimit(1...3).textFieldStyle(.roundedBorder)
                    .focused($answering)
                    .onAppear { if q.options.isEmpty { answering = true } }
                    .onSubmit { agent.respond(owner) }
                HStack {
                    Button("取消") { agent.cancel() }.buttonStyle(.borderless)
                    Spacer()
                    Button("这项留空") { agent.respond(owner, skip: true) }
                        .disabled(agent.choice != nil || !agent.note.promptTrimmed.isEmpty)
                    Button("直接成稿") { agent.respond(owner, finish: true) }
                    Button("继续") { agent.respond(owner) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(agent.choice == nil && agent.note.promptTrimmed.isEmpty)
                }.controlSize(.small)
            } else if !agent.busy {
                HStack {
                    if owner.selection.length > 0 {
                        Button("选区 ×") { owner.select(.init(location: NSMaxRange(owner.selection), length: 0)) }
                            .buttonStyle(.borderless).font(.caption)
                    }
                    TextField(owner.selection.length == 0 ? "描述需求，或告诉我想怎么改" : "只改选中内容",
                              text: $agent.instruction, axis: .vertical)
                        .textFieldStyle(.plain).lineLimit(1...4)
                        .onSubmit { if !agent.instruction.promptTrimmed.isEmpty { agent.start(.custom, owner: owner) } }
                    Button { agent.start(.custom, owner: owner) } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 23)).foregroundStyle(.tint)
                    }.buttonStyle(.plain).disabled(agent.instruction.promptTrimmed.isEmpty)
                        .help(PromptPreset.custom.title).accessibilityLabel(PromptPreset.custom.title)
                }
            }
            if agent.question == nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) { actions; Spacer(minLength: 4); options }
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) { actions }
                        HStack(spacing: 5) { options }
                    }
                }.controlSize(.small).font(.caption)
            }
        }
        .onChange(of: agent.started) { expanded = false }
        .onChange(of: agent.ended) { expanded = false }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    @ViewBuilder private var actions: some View {
        ForEach(PromptPreset.buttons) { preset in
            Button(preset.title) { agent.start(preset, owner: owner) }
                .buttonStyle(PromptActionStyle())
                .disabled(agent.active || (owner.document.composition.raw.promptTrimmed.isEmpty &&
                    (agent.instruction.promptTrimmed.isEmpty || preset.formattingOnly)))
        }
        PromptGoalButton(owner: owner).disabled(agent.active)
    }

    @ViewBuilder private var options: some View {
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
                Text(model.title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 112)
            }.menuStyle(.borderlessButton).fixedSize().disabled(agent.active).help(connection.name + " · " + model.id)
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
        Button { owner.present(.memory) } label: {
            HStack(spacing: 3) {
                Image(systemName: "clock.arrow.circlepath")
                Text("\(owner.document.memory.count)")
            }
        }.buttonStyle(.borderless).help("本稿记忆")
        Button { owner.present(.usage) } label: { Image(systemName: "chart.bar") }
            .buttonStyle(.borderless).help("用量统计")
    }

    private func update(_ change: (inout PromptConnection) -> Void) {
        guard !agent.active, let i = owner.document.connections.firstIndex(where: { $0.id == owner.document.selectedConnection }) else { return }
        change(&owner.document.connections[i])
    }
}

extension PromptController {
    @discardableResult
    func applyAgentResult(_ result: PromptResult) -> Bool {
        let shape = PromptComposition(result.blocks)
        let previous = document.values
        let textChanged = shape.raw != document.composition.raw
        guard textChanged || result.values != previous else { return false }
        change(.ai) {
            $0.draft = result.blocks
            if !textChanged {
                for i in $0.draft.indices { $0.draft[i].marks = nil }
            }
            $0.values = result.values
        }
        if textChanged { showMarks = true }
        let changedField = shape.atoms.first { atom in
            guard case .field(let field) = atom.kind else { return false }
            return previous[field.name] != result.values[field.name]
        }
        let target = (textChanged ? result.blocks.first?.marks?.first?.range.location : nil)
            ?? changedField?.raw.location ?? shape.length
        select(.init(location: target, length: 0), revealChange: textChanged)
        return true
    }
}
