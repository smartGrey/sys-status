import Foundation

/// The chart and record list share these immutable indexes for one branch.
struct TrendTimeline {
    enum Row {
        case commit(Int)
        case day(Day)
    }

    struct Day {
        let date: Date
        private(set) var count = 0
        private(set) var edits: GitLineTrend.Edits? = .init(added: 0, removed: 0)

        mutating func include(_ point: GitLineTrend.Point) {
            count += 1
            guard let change = point.edits else { edits = nil; return }
            edits?.added += change.added
            edits?.removed += change.removed
        }
    }

    struct Window {
        let dates: DateInterval // Upper edge is the start of the following local day.
        let commits: Range<Int>
        let rows: Range<Int>
    }

    let branch: String
    let calendar: Calendar
    let points: [GitLineTrend.Point] // Oldest first.
    let hasClockSkew: Bool
    let times: [Date]
    let rows: [Row] // Reversed for display, so each group heading comes first.
    let firstDay: Date
    let lastDayOffset: Int
    private let rowOffsets: [Int: Int]

    init?(branch: String, newestFirst: [GitLineTrend.Point], calendar: Calendar = .current) {
        guard !newestFirst.isEmpty else { return nil }
        self.branch = branch
        self.calendar = calendar
        let branchOrder = newestFirst.reversed()
        hasClockSkew = zip(branchOrder, branchOrder.dropFirst()).contains { $0.date > $1.date }
        // Filter by the day Git actually recorded, even if a child's clock went
        // backwards. Keep branch order for ties and compare edits to the real parent.
        points = hasClockSkew ? branchOrder.sorted { $0.date < $1.date } : Array(branchOrder)
        times = points.map(\.date)
        firstDay = calendar.startOfDay(for: points[0].date)
        var rows: [Row] = []
        var offsets = [0: 0]
        var group = Day(date: firstDay)
        var dayEnd = calendar.dateInterval(of: .day, for: group.date)!.end
        for (index, point) in points.enumerated() {
            if point.date >= dayEnd {
                rows.append(.day(group))
                offsets[index] = rows.count
                group = Day(date: calendar.startOfDay(for: point.date))
                dayEnd = calendar.dateInterval(of: .day, for: group.date)!.end
            }
            group.include(point)
            rows.append(.commit(index))
        }
        rows.append(.day(group))
        offsets[points.count] = rows.count
        self.rows = rows
        rowOffsets = offsets
        lastDayOffset = calendar.dateComponents([.day], from: firstDay, to: group.date).day ?? 0
    }

    func day(_ offset: Int) -> Date {
        calendar.startOfDay(for: calendar.date(byAdding: .day, value: offset, to: firstDay)!)
    }

    func window(_ offsets: ClosedRange<Int>) -> Window {
        let dates = DateInterval(start: day(offsets.lowerBound), end: day(offsets.upperBound + 1))
        let start = lowerBound(dates.start), end = lowerBound(dates.end)
        return Window(dates: dates, commits: start..<end, rows: rowOffsets[start]!..<rowOffsets[end]!)
    }

    private func lowerBound(_ date: Date) -> Int {
        var low = 0, high = times.count
        while low < high {
            let mid = low + (high - low) / 2
            if times[mid] < date { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
