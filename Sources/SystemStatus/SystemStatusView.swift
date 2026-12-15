import SwiftUI

enum SystemPanelLayout {
    static let minimumCardWidth: CGFloat = 312
    static let minimumWidth = minimumCardWidth + 2 * sideInset
    static let defaultWidth = minimumWidth + gap + minimumCardWidth
    static let detailFont = Font.system(size: 10)
    static let cellHeight: CGFloat = 110
    static let gap: CGFloat = 10
    static let sideInset: CGFloat = 12
    static let bottomInset: CGFloat = 8
    static let resetSpacing: CGFloat = 6
    static let resetButtonHeight: CGFloat = 20
    static var editingFooterHeight: CGFloat { resetSpacing + resetButtonHeight }

    static func columns(for width: CGFloat) -> Int { width >= defaultWidth ? 2 : 1 }

    static func heightToFit(width: CGFloat, count: Int = ResourceModule.allCases.count) -> CGFloat {
        let grid = BoardGeometry(counts: [count], width: width - 2 * sideInset,
                                 columns: columns(for: width), cellHeight: cellHeight, gap: gap, header: 0)
        return PanelChrome.headerHeight + grid.height + bottomInset
    }
}

struct BatteryCardStatus: View {
    let battery: BatteryReading?
    let hasBattery: Bool?

    var modeText: String? {
        guard hasBattery != false, let mode = battery?.powerMode else { return nil }
        return mode.title + "模式"
    }

    var supplyText: String {
        if hasBattery == false { return "无内置电池" }
        return battery?.source ?? "—"
    }

