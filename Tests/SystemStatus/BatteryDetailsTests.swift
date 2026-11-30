import SwiftUI
import XCTest
@testable import StatusBarCore

@MainActor
final class BatteryDetailsTests: XCTestCase {
    func testSignedReadingsAndDirectionAtDisplayPrecision() {
        let negative = NSNumber(value: UInt64(bitPattern: -810))
        XCTAssertEqual(BatteryPowerTelemetry.fromMilliunits(negative, within: -50_000...50_000), -0.81)
        XCTAssertNil(BatteryPowerTelemetry.fromMilliunits(negative, within: 0...50_000))
        XCTAssertNil(BatteryPowerTelemetry.fromMilliunits(true, within: 0...50_000))
        XCTAssertNil(BatteryPowerTelemetry.fromMilliunits(nil, within: 0...50_000))
        var battery = BatteryReading(connected: true, watts: 0.3)
        XCTAssertEqual(BatteryDetailsView(battery: battery).batteryLabel, "电池 · 充电")
        for (milliwatts, label) in [(-300, "放电"), (-50, "放电"), (-49, "无充放电"), (0, "无充放电"), (50, "充电")] {
            battery.telemetry = BatteryPowerTelemetry(["BatteryPower": milliwatts])
            XCTAssertEqual(BatteryDetailsView(battery: battery).batteryLabel, "电池 · " + label)
        }
        XCTAssertEqual(BatteryDetailsView(battery: nil).batteryLabel, "电池")
    }

    func testCapacityEstimatesUseRatedEnergyIncludingEmptyBattery() throws {
        var battery = BatteryReading(designEnergyWh: 99.6, designCapacity: 8694)
        XCTAssertEqual(try XCTUnwrap(battery.estimatedEnergyWh(for: 6730)).rounded(), 77)
        XCTAssertEqual(try XCTUnwrap(battery.estimatedEnergyWh(for: 6767)).rounded(), 78)
        XCTAssertEqual(battery.estimatedEnergyWh(for: 0), 0)
        XCTAssertNil(battery.estimatedEnergyWh(for: nil))
        XCTAssertNil(battery.estimatedEnergyWh(for: -1))
        battery.designCapacity = 0
        XCTAssertNil(battery.estimatedEnergyWh(for: 6730))
    }

    func testBatteryCardRequestsLiveModeWithBadgeHidden() {
        var settings = SystemStatusSettings()
        settings.enabled = true
        settings.metrics = [.metric(.memory)]
        XCTAssertTrue(ResourceDemand(settings, panelVisible: true, details: false).needsPowerMode)
        XCTAssertTrue(ResourceDemand(settings, panelVisible: true, details: true).needsPowerMode)
        XCTAssertFalse(ResourceDemand(settings, panelVisible: false, details: true).needsPowerMode)
        settings.hidden = [.battery]
        XCTAssertFalse(ResourceDemand(settings, panelVisible: true, details: false).needsPowerMode)
        settings.metrics = [.battery]
        XCTAssertTrue(ResourceDemand(settings, panelVisible: false, details: false).needsPowerMode)
    }

    func testBatteryCardStatusKeepsModeDistinctFromSupply() {
        var battery = BatteryReading(connected: true, watts: -10)
        for (mode, title) in [(BatteryPowerMode.automatic, "自动模式"), (.low, "低电量模式"), (.high, "高电量模式")] {
            battery.powerMode = mode
            let status = BatteryCardStatus(battery: battery, hasBattery: true)
            XCTAssertEqual(status.modeText, title)
            XCTAssertEqual(status.supplyText, "已接电 · 电池放电")
        }
        battery.powerMode = nil
        XCTAssertNil(BatteryCardStatus(battery: battery, hasBattery: true).modeText)
        XCTAssertEqual(BatteryCardStatus(battery: nil, hasBattery: false).supplyText, "无内置电池")
    }

    func testAdapterDisconnectAndReadingsPreservePopoverSize() {
        _ = NSApplication.shared
        var battery = BatteryReading(connected: true, telemetry: BatteryPowerTelemetry(["SystemPowerIn": 140000]),
                                     batteryVolts: 12.58, batteryAmps: 0, inputVolts: 28, inputAmps: 5,
                                     designEnergyWh: 99.6, currentCapacity: 6730, fullCapacity: 6767, designCapacity: 8694)
        let size = NSHostingView(rootView: BatteryDetailsView(battery: battery)).fittingSize
        XCTAssertGreaterThan(size.height, 200)
        battery.externalConnected = false
        battery.watts = 0
        XCTAssertEqual(BatteryDetailsView(battery: battery).adapterConnected, false)
        XCTAssertEqual(NSHostingView(rootView: BatteryDetailsView(battery: battery)).fittingSize, size)
        XCTAssertNil(BatteryDetailsView(battery: nil).adapterConnected)
        XCTAssertEqual(NSHostingView(rootView: BatteryDetailsView(battery: nil)).fittingSize, size)
    }
}
