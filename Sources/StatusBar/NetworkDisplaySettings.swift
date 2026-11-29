import AppKit

enum ProbeHighlightColor: String, CaseIterable, Codable {
    case red, amber, blue, teal, violet

    private var swatch: MetricColor? {
        switch self {
        case .red: nil
        case .amber: .amber
        case .blue: .blue
        case .teal: .teal
        case .violet: .violet
        }
    }

    var name: String { swatch?.name ?? "警示红" }
    var color: NSColor { swatch?.color ?? HoverPalette.warning }
}

struct NetworkDisplaySettings: Codable, Equatable {
    var slowMilliseconds = 800
    var minimumSuccessPercent = 100
    var waitMilliseconds = 250
    var slowColor = ProbeHighlightColor.red
    var successColor = ProbeHighlightColor.red

    enum Threshold: CaseIterable {
        case response, success, wait

        var key: WritableKeyPath<NetworkDisplaySettings, Int> {
            switch self {
            case .response: \.slowMilliseconds
            case .success: \.minimumSuccessPercent
            case .wait: \.waitMilliseconds
            }
        }

        func accepts(_ value: Int) -> Bool {
            switch self {
            case .response: value > 0
            case .success: (0...100).contains(value)
            case .wait: value >= 0
            }
        }
    }

    var isValid: Bool { Threshold.allCases.allSatisfy { $0.accepts(self[keyPath: $0.key]) } }
    var minimumWait: TimeInterval { Double(waitMilliseconds) / 1000 }

    func resultColor(_ reading: ProbeResult?) -> NSColor {
        switch reading {
        case .success(let elapsed): elapsed > Double(slowMilliseconds) / 1000 ? slowColor.color : .labelColor
        case .checking, .waiting, nil: .labelColor
        case .timedOut, .wrongStatus, .failed, .dnsFailed, .connectionRefused, .connectionFailed: HoverPalette.warning
        }
    }

    func percentageColor(_ percentage: Int?) -> NSColor {
        guard let percentage, percentage < minimumSuccessPercent else { return .secondaryLabelColor }
        return successColor.color
    }
}
