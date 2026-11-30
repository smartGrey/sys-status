import SwiftUI
import XCTest
@testable import StatusBarCore

@MainActor
final class BatteryPowerLineTests: XCTestCase {
    private func row(_ fields: [String: Any], connected: Bool = true, adapter: Int? = 90,
                     fallback: Double? = nil) -> BatteryPowerLine {
        BatteryPowerLine(reading: BatteryReading(connected: connected, watts: fallback, adapterWatts: adapter,
                                                 telemetry: BatteryPowerTelemetry(fields)))
    }

    func testIndependentReadingsFollowThePowerDirection() {
        let charging = row(["SystemPowerIn": 88_000, "SystemLoad": 20_000, "BatteryPower": 67_100])
        XCTAssertEqual(charging.text, "适配器输入 88/90W → 运行功率 20W + 电池充电 67W")
        XCTAssertTrue(charging.explanation.contains("适配器实际输入 88W，适配器协商功率 90W"))
        let discharge = NSNumber(value: UInt64(bitPattern: -10_000))
        let supplement = row(["SystemPowerIn": 25_000, "SystemLoad": 35_000, "BatteryPower": discharge], adapter: 25)
        XCTAssertEqual(supplement.text, "适配器输入 25/25W + 电池放电 10W → 运行功率 35W")
        let idle = row(["SystemPowerIn": 20_000, "SystemLoad": 20_000, "BatteryPower": 0])
        XCTAssertEqual(idle.text, "适配器输入 20/90W → 运行功率 20W · 电池无充放电")
        let unplugged = row(["SystemLoad": 18_000], connected: false, fallback: -18.1)
        XCTAssertEqual(unplugged.text, "电池放电 18W → 运行功率 18W")
    }

    func testMissingInvalidAndSmallReadings() {
        let invalid = row(["SystemPowerIn": -100, "SystemLoad": true, "BatteryPower": UInt64.max / 2], adapter: nil)
        XCTAssertEqual(invalid.text, "适配器输入 —/—W · 运行功率 — · 电池功率 —")
        XCTAssertFalse(invalid.explanation.contains("无充放电"))
        let inputMissing = row(["SystemLoad": 34_000, "BatteryPower": -10_000])
        XCTAssertEqual(inputMissing.text, "适配器输入 —/90W · 运行功率 34W · 电池放电 10W")
        let ratingMissing = row(["SystemPowerIn": 30_000, "SystemLoad": 20_000, "BatteryPower": 10_000], adapter: nil)
        XCTAssertEqual(ratingMissing.text, "适配器输入 30/—W → 运行功率 20W + 电池充电 10W")
        let loadMissing = row(["SystemPowerIn": 30_000, "BatteryPower": 10_000])
        XCTAssertEqual(loadMissing.text, "适配器输入 30/90W · 运行功率 — · 电池充电 10W")
        for (mw, expected) in [(-500, "电池放电 1W"), (-490, "电池无充放电"), (0, "电池无充放电"),
                               (490, "电池无充放电"), (500, "电池充电 1W")] {
            let reading = row(["SystemLoad": 20_000, "BatteryPower": mw, "SystemPowerIn": 20_000 + mw])
            XCTAssertTrue(reading.text.contains(expected))
            XCTAssertTrue(reading.explanation.hasSuffix(expected))
        }
        let transitioning = row(["SystemLoad": 18_000, "BatteryPower": 500], connected: false)
        XCTAssertEqual(transitioning.text, "电池充电 1W · 运行功率 18W")
        let idleOnBattery = row(["SystemLoad": 18_000, "BatteryPower": -490], connected: false)
        XCTAssertEqual(idleOnBattery.text, "电池无充放电 · 运行功率 18W")
    }

    func testThreeDigitPowerFlowsFitTheMinimumCardWidth() {
        let longest = [
            row(["SystemPowerIn": 140_000, "SystemLoad": 240_000, "BatteryPower": -100_000], adapter: 140),
            row(["SystemPowerIn": 240_000, "SystemLoad": 140_000, "BatteryPower": 100_000], adapter: 240)
        ]
        for reading in longest {
            let width = NSHostingView(rootView: reading.fixedSize()).fittingSize.width
            XCTAssertGreaterThan(width, 260)
            XCTAssertLessThanOrEqual(width, SystemPanelLayout.minimumCardWidth - 26)
        }
    }
}
