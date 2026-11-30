import SwiftUI

struct BatteryPowerLine: View, Equatable {
    let reading: BatteryReading

    private var batteryWatts: Int? { reading.signedBatteryWatts.map { Int($0.rounded()) } }
    private var inputWatts: Int? { reading.telemetry.input.map { Int($0.rounded()) } }
    private func watts(_ value: Int?) -> String { value.map { "\($0)W" } ?? "—" }

    private var systemText: String {
        "运行功率 " + watts(reading.telemetry.system.map { Int($0.rounded()) })
    }

    private var batteryText: String {
        guard let power = batteryWatts else { return "电池功率 —" }
        if power == 0 { return "电池无充放电" }
        return (power > 0 ? "电池充电 " : "电池放电 ") + watts(abs(power))
    }

    var text: String {
        guard reading.connected else {
            let supplying = (batteryWatts ?? 0) < 0 && reading.telemetry.system != nil
            return batteryText + (supplying ? " → " : " · ") + systemText
        }
        let actual = inputWatts.map(String.init) ?? "—"
        let rating = reading.adapterWatts.map(String.init) ?? "—"
        let input = "适配器输入 \(actual)/\(rating)W"
        guard let power = batteryWatts, inputWatts != nil, reading.telemetry.system != nil else {
            return [input, systemText, batteryText].joined(separator: " · ")
        }
        if power < 0 { return input + " + " + batteryText + " → " + systemText }
        return input + " → " + systemText + (power == 0 ? " · " : " + ") + batteryText
    }

    var explanation: String {
        var parts = [String]()
        if reading.connected {
            parts += ["适配器实际输入 " + watts(inputWatts), "适配器协商功率 " + watts(reading.adapterWatts)]
        }
        return (parts + [systemText, batteryText]).joined(separator: "，")
    }

    var body: some View {
        Text(verbatim: text)
            .font(SystemPanelLayout.detailFont)
            .monospacedDigit()
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text(verbatim: explanation))
            .help(explanation)
    }
}