    var body: some View {
        HStack(spacing: 6) {
            if let modeText {
                Text(modeText)
                Rectangle()
                    .fill(.secondary.opacity(0.35))
                    .frame(width: 1, height: 9)
                    .accessibilityHidden(true)
            }
            Text(supplyText)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct SystemStatusView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: SystemStatusController

    private var modules: [ResourceModule] {
        model.settings.modules.filter { model.editing || !model.settings.hidden.contains($0) }
    }
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    if !modules.isEmpty {
                        ReorderBoard(groups: [modules], columns: SystemPanelLayout.columns(for: geometry.size.width),
                                     cellHeight: SystemPanelLayout.cellHeight, gap: SystemPanelLayout.gap, editable: model.editing, commit: { groups in
                            model.change { $0.modules = groups[0] }
                        }, row: tile)
                        .padding(.horizontal, SystemPanelLayout.sideInset)
                    }
                    if model.editing {
                        Button("恢复默认布局") {
                            model.restoreLayout()
                        }.buttonStyle(.borderless)
                            .frame(height: SystemPanelLayout.resetButtonHeight)
                            .padding(.top, SystemPanelLayout.resetSpacing)
                    } else if modules.isEmpty {
                        Button("选择显示模块") { model.editing = true }
                            .padding()
                    }
                }.padding(.bottom, SystemPanelLayout.bottomInset)
            }.background { if !model.editing { PanelDragBackground() } }
        }
        .allowsWindowActivationEvents()
    }

    private func tile(_ module: ResourceModule) -> some View {
        let hasGauge = [.battery, .memory, .disk].contains(module)
        let spacing: CGFloat = switch module {
        case .battery, .memory, .disk: 9
        case .audio, .media: 4
        case .temperature: 5
        case .compute: 10
        }
        return VStack(alignment: .leading, spacing: spacing) {
            HStack {
                Text(module.title).font(.system(size: 13, weight: .semibold))
                if module == .battery && !model.editing { BatteryInfoButton(model: model) }
                Spacer()
                if module == .battery && !model.editing {
                    BatteryCardStatus(battery: model.reading.battery, hasBattery: model.reading.hasBattery)
                }
                if module == .temperature, !model.editing, let state = model.thermalState {
                    HStack(spacing: 4) {
                        Circle().fill(ThermalPalette.tint(state)).frame(width: 6, height: 6)
                        Text("热压力 · " + ThermalPalette.title(state))
                    }.font(.caption).foregroundStyle(ThermalPalette.tint(state))
                }
                if module == .compute && !model.editing {
                    Text(ComputeCard.chip).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                if module == .media && !model.editing {
                    Text(model.reading.media.caption).font(SystemPanelLayout.detailFont).foregroundStyle(.secondary)
                }
                if model.editing {
                    Button { model.change {
                        if $0.hidden.contains(module) { $0.hidden.remove(module) } else { $0.hidden.insert(module) }
                    } } label: {
                        Image(systemName: model.settings.hidden.contains(module) ? "eye.slash" : "eye")
                    }.reorderControl().accessibilityLabel((model.settings.hidden.contains(module) ? "显示" : "隐藏") + module.title)
                }
            }
            .buttonStyle(.borderless)
            .frame(height: hasGauge ? 20 : nil, alignment: .top)
            Group {
                switch module {
                case .battery: battery
                case .compute: ComputeCard(reading: model.reading)
                case .media: MediaCard(reading: model.reading.media)
                case .memory: memory
                case .disk: disk
                case .temperature: temperature
                case .audio: audio
                }
            }.opacity(model.editing && model.settings.hidden.contains(module) ? 0.4 : 1)
        }
        .padding(EdgeInsets(top: 13, leading: 13, bottom: 12, trailing: 13))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background.opacity(0.58), in: RoundedRectangle(cornerRadius: 11))
        .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.08)).allowsHitTesting(false) }
        .background { if !model.editing { PanelDragBackground() } }
    }

    private var battery: some View {
        let b = model.reading.battery
        let tint = SystemStatusFace.batteryTint(b?.percent ?? 0, dark: colorScheme == .dark)
        return gaugeBody(b?.percent.map { Double($0) / 100 }, color: Color(nsColor: tint)) {
            HStack(alignment: .firstTextBaseline) {
                number(b?.percent.map { "\($0)%" } ?? "—")
                Spacer()
                if let b, !b.connected || b.isActivelyCharging {
                    Text(b.isActivelyCharging && b.minutes == nil ? "充满时间暂不可用"
                         : (b.isActivelyCharging ? "距充满 " : "可用 ") + b.timeLabel)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        } detail: {
            if model.reading.hasBattery != false {
                BatteryPowerLine(reading: b ?? BatteryReading())
                    .equatable()
            }
        }
    }

    private var memory: some View {
        let m = model.reading.memory
        let ratio = m.flatMap { $0.total > 0 ? Double($0.used) / Double($0.total) : nil }
        return gaugeBody(ratio, color: m?.pressure == 4 ? .red : m?.pressure == 2 ? .orange : .teal) {
            number(m.map { String(format: "%.1f / %.0f GB", Double($0.used)/1_073_741_824, Double($0.total)/1_073_741_824) } ?? "—")
        } detail: {
            HStack {
                Text("压力 " + (m?.pressureText ?? "—"))
                Spacer()
                Text("交换 " + (m?.swap.map(Self.swapText) ?? "—"))
            }.font(SystemPanelLayout.detailFont).foregroundStyle(.secondary).monospacedDigit()
        }
    }
    private var disk: some View {
        let d = model.reading.disk
        let ratio = d.flatMap { $0.total > 0 ? 1 - Double($0.available) / Double($0.total) : nil }
        return gaugeBody(ratio, color: .secondary) {
            number(d.map { String(format: "%.1f GB 可用", Double($0.available)/1e9) } ?? "—")
        } detail: {
            Text(d.map { String(format: "总容量 %.1f GB", Double($0.total)/1e9) } ?? "总容量 —")
                .font(SystemPanelLayout.detailFont).foregroundStyle(.secondary)
        }
    }
    private var temperature: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                ForEach([StatusMetric.cpuTemperature, .gpuTemperature, .batteryTemperature]) { metric in
                    let value = model.reading.temperatures[metric]
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(metric.title.dropLast(2))).font(.caption).foregroundStyle(.secondary)
                        number(value.map { String(format: "%.0f°C", $0) } ?? "—")
                            .foregroundStyle(ThermalPalette.temperature(value, battery: metric == .batteryTemperature, dark: colorScheme == .dark))
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let fans = ThermalPalette.fanLabel(model.reading.fans) {
                Label(fans, systemImage: "fan").font(SystemPanelLayout.detailFont).foregroundStyle(.secondary)
                    .lineLimit(1).monospacedDigit()
            }
        }
    }

    private var audio: some View {
        VStack(spacing: 4) {
            audioRow(.input, model.audioNames.input)
            audioRow(.output, model.audioNames.output)
        }
    }

    private func audioRow(_ direction: AudioRouteDirection, _ name: String?) -> some View {
        AudioRouteRow(direction: direction, name: name, editing: model.editing) { button in
            model.showAudioMenu(direction, from: button)
        }
    }

    private func number(_ text: String) -> some View {
        Text(text).font(.system(size: 19, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.82)
    }

    private func gaugeBody<Reading: View, Detail: View>(_ ratio: Double?, color: Color,
                                                        @ViewBuilder reading: () -> Reading,
                                                        @ViewBuilder detail: () -> Detail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            reading().frame(height: 23)
            gauge(ratio, color: color)
            detail()
        }
    }

    private func gauge(_ ratio: Double?, color: Color) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(color).frame(width: proxy.size.width * max(0,min(1,ratio ?? 0)))
            }
        }.frame(height: 4).accessibilityHidden(true)
    }
    private static func swapText(_ bytes: UInt64) -> String {
        if bytes == 0 { return "0 B" }
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1_048_576 { return String(format: "%.0f KiB", Double(bytes)/1024) }
        if bytes < 1_073_741_824 { return String(format: "%.1f MiB", Double(bytes)/1_048_576) }
        return String(format: "%.1f GiB", Double(bytes)/1_073_741_824)
    }
}

