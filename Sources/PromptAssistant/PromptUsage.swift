import SwiftUI

struct PromptUsage: Decodable, Equatable, Sendable {
    let input: Int?
    let output: Int?
    let cached: Int?
    private enum Keys: String, CodingKey {
        case prompt_tokens, completion_tokens, prompt_cache_hit_tokens, prompt_cache_miss_tokens, prompt_tokens_details
    }
    private struct Details: Decodable { var cached_tokens: Int? }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        func number(_ key: Keys) -> Int? {
            guard let n = try? c.decode(Int.self, forKey: key), (0...1_000_000_000).contains(n) else { return nil }
            return n
        }
        let nested = try? c.decode(Details.self, forKey: .prompt_tokens_details).cached_tokens
        let hit = number(.prompt_cache_hit_tokens) ?? nested.flatMap { (0...1_000_000_000).contains($0) ? $0 : nil }
        let miss = number(.prompt_cache_miss_tokens)
        let sum = hit.flatMap { h in miss.map { m in h + m } }
        input = number(.prompt_tokens) ?? sum
        output = number(.completion_tokens)
        if let hit, let input, (0...input).contains(hit) { cached = hit }
        else if let miss, let input, miss <= input { cached = input - miss }
        else { cached = nil }
    }
}

struct PromptTotals: Codable, Equatable {
    var requests = 0, measured = 0, cachedRequests = 0
    var input = 0, output = 0, cached = 0, eligible = 0
    var inputSamples = 0, outputSamples = 0
    var miss: Int { eligible - cached }
    var hitRate: Double? { eligible == 0 ? nil : Double(cached) / Double(eligible) }

    mutating func count(_ sample: PromptUsage?) {
        requests += 1
        guard let sample else { return }
        measured += 1
        if let n = sample.input { input += n; inputSamples += 1 }
        if let n = sample.output { output += n; outputSamples += 1 }
        if let n = sample.cached, let total = sample.input {
            eligible += total
            cached += n
            cachedRequests += 1
        }
    }

    mutating func combine(_ v: Self) {
        requests += v.requests
        measured += v.measured
        cachedRequests += v.cachedRequests
        input += v.input
        output += v.output
        cached += v.cached
        eligible += v.eligible
        inputSamples += v.inputSamples
        outputSamples += v.outputSamples
    }
}

@MainActor
final class PromptUsageStore: ObservableObject {
    struct Record: Codable {
        var day: Date
        var draft: UUID?
        var turn: UUID?
        var connection: UUID
        var name: String
        var model: String
        var totals = PromptTotals()
    }
    enum Period: String, CaseIterable { case round = "本轮", draft = "本稿", today = "今日", month = "本月" }
    private let url: URL
    @Published private(set) var records: [Record] = []
    @Published var error: String?
    private var readable = true

    init(url: URL) {
        self.url = url
        do { records = try JSONDecoder().decode([Record].self, from: Data(contentsOf: url)) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile {}
        catch { readable = false; self.error = "历史用量无法读取，已保留原文件" }
    }

    func record(_ usage: PromptUsage?, connection: PromptConnection, draft: UUID?, turn: UUID?, date: Date = Date()) {
        let day = Calendar.current.startOfDay(for: date)
        if let i = records.lastIndex(where: {
            $0.day == day && $0.draft == draft && $0.turn == turn &&
            $0.connection == connection.id && $0.model == connection.selected
        }) {
            records[i].totals.count(usage)
        } else {
            var row = Record(day: day, draft: draft, turn: turn, connection: connection.id, name: connection.name, model: connection.selected)
            row.totals.count(usage)
            records.append(row)
        }
        guard readable else { return }
        do { try AppDataFile.write(records, to: url); error = nil }
        catch { self.error = "用量保存失败，暂时只保留在内存中" }
    }

    func totals(_ period: Period, draft: UUID, connection: UUID?, model: String?, now: Date = Date()) -> PromptTotals {
        let latest = records.last { $0.draft == draft }?.turn
        var result = PromptTotals()
        for row in records where (connection == nil || row.connection == connection) && (model == nil || model == row.model) {
            let include: Bool = switch period {
            case .round: row.draft == draft && row.turn == latest
            case .draft: row.draft == draft
            case .today: Calendar.current.isDate(row.day, inSameDayAs: now)
            case .month: Calendar.current.isDate(row.day, equalTo: now, toGranularity: .month)
            }
            if include { result.combine(row.totals) }
        }
        return result
    }
}

struct PromptUsagePanel: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var store: PromptUsageStore
    @State private var connection: UUID?
    @State private var model: String?

    var body: some View {
        let records = store.records.filter { connection == nil || $0.connection == connection }
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("用量统计").font(.headline)
                Spacer()
                Button("完成") { owner.dialog = nil }.keyboardShortcut(.defaultAction)
            }
            HStack {
                Picker("连接", selection: $connection) {
                    Text("全部连接").tag(nil as UUID?)
                    ForEach(Array(Set(store.records.map(\.connection))).sorted { $0.uuidString < $1.uuidString }, id: \.self) { id in
                        Text(store.records.last(where: { $0.connection == id })?.name ?? "").tag(Optional(id))
                    }
                }.onChange(of: connection) { model = nil }
                Picker("模型", selection: $model) {
                    Text("全部模型").tag(nil as String?)
                    ForEach(Set(records.map(\.model)).sorted(), id: \.self) { Text($0).tag(Optional($0)) }
                }
            }
            Divider()
            Grid(alignment: .trailing, horizontalSpacing: 16, verticalSpacing: 13) {
                GridRow {
                    ForEach(["范围", "请求", "输入", "输出", "命中", "未命中", "命中率"], id: \.self) { Text($0).foregroundStyle(.secondary) }
                }
                ForEach(PromptUsageStore.Period.allCases, id: \.self) { period in
                    let v = store.totals(period, draft: owner.document.draftID, connection: connection, model: model)
                    GridRow {
                        Text(period.rawValue)
                        Text(v.requests.formatted())
                        Text(number(v.input, v.inputSamples, v.requests))
                        Text(number(v.output, v.outputSamples, v.requests))
                        Text(number(v.cached, v.cachedRequests, v.requests))
                        Text(number(v.miss, v.cachedRequests, v.requests))
                        Text(v.hitRate.map { $0.formatted(.percent.precision(.fractionLength(1))) +
                            (v.cachedRequests < v.requests ? "*" : "") } ?? "—")
                    }
                }
            }.monospacedDigit().font(.callout)
            if let error = store.error { Text(error).foregroundStyle(.orange) }
            Text("命中已计入输入。— 未提供　* 部分请求有数据")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(20).frame(minWidth: 565, maxWidth: 690)
    }

    private func number(_ value: Int, _ samples: Int, _ total: Int) -> String {
        if total == 0 { return "0" }
        return samples == 0 ? "—" : value.formatted() + (samples < total ? "*" : "")
    }
}
