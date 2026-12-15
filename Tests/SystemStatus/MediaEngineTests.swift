import SwiftUI
import XCTest
@testable import StatusBarCore

@MainActor
final class MediaEngineTests: XCTestCase {
    private let counts: [MediaEngine: Int] = [.decode: 1, .encode: 2, .proRes: 2]
    private let bytes: [String: NSNumber] = [
        "VDEC RD": 250_000_000, "VDEC WR": 500_000_000,
        "VENC0 RD": 50_000_000, "VENC0 WR": 100_000_000,
        "VENC1 RD": 200_000_000, "VENC1 WR": 150_000_000,
        "PRORES RD": 0, "PRORES WR": 0, "STRM CODEC RD": 0, "STRM CODEC WR": 0
    ]

    func testMigrationOnlyChangesKnownLayoutAndFittedHeight() throws {
        let current: [ResourceModule] = [.battery, .memory, .disk, .compute, .temperature, .audio]
        let expected: [ResourceModule] = [.battery, .memory, .disk, .temperature, .compute, .media, .audio]
        func migrate(_ modules: [ResourceModule], width: Double = 675, height: Double = 398,
                     hidden: Set<ResourceModule> = []) throws -> SystemStatusSettings {
            var old = SystemStatusSettings()
            old.width = width
            old.height = height
            old.modules = modules
            old.hidden = hidden
            let restored = try JSONDecoder().decode(SystemStatusSettings.self, from: JSONEncoder().encode(old))
            return restored
        }
        XCTAssertEqual(SystemStatusSettings().modules, expected)
        for order in [current, expected.filter { $0 != .media }] {
            let result = try migrate(order)
            XCTAssertEqual(result.modules, expected)
            XCTAssertEqual(result.width, 675)
            XCTAssertEqual(result.height, 518)
            XCTAssertEqual(try migrate(order, width: 350, height: 758).height, 878)
            XCTAssertEqual(try migrate(order, height: 385).height, 385)
            XCTAssertEqual(try migrate(order, hidden: [.disk]).height, 398)
        }
        let custom: [ResourceModule] = [.audio, .compute, .temperature, .disk, .battery, .memory]
        let migrated = try migrate(custom, hidden: [.battery, .compute])
        XCTAssertEqual(migrated.modules, [.audio, .compute, .media, .temperature, .disk, .battery, .memory])
        XCTAssertEqual(migrated.hidden, [.battery, .compute])
        let saved = try migrate([.media] + current, hidden: [.media])
        XCTAssertEqual(saved.modules, [.media] + current)
        XCTAssertEqual(saved.hidden, [.media])
        XCTAssertEqual(saved.height, 398)
    }

    func testMediaSamplingDemandIsIndependentAndResetsOnClose() async {
        var settings = SystemStatusSettings()
        settings.enabled = true
        settings.metrics = [.metric(.disk)]
        settings.hidden = Set(ResourceModule.allCases).subtracting([.media])
        let active = ResourceDemand(settings, panelVisible: true, details: false)
        XCTAssertTrue(active.media)
        XCTAssertFalse(active.cores)
        XCTAssertEqual(active.interval(charging: false), 1)
        let closed = ResourceDemand(settings, panelVisible: false, details: false)
        XCTAssertFalse(closed.media)
        XCTAssertEqual(closed.interval(charging: false), 30)
        settings.hidden = [.media]
        let hidden = ResourceDemand(settings, panelVisible: true, details: false)
        XCTAssertTrue(hidden.cores)
        XCTAssertFalse(hidden.media)

        let reader = SystemResourceReader()
        let first = await reader.sample(active)
        XCTAssertEqual(first.media.samples.count, 1)
        XCTAssertEqual(first.media.samples.first?.rates, [:])
        let stopped = await reader.sample(closed)
        XCTAssertEqual(stopped.media, MediaReading())
        let reopened = await reader.sample(active)
        XCTAssertEqual(reopened.media.samples.count, 1)
        XCTAssertEqual(reopened.media.samples.first?.rates, [:])
    }

    func testCountersUseRealIntervalsAndExcludeOtherTraffic() {
        XCTAssertEqual(MediaEngine.channels, Set(bytes.keys))
        var reading = MediaReading(counts: counts)
        var counters = bytes
        counters["VDEC DCS RD"] = 400_000_000
        reading.append(nil, at: 3)
        reading.append(counters, at: 4.25)
        let rates = reading.samples.last?.rates
        XCTAssertEqual(rates?[.decode], MediaRate(read: 200_000_000, written: 400_000_000))
        XCTAssertEqual(rates?[.encode], MediaRate(read: 200_000_000, written: 200_000_000))
        XCTAssertEqual(rates?[.proRes]?.total, 0)
        XCTAssertEqual(reading.peak, 600_000_000)
        counters["STRM CODEC WR"] = 10
        reading.append(counters, at: 5.25)
        XCTAssertEqual(reading.samples.last?.rates[.proRes]?.total, 10)
        counters["PRORES RD"] = 20
        reading.append(counters, at: 6.25)
        XCTAssertEqual(reading.samples.last?.rates[.proRes]?.total, 30)
    }

    func testUnavailableCountersAndHistoryExpiry() {
        var reading = MediaReading(counts: counts)
        reading.append(nil, at: 0)
        reading.append(bytes, at: 1)
        var partial = bytes
        partial["VENC1 WR"] = nil
        partial["VENC1 RD"] = nil
        partial["VDEC RD"] = NSNumber(value: Int64.min)
        reading.append(partial, at: 2)
        XCTAssertEqual(reading.samples.last?.rates, [.proRes: MediaRate(read: 0, written: 0)])
        partial["PRORES RD"] = NSNumber(value: Int64.max)
        reading.append(partial, at: 3)
        XCTAssertEqual(reading.samples.last?.rates, [:])
        XCTAssertEqual(reading.caption, "读写速率不可用")
        for second in 4...32 { reading.append(nil, at: Double(second)) }
        XCTAssertEqual(reading.samples.first?.time, 2)
        XCTAssertEqual(reading.peak, 1e6)
        reading.append(bytes, at: 33)
        XCTAssertEqual(reading.samples.last?.rates[.decode]?.total, 750_000_000)
    }

    func testRateFormattingAndCardSize() throws {
        XCTAssertEqual(MediaRate.display(0), "0 MB/s")
        XCTAssertEqual(MediaRate.display(1024), "<0.1 MB/s")
        XCTAssertEqual(MediaRate.display(1_200_000), "1.2 MB/s")
        XCTAssertEqual(MediaRate.display(234_100_000), "234 MB/s")
        XCTAssertEqual(MediaRate.display(1_230_000_000), "1.23 GB/s")
        var reading = MediaReading(counts: counts)
        reading.append(nil, at: 0)
        for i in 1...30 {
            var sample = bytes
            sample["VDEC RD"] = NSNumber(value: 50_000_000 * (i % 6))
            sample["VENC1 RD"] = NSNumber(value: i < 12 ? 0 : 800_000_000)
            reading.append(sample, at: Double(i))
        }
        let width = SystemPanelLayout.minimumCardWidth - 26
        let view = MediaCard(reading: reading).frame(width: width)
        let host = NSHostingView(rootView: view)
        XCTAssertEqual(host.fittingSize, CGSize(width: width, height: 66))
    }
}
