import Foundation

struct PromptQuestion: Codable, Sendable, Equatable {
    var question: String
    var options: [String]
    var context: String?
    var confirmation = false

    var displayText: String {
        [context, question].compactMap { $0 }.joined(separator: "\n")
    }
}

struct PromptTurn: Identifiable, Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case running, completed, undone, cancelled, failed
    }

    struct Answer: Codable, Equatable, Sendable {
        enum Action: String, Codable, Sendable {
            case approved, supplement, recheck
            // Decode existing transcripts only. They never authorize another write.
            case legacySkip = "skip", legacyFinish = "finish"
        }
        var question: String
        var text: String
        var action: Action?
        var options: [String]?

        var displayText: String {
            switch action {
            case .legacySkip: "当时未提供具体值"
            case .legacyFinish: text.isEmpty ? "当时要求直接成稿" : text
            case .approved: "确认写入"
            case .recheck: "按新稿重新核对"
            default: text
            }
        }

        func context(current: Bool) -> String {
            var answer = text
            // Earlier versions appended one-shot controls to free-form answers.
            if action == nil {
                let finish = "\n直接成稿，不再提问，缺少的必要信息留为填空。"
                if answer.hasSuffix(finish) { answer.removeLast(finish.count) }
                if answer == "这项留空，在成稿中设为填空，不要重复提问。" { answer = "" }
            }
            if current, action != nil { answer = displayText }
            if !current, action == .approved { answer = "当时确认了以上内容" }
            if !current, answer.isEmpty { answer = "当时未提供具体值" }
            let choices = options.map { "\n当时选项\n" + $0.joined(separator: "\n") } ?? ""
            return "助手\n\(question)\(choices)\n用户\n\(answer)"
        }
    }

    // Persist the work the user sees. Provider messages, tool IDs, reasoning and
    // request objects are valid only within one network exchange.
    struct Work: Codable, Equatable, Sendable {
        var selection: NSRange?
        var needsSelection = false
        var changed = false
        var question: PromptQuestion?
        var mode: PromptRequestMode = .normal
    }

    struct Feedback: Codable, Equatable, Sendable {
        var text: String
        var replyOnly: Bool
        var dismissed = false
    }

    var id = UUID()
    var operation: String
    var instruction: String
    var answers: [Answer] = []
    var status: Status = .completed
    var work: Work?
    var feedback: Feedback?

    var title: String { operation == "自由指令" ? PromptPreset.custom.title : operation }
    var hasInstruction: Bool { instruction.contains { !$0.isWhitespace } }
    var hasContent: Bool { !answers.isEmpty || hasInstruction || feedback != nil || work?.question != nil }
    var isEffective: Bool { status == .completed && (hasInstruction || !answers.isEmpty || feedback?.replyOnly == true) }
    var hasDialogue: Bool { !answers.isEmpty || work?.question != nil || feedback != nil }
    var messageCount: Int {
        (hasInstruction ? 1 : 0) + 2 * answers.count + (work?.question == nil ? 0 : 1) + (feedback == nil ? 0 : 1)
    }
    var copyText: String {
        var lines = hasInstruction ? [instruction] : []
        lines += answers.map { ([$0.question] + ($0.options ?? []) + [$0.displayText]).joined(separator: "\n") }
        if let question = work?.question { lines += [question.displayText] + question.options }
        if let feedback { lines.append(feedback.text) }
        return lines.joined(separator: "\n\n")
    }

    var summary: String {
        var lines = [title + "　用户\n" + instruction]
        lines += answers.map { $0.context(current: false) }
        if let feedback { lines.append("助手\n" + feedback.text) }
        return lines.joined(separator: "\n")
    }
}

extension PromptTurn {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        operation = try fields.decode(String.self, forKey: .operation)
        instruction = try fields.decode(String.self, forKey: .instruction)
        answers = try fields.decode([Answer].self, forKey: .answers)
        status = try fields.decodeIfPresent(Status.self, forKey: .status) ?? .completed
        work = try fields.decodeIfPresent(Work.self, forKey: .work)
        feedback = try fields.decodeIfPresent(Feedback.self, forKey: .feedback)
    }
}

enum PromptRequestMode: String, Codable, Sendable {
    case normal, review, direct
}
