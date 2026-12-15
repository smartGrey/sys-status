import Foundation
import IOKit

enum MediaEngine: String, CaseIterable, Sendable {
    case decode = "视频解码", encode = "视频编码", proRes = "ProRes"

    // Count hardware nodes independently. Multiple devices can share one driver.
    static func deviceCounts() -> [Self: Int] {
        let root = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/arm-io")
        guard root != 0 else { return [:] }
        defer { IOObjectRelease(root) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(root, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        let prefixes: [String: Self] = ["avd": .decode, "ave": .encode, "apr": .proRes]
        var counts: [Self: Int] = [:]
        var name = [CChar](repeating: 0, count: 128)
        while case let node = IOIteratorNext(iterator), node != 0 {
            defer { IOObjectRelease(node) }
            guard IORegistryEntryGetNameInPlane(node, kIODeviceTreePlane, &name) == KERN_SUCCESS,
                  let key = String(validating: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self),
                  key.count > 3,
                  let engine = prefixes[String(key.prefix(3))], key.dropFirst(3).allSatisfy(\.isNumber) else { continue }
            counts[engine, default: 0] += 1
        }
        return counts
    }

    // M1 Max can route a single ProRes job through either counter. DCS counters
    // describe another stage of the same traffic and must not be added again.
    private var counters: [String] {
        switch self {
        case .decode: ["VDEC"]
        case .encode: ["VENC0", "VENC1"]
        case .proRes: ["PRORES", "STRM CODEC"]
        }
    }
    static let channels = Set(allCases.flatMap { $0.counters.flatMap { [$0 + " RD", $0 + " WR"] } })

    func rate(bytes: [String: NSNumber], count: Int?, interval: Double) -> MediaRate? {
        var read = 0.0, written = 0.0, pairs = 0
        for name in counters {
            let rd = bytes[name + " RD"], wr = bytes[name + " WR"]
            if rd == nil && wr == nil { continue }
            guard let rd, let wr, rd.int64Value >= 0, wr.int64Value >= 0 else { return nil }
            read += rd.doubleValue
            written += wr.doubleValue
            pairs += 1
        }
        guard pairs > 0, pairs >= (count ?? 1) else { return nil }
        let result = MediaRate(read: read / interval, written: written / interval)
        // Reject sentinel values and implausible jumps after a counter reset.
        return result.total <= 10e12 ? result : nil
    }
}

struct MediaRate: Equatable, Sendable {
    let read: Double
    let written: Double
    var total: Double { read + written }

    static func parts(_ bytes: Double) -> (number: String, unit: String) {
        if bytes == 0 { return ("0", "MB/s") }
        if bytes < 100_000 { return ("<0.1", "MB/s") }
        if bytes < 10e6 { return (String(format: "%.1f", bytes / 1e6), "MB/s") }
        if bytes < 999.5e6 { return (String(format: "%.0f", bytes / 1e6), "MB/s") }
        return (String(format: "%.2f", bytes / 1e9), "GB/s")
    }

    static func display(_ bytes: Double) -> String {
        let value = parts(bytes)
        return value.number + " " + value.unit
    }
}

struct MediaReading: Equatable, Sendable {
    struct Sample: Equatable, Sendable {
        let time: TimeInterval
        let rates: [MediaEngine: MediaRate]
    }
    static let duration: TimeInterval = 30
    var counts: [MediaEngine: Int] = [:]
    private(set) var samples: [Sample] = []

    var caption: String {
        guard samples.count > 1 else { return "采样中…" }
        return samples.last?.rates.isEmpty == false ? "读写合计 · 近 30 秒" : "读写速率不可用"
    }
    var peak: Double {
        // Keep tiny background transfers from filling the graphs at idle.
        samples.reduce(1e6) { max($0, $1.rates.values.map(\.total).max() ?? 0) }
    }

    mutating func append(_ bytes: [String: NSNumber]?, at time: TimeInterval) {
        var rates: [MediaEngine: MediaRate] = [:]
        if let previous = samples.last, let bytes, time > previous.time, time - previous.time <= Self.duration {
            for engine in MediaEngine.allCases {
                rates[engine] = engine.rate(bytes: bytes, count: counts[engine], interval: time - previous.time)
            }
        }
        samples.removeAll { time - $0.time > Self.duration || $0.time >= time }
        samples.append(Sample(time: time, rates: rates))
    }
}
