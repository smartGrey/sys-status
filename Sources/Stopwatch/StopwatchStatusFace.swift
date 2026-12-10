import AppKit

@MainActor
struct StopwatchStatusFace {
    private static let gap: CGFloat = 3
    private static let padding: CGFloat = 5
    private static let height: CGFloat = 19
    private static let focusMarkerSize = NSSize(width: 3, height: 11)
    private static let nameFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)

    private struct Label: Equatable {
        let id: UUID
        let name: String
        let time: String
        let state: State
        let focused: Bool
        let nameWidth: CGFloat
        let timeWidth: CGFloat

        @MainActor func width(focus: CGFloat) -> CGFloat {
            // Focus adds the marker and name, and trims two points from the trailing inset.
            2 * StopwatchStatusFace.padding + timeWidth + (nameWidth + StopwatchStatusFace.focusMarkerSize.width - 2) * focus
        }
    }

    private enum State {
        case running, paused

        init(_ reading: StopwatchReading) {
            self = reading.isRunning ? .running : .paused
        }

        var description: String {
            switch self {
            case .running: "计时中"
            case .paused: "已暂停"
            }
        }
    }

    struct FocusTransition {
        let from: [CGFloat]
        let to: [CGFloat]
        let start: TimeInterval

        func amounts(at time: TimeInterval) -> [CGFloat]? {
            let progress = CGFloat(max(0, time - start) / 0.14)
            guard progress < 1 else { return nil }
            let eased = progress * progress * (3 - 2 * progress)
            return zip(from, to).map { old, new in old + (new - old) * eased }
        }
    }

    private let labels: [Label]
    var focusAmounts: [CGFloat] { labels.map { $0.focused ? 1 : 0 } }
    var width: CGFloat { width(for: focusAmounts) }
    let accessibilityValue: String

    init(_ presentation: StopwatchPresentation) {
        let visible = presentation.readings.filter(\.canReset)
        let multiple = visible.count > 1
        labels = visible.map { reading in
            let name = multiple && !reading.name.isEmpty ? reading.name + ":" : ""
            let nameWidth = (name as NSString).size(withAttributes: [.font: Self.nameFont]).width
            let timeWidth = (reading.time.compact as NSString).size(withAttributes: [.font: Self.timeFont]).width
            return Label(id: reading.id, name: name, time: reading.time.compact, state: State(reading),
                         focused: multiple && reading.id == presentation.focus,
                         nameWidth: ceil(nameWidth), timeWidth: ceil(timeWidth))
        }
        accessibilityValue = visible.isEmpty ? "待开始，打开秒表面板" : presentation.readings.enumerated().compactMap { index, reading -> String? in
            guard reading.canReset else { return nil }
            let name = reading.name.isEmpty ? "秒表\(index + 1)" : reading.name
            let focus = multiple && reading.id == presentation.focus ? "，快捷键焦点" : ""
            return "\(name)，\(reading.seconds) 秒，\(State(reading).description)\(focus)"
        }.joined(separator: "；")
    }

    private func width(for amounts: [CGFloat]) -> CGFloat {
        guard !labels.isEmpty else { return 16 }
        let badges = zip(labels, amounts).reduce(CGFloat.zero) { $0 + $1.0.width(focus: $1.1) }
        return ceil(badges + CGFloat(labels.count - 1) * Self.gap)
    }

    func hasSameLabels(as other: StopwatchStatusFace?) -> Bool { labels == other?.labels }

    func sharesTimerOrder(with other: StopwatchStatusFace) -> Bool {
        labels.map(\.id) == other.labels.map(\.id)
    }

    func image(focusAmounts: [CGFloat]? = nil) -> NSImage {
        let amounts = focusAmounts ?? self.focusAmounts
        return NSImage(size: NSSize(width: width(for: amounts), height: 20), flipped: false) { bounds in
            if labels.isEmpty {
                let symbol = NSImage(systemSymbolName: "stopwatch", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [.labelColor]))
                symbol?.draw(in: NSRect(x: 0, y: bounds.midY - 8, width: 16, height: 16))
                return true
            }
            drawLabels(at: 0, midY: bounds.midY, focusAmounts: amounts)
            return true
        }
    }

    private func drawLabels(at origin: CGFloat, midY: CGFloat, focusAmounts: [CGFloat]) {
        var x = origin
        for (label, amount) in zip(labels, focusAmounts) {
            let extra = Self.focusMarkerSize.width * amount
            let box = NSRect(x: x, y: midY - Self.height / 2, width: label.width(focus: amount), height: Self.height)
            let shape = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
            let fill: NSColor
            let foreground: NSColor
            switch label.state {
            case .running:
                fill = NSColor(srgbRed: 0.29, green: 0.85, blue: 0.48, alpha: 0.96)
                foreground = NSColor(srgbRed: 0.04, green: 0.17, blue: 0.09, alpha: 1)
            case .paused:
                fill = NSColor(srgbRed: 1, green: 0.79, blue: 0.28, alpha: 0.96)
                foreground = NSColor(srgbRed: 0.20, green: 0.13, blue: 0.02, alpha: 1)
            }
            fill.setFill()
            shape.fill()
            if amount > 0 {
                let size = Self.focusMarkerSize
                let marker = NSRect(x: box.minX + Self.padding - 2, y: midY - size.height / 2,
                                    width: size.width, height: size.height)
                foreground.withAlphaComponent(amount).setFill()
                NSBezierPath(roundedRect: marker, xRadius: size.width / 2, yRadius: size.width / 2).fill()
            }
            let startX = x + Self.padding + extra
            let nameSpace = label.nameWidth * amount
            if nameSpace > 0 {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: NSRect(x: startX, y: box.minY, width: nameSpace, height: box.height)).addClip()
                let name = NSAttributedString(string: label.name, attributes: [
                    .font: Self.nameFont, .foregroundColor: foreground.withAlphaComponent(amount)
                ])
                name.draw(at: NSPoint(x: startX, y: midY - name.size().height / 2))
                NSGraphicsContext.restoreGraphicsState()
            }
            let time = NSAttributedString(string: label.time, attributes: [.font: Self.timeFont, .foregroundColor: foreground])
            time.draw(at: NSPoint(x: startX + nameSpace, y: midY - time.size().height / 2))
            x = box.maxX + Self.gap
        }
    }
}
