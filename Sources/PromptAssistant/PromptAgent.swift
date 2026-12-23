import SwiftUI

@MainActor
final class PromptAgent: ObservableObject {
    weak var inputView: PromptInputView?
    @Published var instructionInput = PromptMessageInput()
    @Published var noteInput = PromptMessageInput()

    var instruction: String {
        get { instructionInput.expanded }
        set { instructionInput = PromptMessageInput(display: newValue) }
    }
    var note: String {
        get { noteInput.expanded }
        set { noteInput = PromptMessageInput(display: newValue) }
    }
    @Published var question: PromptQuestion?
    @Published var choice: String?
    @Published var busy = false
    @Published var message: String?
    @Published var steps: [String] = []
    @Published var started: Date?
    @Published var ended: Date?
    @Published private(set) var interrupted = false
    @Published private(set) var requestUsage: PromptContextUsage?
    @Published private(set) var pendingDigest: PromptDigest?
    private var run: Task<Void, Never>?
    private var requestID: UUID?
    private var turnID: UUID?
    var active: Bool { busy || question != nil || interrupted }

    typealias Execute = @Sendable (PromptSession, PromptAPIClient) async throws -> PromptSession.Response
    private let execute: Execute

    init(execute: @escaping Execute = { session, client in
        let key = try await Task.detached { try client.connection.credentials.read() }.value
        try Task.checkCancellation()
        return try await session.run(provider: client, key: key)
    }) {
        self.execute = execute
    }

    func restore(_ owner: PromptController) {
        guard let turn = owner.document.memory.last, turn.status == .running, let work = turn.work else { return }
        turnID = turn.id
        question = work.question
        interrupted = question == nil
        if let selection = work.selection, !work.needsSelection {
            let layout = owner.composition
            if selection.length > 0, selection == layout.normalized(selection),
               layout.rawRange(layout.displayRange(selection)) == selection {
                owner.select(selection)
            } else {
                draftChanged(owner, textChanged: true)
            }
        }
    }

    func start(_ preset: PromptPreset, owner: PromptController) {
        guard !active, owner.document.connection != nil, owner.textView?.hasMarkedText() != true,
              inputView?.hasMarkedText() != true else { return }
        let work = PromptTurn.Work(selection: owner.selection.length > 0 ? owner.selection : nil)
        let turn = PromptTurn(operation: preset.title, instruction: instruction, status: .running, work: work)
        submit(turn, to: owner, starting: true)
    }

    private func receive(_ event: PromptEvent, request: UUID) {
        guard requestID == request else { return }
        switch event {
        case .stage(let text), .summary(let text):
            if steps.last != text { steps.append(text) }
        case .context(let usage): requestUsage = usage
        case .digest(let digest): pendingDigest = digest
        case .usage: break
        }
    }

    func draftChanged(_ owner: PromptController, textChanged: Bool) {
        guard let turnID, let i = owner.document.memory.lastIndex(where: { $0.id == turnID }),
              var work = owner.document.memory[i].work else { clear(); return }
        if busy {
            stopRequest()
            interrupted = true
        }
        work.changed = true
        if work.mode == .direct { work.mode = .review }
        if textChanged && work.selection != nil { work.needsSelection = true }
        if work != owner.document.memory[i].work { owner.document.memory[i].work = work }
    }

    // A replacement range must be chosen explicitly after the original text changed.
    func useSelection(_ owner: PromptController) {
        guard owner.selection.length > 0, let turnID,
              let i = owner.document.memory.lastIndex(where: { $0.id == turnID }),
              var work = owner.document.memory[i].work, work.needsSelection else { return }
        work.selection = owner.selection
        work.needsSelection = false
        owner.document.memory[i].work = work
    }

    func retry(_ owner: PromptController) {
        guard interrupted, let turn = owner.document.memory.last, turn.id == turnID else { return }
        submit(turn, to: owner)
    }

