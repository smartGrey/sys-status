import Foundation

// A separate local history: never serialized into prompts or agent context.
@MainActor
final class PromptFrequency {
    struct Use: Codable {
        let id: UUID
        let day: Date
        var count: Int
    }
    private let url: URL
    private var uses: [Use] = []
    private var writable = true

    init(url: URL) {
        self.url = url
        do { uses = try JSONDecoder().decode([Use].self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {}
        catch { writable = false }
    }

    func record(_ id: UUID, now: Date = Date()) {
        let day = Calendar.current.startOfDay(for: now)
        uses.removeAll { Self.age($0.day, day) >= 30 }
        if let i = uses.lastIndex(where: { $0.id == id && $0.day == day }) {
            uses[i].count += 1
        } else { uses.append(.init(id: id, day: day, count: 1)) }
        if writable { _ = try? AppDataFile.write(uses, to: url) }
    }

    func scores(now: Date = Date()) -> [UUID: Double] {
        let today = Calendar.current.startOfDay(for: now)
        var result = [UUID: Double]()
        for use in uses {
            let days = Self.age(use.day, today)
            guard days >= 0, days < 30 else { continue }
            result[use.id, default: 0] += Double(use.count) * pow(0.5, Double(days) / 7)
        }
        return result
    }

    private static func age(_ start: Date, _ end: Date) -> Int {
        Calendar.current.dateComponents([.day], from: start, to: end).day ?? 30
    }
}
