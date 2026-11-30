import SwiftUI

struct BatteryDetailsView: View {
    let battery: BatteryReading?

    private var powerTenths: Int? {
        battery?.signedBatteryWatts.map { Int(($0 * 10).rounded()) }
    }

    var batteryLabel: String {
        guard let powerTenths else { return "电池" }
        if powerTenths == 0 { return "电池 · 无充放电" }
        return powerTenths > 0 ? "电池 · 充电" : "电池 · 放电"
    }

    var adapterConnected: Bool? { battery?.externalConnected ?? battery?.connected }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("电池详情").font(.headline)
            supply
            Divider()
            capacity
            Divider()
            health
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .lineLimit(1)
        .frame(width: 280)
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
    }

    private var supply: some View {
        Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                section("实时供电").frame(width: 89, alignment: .leading)
                heading("电压", width: 54)
                heading("电流", width: 54)
                heading("功率", width: 59)
            }
            GridRow {
                label(batteryLabel)
                Text(measurement(battery?.batteryVolts, digits: 2, unit: "V"))
                Text(measurement(battery?.batteryAmps, digits: 2, unit: "A"))
                Text(measurement(powerTenths.map { Double($0) / 10 }, digits: 1, unit: "W"))
            }
            GridRow {
                label("适配器")
                if adapterConnected == false {
                    Text("未连接").foregroundStyle(.secondary)
                        .gridCellColumns(3).gridCellAnchor(.trailing)
                } else {
                    Text(measurement(battery?.inputVolts, digits: 2, unit: "V"))
                    Text(measurement(battery?.inputAmps, digits: 2, unit: "A"))
                    Text(measurement(battery?.telemetry.input, digits: 1, unit: "W"))
                }
            }
        }
    }

    private var capacity: some View {
        Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                section("电池容量").frame(width: 107, alignment: .leading)
                heading("电荷量", width: 81)
                heading("能量", width: 76)
                    .help("当前和满充能量按容量占设计容量的比例，以额定 99.6 Wh 折算。")
            }
            capacityRow("当前容量", battery?.currentCapacity)
            capacityRow("满充容量", battery?.fullCapacity)
            capacityRow("设计容量", battery?.designCapacity, rated: true)
        }
    }

    private var health: some View {
        VStack(alignment: .leading, spacing: 5) {
            section("健康信息")
            healthRow("电池健康", battery?.health.map { "\($0)%" })
            healthRow("循环次数", battery?.cycles.map(String.init))
        }
    }

    private func healthRow(_ title: String, _ value: String?) -> some View {
        HStack {
            label(title)
            Text(verbatim: value ?? "—")
        }
        .accessibilityElement(children: .combine)
    }

    private func label(_ text: String) -> some View {
        Text(text).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ text: String) -> some View {
        label(text).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
    }

    private func heading(_ text: String, width: CGFloat) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
            .frame(width: width, alignment: .trailing)
    }

    private func measurement(_ value: Double?, digits: Int, unit: String) -> String {
        guard let value else { return "—" }
        return String(format: "%.*f", digits, abs(value)) + " " + unit
    }

    private func capacityRow(_ title: String, _ charge: Int?, rated: Bool = false) -> some View {
        let energy: String
        if rated {
            energy = measurement(battery?.designEnergyWh, digits: 1, unit: "Wh")
        } else {
            energy = battery?.estimatedEnergyWh(for: charge).map { "约 " + measurement($0.rounded(), digits: 0, unit: "Wh") } ?? "—"
        }
        return GridRow {
            label(title)
            Text(verbatim: charge.map { "\($0) mAh" } ?? "—")
            Text(energy)
        }
    }
}