    var answerText: String {
        [choice, note.promptTrimmed].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func respond(_ owner: PromptController, confirm: Bool = false) {
        guard inputView?.hasMarkedText() != true else { return }
        if let turn = answer(owner, confirm: confirm) { submit(turn, to: owner) }
    }

    func previewTurn(_ owner: PromptController) -> PromptTurn? {
        if interrupted { return owner.document.memory.last }
        return answer(owner, confirm: true, preview: true)
    }

    private func answer(_ owner: PromptController, confirm: Bool,
                        preview: Bool = false) -> PromptTurn? {
        let value = answerText
        guard let question, !busy, var turn = owner.document.memory.last, turn.id == turnID,
              var work = turn.work else { return nil }
        let action: PromptTurn.Answer.Action?
        if question.confirmation {
            if !value.isEmpty {
                action = .supplement
                work.mode = work.changed ? .review : .normal
            } else {
                guard confirm else { return nil }
                action = work.changed ? .recheck : .approved
                work.mode = work.changed ? .review : .direct
            }
        } else {
            guard preview || !value.isEmpty else { return nil }
            action = nil
            work.mode = .normal
        }
        turn.answers.append(.init(question: question.displayText, text: value,
                                  action: action, options: question.options.isEmpty ? nil : question.options))
        work.question = nil
        turn.work = work
        return turn
    }

    func cancel(_ owner: PromptController) {
        let id = turnID
        clear()
        if let id { owner.document.setTurnStatus(.cancelled, for: id) }
    }

    private func stopRequest() {
        requestID = nil
        run?.cancel()
        run = nil
        requestUsage = nil
        pendingDigest = nil
        busy = false
    }

    func clear() {
        stopRequest()
        turnID = nil
        interrupted = false
        question = nil
        choice = nil
        note = ""
        message = nil
        started = nil
        ended = nil
        steps = []
    }

    private func client(for owner: PromptController, connection: PromptConnection, request: UUID,
                        turn: UUID, formatting: Bool = false) -> PromptAPIClient {
        let store = owner.usage, draft = owner.document.draftID
        return PromptAPIClient(connection: connection, formatting: formatting) { [weak self] event in
            if case .usage(let usage) = event {
                await store.record(usage, connection: connection, draft: draft, turn: turn)
            } else { await self?.receive(event, request: request) }
        }
    }

    typealias Summarize = @Sendable (PromptCompaction, PromptAPIClient) async throws -> PromptDigest

    func compact(_ owner: PromptController, using summarize: @escaping Summarize = { job, client in
        let key = try await Task.detached { try client.connection.credentials.read() }.value
        return try await job.run(provider: client, key: key)
    }) {
        guard !active, let connection = owner.document.connection, owner.document.canCompact else { return }
        clear()
        owner.issue = nil
        let doc = owner.document, request = UUID()
        requestID = request
        started = Date()
        busy = true
        steps = ["正在压缩上下文"]
        let client = client(for: owner, connection: connection, request: request, turn: request)
        run = Task { [weak self, weak owner] in
            do {
                let job = await Task.detached { PromptCompaction(doc) }.value
                try Task.checkCancellation()
                guard let job else { throw PromptFailure.tooLarge }
                let digest = try await summarize(job, client)
                try Task.checkCancellation()
                guard let self, let owner, requestID == request else { return }
                guard owner.document.draftID == doc.draftID, digest.matches(owner.document.effectiveMemory)
                else { throw PromptFailure.stale }
                owner.document.digest = digest
                message = "已压缩前 \(digest.count) 轮对话"
                ended = Date()
                requestID = nil
                busy = false
                run = nil
            } catch {
                guard !Task.isCancelled, let self, self.requestID == request else { return }
                self.clear()
                switch error as? PromptFailure {
                case .tooLarge: owner?.issue = "早期对话超出模型容量，请换用更大上下文的模型"
                case .invalidReply, .truncated, nil: owner?.issue = "未能生成有效摘要，已保留原有记忆"
                default: owner?.issue = error.localizedDescription
                }
            }
        }
    }

    private func submit(_ turn: PromptTurn, to owner: PromptController, starting: Bool = false) {
        guard let work = turn.work, let connection = owner.document.connection,
              !work.needsSelection, owner.textView?.hasMarkedText() != true,
              let preset = ([PromptPreset.custom] + PromptPreset.buttons).first(where: { $0.title == turn.title })
        else { return }
        let scope: PromptScope
        do {
            scope = try PromptScope(owner.document, selection: work.selection ?? .init(),
                                    preset: preset, instruction: turn.instruction, turn: turn)
        } catch {
            owner.issue = work.selection == nil ? "请先写下需求或输入编辑指令" : "请重新选择要修改的内容"
            return
        }
        if starting {
            clear()
            owner.document.memory.append(turn)
            instruction = ""
        } else {
            guard let i = owner.document.memory.lastIndex(where: { $0.id == turn.id }) else { return }
            owner.document.memory[i] = turn
        }
        let id = turn.id, request = UUID(), draft = owner.document.draftID
        turnID = id
        requestID = request
        started = Date()
        ended = nil
        let client = client(for: owner, connection: connection, request: request, turn: id, formatting: preset.formattingOnly)
        steps = preset.formattingOnly ? [] : ["本稿已有 \(scope.doc.effectiveMemory.count) 轮要求"]
        owner.issue = nil
        message = nil
        busy = true
        interrupted = false
        question = nil
        choice = nil
        note = ""
        let execute = execute
        let expected = owner.revision
        run = Task { [weak self, weak owner] in
            do {
                let preparation = Task.detached(priority: .userInitiated) {
                    try PromptSession(scope, report: client.report)
                }
                let session = try await withTaskCancellationHandler(operation: { try await preparation.value },
                                                                    onCancel: { preparation.cancel() })
                try Task.checkCancellation()
                let result = try await execute(session, client)
                try Task.checkCancellation()
                guard let self, let owner, requestID == request, owner.document.draftID == draft,
                      let index = owner.document.memory.lastIndex(where: { $0.id == id }) else { return }
                guard owner.revision == expected, owner.textView?.hasMarkedText() != true else {
                    self.draftChanged(owner, textChanged: true)
                    return
                }
                if let pendingDigest, pendingDigest.matches(owner.document.effectiveMemory) {
                    owner.document.digest = pendingDigest
                }
                self.pendingDigest = nil
                self.requestUsage = nil
                self.busy = false
                self.requestID = nil
                self.run = nil
                self.ended = Date()
                switch result {
                case .question(let question):
                    var pending = work
                    pending.question = question
                    pending.changed = false
                    pending.mode = .normal
                    owner.document.memory[index].work = pending
                    self.question = question
                case .reply(let text):
                    self.turnID = nil
                    var next = owner.document
                    next.memory[index].feedback = .init(text: text, replyOnly: true)
                    next.setTurnStatus(.completed, for: id)
                    owner.document = next
                case .finished(let result):
                    self.turnID = nil
                    guard owner.applyAgentResult(result, turnID: id) else {
                        self.message = "原稿已合适，无需修改"
                        return
                    }
                    if !owner.find.focused, let view = owner.textView, let window = view.window, window.isKeyWindow {
                        window.makeFirstResponder(view)
                    }
                }
            } catch {
                guard !Task.isCancelled, let self, self.requestID == request else { return }
                self.clear()
                owner?.document.setTurnStatus(.failed, for: id)
                owner?.issue = (error as? PromptFailure)?.localizedDescription ?? PromptFailure.invalidReply.localizedDescription
            }
        }
    }
}

extension PromptController {
    @discardableResult
    func applyAgentResult(_ result: PromptResult, turnID: UUID) -> Bool {
        guard result.blocks != document.draft else {
            document.setTurnStatus(.completed, for: turnID)
            return false
        }
        change(.ai(turnID)) {
            if let note = result.note, !note.isEmpty, let i = $0.memory.lastIndex(where: { $0.id == turnID }) {
                $0.memory[i].feedback = .init(text: note, replyOnly: false)
            }
            $0.setTurnStatus(.completed, for: turnID)
            $0.draft = result.blocks
        }
        showMarks = true
        let shape = composition
        let target = shape.spans.lazy.compactMap { span in
            shape.blocks[span.index].marks?.first.map { span.range.location + $0.range.location }
        }.first ?? shape.length
        select(.init(location: target, length: 0), revealChange: true)
        return true
    }
}
