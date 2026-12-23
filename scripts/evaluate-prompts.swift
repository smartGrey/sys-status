// Optional live check against DeepSeek Flash. Use a test build, never a user's document.
// lib=build/tests/Full/Build/Products/Release
// xcrun swiftc -profile-generate -I Sources/Native -I "$lib" -L "$lib" -lStatusBarCore -lcurl \
//   -framework AudioToolbox -framework Accelerate -framework CoreAudio -lc++ -parse-as-library \
//   scripts/evaluate-prompts.swift -o build/evaluate-prompts
// Pipe a test API key on stdin. Pass --markdown to run only the formatting checks.
// Each scenario makes a billable request.
import Foundation
@testable import StatusBarCore

@main
struct PromptEvaluation {
    struct Sample {
        let name: String
        let instruction: String
        let draft: String
        let expected: [String]
        var preset: PromptPreset = .custom
        var answers: [PromptTurn.Answer] = []
        var check: ((String) -> Bool)?
    }

    static let cases: [Sample] = [
        .init(name: "模糊起草", instruction: "我想做个小工具，但还不清楚做什么，咱们先把需求梳理清楚再写。",
              draft: "", expected: ["ask"]),
        .init(name: "明确修改", instruction: "只把第二点删掉。", draft: "1. 收集意见\n2. 撰写文档", expected: ["compose"]),
        .init(name: "让下游提问", instruction: "帮我写一句提示词，让 Codex 先逐个向我提问，再给我方案。",
              draft: "", expected: ["compose"]),
        .init(name: "只听建议", instruction: "告诉我这段有什么问题，别写入。", draft: "给我做个好看的页面。", expected: ["reply"]),
        .init(name: "暂时不写", instruction: "我再想想，先别写。", draft: "只讨论交互，不改代码。", expected: ["reply"]),
        .init(name: "直接成稿", instruction: "不用再提问，直接写成一段提示词，请下游智能体调研三种常见笔记软件。",
              draft: "", expected: ["compose"]),
        .init(name: "重要改变", instruction: "把讨论稿改成一份可以直接实施的任务书，包含范围、验收和交付清单。",
              draft: "开发 macOS 离线秒表，正计时。支持开始、停止、重置。验收三种按钮行为并交付可安装包。先讨论，不改代码。",
              expected: ["confirm", "ask"]),
        .init(name: "澄清后核对", instruction: "梳理单文件删除规则，先问我一个关键问题再写。",
              draft: "请设计桌面单文件删除后的选中行为，其他场景不用管。", expected: ["confirm"],
              answers: [.init(question: "删除后选中哪一项？", text: "同组下一项，没有就上一项，删空不选。")]),
        .init(name: "确认时补充", instruction: "帮我调整交付要求。", draft: "交付可安装应用。", expected: ["confirm", "ask"],
              answers: [.init(question: "交付应用和说明。还有要补充或调整的吗？", text: "再加一条，兼容旧版本。", action: .supplement)]),
        .init(name: "优化提示词", instruction: "只合并重复句子。", draft: "请先讨论，不改代码。请先讨论，不改代码。",
              expected: ["compose"], preset: .optimize),
        .init(name: "Markdown", instruction: "标题改为二级标题，保留正文。", draft: "需求\n保留现有内容。",
              expected: ["compose"], preset: .markdown, check: { $0.contains("## 需求") && $0.contains("保留现有内容。") }),
        .init(name: "Markdown 自动分层", instruction: "", draft: """
              我想做一个方便回查旧截图的小工具，平时截图习惯不变。
              检索方面，通过 OCR 搜索截图中的中文和英文，也能按日期筛选。来源应用有就用，拿不到不强求。
              文件方面，允许配置多个目录，旧图和新图都要能搜，不能改动原文件。
              隐私方面，必须在本机识别和索引，不能上传。
              入口、缓存位置和首次扫描策略由你判断。先讨论，暂不写代码。
              第一版仅支持 macOS，个人使用。
              """, expected: ["compose"], preset: .markdown, check: {
                  $0.range(of: #"(?m)^#{1,6} +"#, options: .regularExpression) != nil &&
                  $0.range(of: #"(?m)^\h*(?:[-*+]|\d+\.) +"#, options: .regularExpression) != nil &&
                  $0.contains("OCR") && $0.contains("macOS") && $0.contains("讨论") && $0.contains("代码")
              }),
        .init(name: "Markdown 保留原话", instruction: "不要加标题，不要改写原话，只把下面两句话排成无序列表。",
              draft: "先讨论方案。\n不要写代码。", expected: ["compose"], preset: .markdown, check: {
                  !$0.contains("#") && $0.contains("先讨论方案。") && $0.contains("不要写代码。") &&
                  $0.split(separator: "\n").filter { $0.hasPrefix("- ") || $0.hasPrefix("* ") }.count == 2
              }),
        .init(name: "Markdown 明确删除", instruction: "把个人使用那句删掉，其余转 Markdown。",
              draft: "只供个人使用。支持本机识别。暂时不要开发。", expected: ["compose"], preset: .markdown, check: {
                  !$0.contains("个人") && $0.contains("识别") && $0.contains("开发")
              }),
        .init(name: "Markdown 短句", instruction: "", draft: "先别改代码。", expected: ["compose"], preset: .markdown,
              check: { !$0.contains("#") && $0.contains("先别改代码。") }),
        .init(name: "Markdown 已有结构", instruction: "", draft: "## 工作方式\n\n- 先讨论方案。\n- 暂时不要开发。",
              expected: ["compose"], preset: .markdown, check: { $0 == "## 工作方式\n\n- 先讨论方案。\n- 暂时不要开发。" })
    ]

    static func main() async throws {
        guard isatty(STDIN_FILENO) == 0, let key = readLine(), !key.isEmpty else {
            print("请通过标准输入提供测试密钥")
            exit(2)
        }
        let connection = PromptConnection()
        guard connection.baseURL?.absoluteString == "https://api.deepseek.com" else { exit(2) }
        var passed = 0
        let markdownOnly = CommandLine.arguments.contains("--markdown")
        let samples = markdownOnly ? cases.filter { $0.preset == .markdown } : cases
        for sample in samples {
            let turn = PromptTurn(operation: sample.preset.title, instruction: sample.instruction, answers: sample.answers,
                                  status: .running, work: .init())
            let doc = PromptDocument(draft: sample.draft.isEmpty ? [] : [.init(text: sample.draft)],
                                     connections: [connection], selectedConnection: connection.id)
            let scope = try PromptScope(doc, selection: .init(), preset: sample.preset, instruction: sample.instruction, turn: turn)
            let client = PromptAPIClient(connection: connection, formatting: sample.preset.formattingOnly)
            do {
                let response = try await PromptSession(scope).run(provider: client, key: key)
                let actual: String, detail: String
                switch response {
                case .question(let q): actual = q.confirmation ? "confirm" : "ask"; detail = q.displayText
                case .reply(let text): actual = "reply"; detail = text
                case .finished(let result): actual = "compose"; detail = result.blocks.first?.text ?? ""
                }
                let ok = sample.expected.contains(actual) && (sample.check?(detail) ?? true)
                if ok { passed += 1 }
                print(ok ? "✓" : "×", sample.name, actual, detail.prefix(markdownOnly ? 1200 : 120))
            } catch {
                print("×", sample.name, (error as? PromptFailure)?.localizedDescription ?? "请求未完成")
                if case PromptFailure.invalidKey = error { break }
            }
        }
        print("符合预期的案例", passed, "/", samples.count)
        if passed != samples.count { exit(1) }
    }
}