struct AudioRouteRow: View {
    let direction: AudioRouteDirection
    let name: String?
    let editing: Bool
    let open: (NSButton) -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 9) {
            HStack(spacing: 5) {
                Image(systemName: direction == .input ? "mic" : "speaker.wave.2")
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                Text(direction.title)
                    .frame(width: 34, alignment: .leading)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            Text(name ?? "—")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(name == nil ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !editing {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 29)
        .background(.primary.opacity(hovered && !editing ? 0.10 : 0.045), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(!editing)
        .overlay {
            if !editing {
                AudioRouteButton(label: "选择" + direction.title + "设备", value: name ?? "暂无设备", open: open)
            }
        }
        .onHover { hovered = $0 }
    }
}

private struct AudioRouteButton: NSViewRepresentable {
    let label: String
    let value: String
    let open: (NSButton) -> Void

    final class Button: NSButton {
        var open: ((NSButton) -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        @objc func showMenu() { open?(self) }
    }
    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.isTransparent = true
        button.target = button
        button.action = #selector(Button.showMenu)
        return button
    }
    func updateNSView(_ button: Button, context: Context) {
        button.open = open
        button.toolTip = label + " · " + value
        button.setAccessibilityLabel(label)
        button.setAccessibilityValue(value)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Button, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

@MainActor
struct SystemStatusToolbar: View {
    @ObservedObject var model: SystemStatusController

    var body: some View {
        HStack(spacing: 12) {
            Button { model.choosingMetrics.toggle() } label: {
                Label("状态栏指标", systemImage: "menubar.rectangle")
            }
            .popover(isPresented: $model.choosingMetrics, arrowEdge: .bottom) { MetricPicker(model: model) }
            Button {
                model.editing.toggle()
            } label: {
                Label(model.editing ? "完成" : "编辑布局", systemImage: model.editing ? "checkmark" : "square.grid.2x2")
            }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12, weight: .medium))
        .labelStyle(SystemToolbarLabelStyle())
        .allowsWindowActivationEvents()
    }
}

private struct SystemToolbarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(configuration).labelStyle(.titleAndIcon).fixedSize()
            configuration.title.fixedSize()
        }
    }
}
