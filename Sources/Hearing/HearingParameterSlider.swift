import SwiftUI

struct HearingSliderMark {
    let value: Double
    let title: String
    let help: String
}

struct HearingParameterSlider: NSViewRepresentable {
    let name: String
    @Binding var value: Double
    let readout: String
    let range: ClosedRange<Double>
    let step: Double
    let marks: [HearingSliderMark]
    let help: String?
    let tint: Color

    func makeNSView(context: Context) -> HearingSliderControl {
        HearingSliderControl(name: name, range: range, step: step, marks: marks, help: help)
    }

    func updateNSView(_ view: HearingSliderControl, context: Context) {
        view.slider.doubleValue = value
        view.slider.cell?.setAccessibilityValueDescription(readout)
        view.slider.trackFillColor = NSColor(tint)
        view.onChange = { if value != $0 { value = $0 } }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HearingSliderControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320, height: nsView.intrinsicContentSize.height)
    }
}

final class HearingSliderControl: NSView {
    let slider = HearingFineSlider()
    private let trackRegion = PanelControlRegion.Marker()
    private let marks: [HearingSliderMark]
    private var buttons: [NSButton] = []
    var onChange: ((Double) -> Void)?

    init(name: String, range: ClosedRange<Double>, step: Double, marks: [HearingSliderMark], help: String?) {
        self.marks = marks
        super.init(frame: .zero)
        slider.cell = HearingFineSliderCell()
        slider.controlSize = .small
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.step = step
        slider.numberOfTickMarks = 0
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(changeValue)
        slider.toolTip = help
        slider.cell?.setAccessibilityLabel(name)
        // AppKit can deliver track clicks to an internal subview of NSSlider.
        // Protect the track from panel dragging, leaving the space beside the labels draggable.
        addSubview(trackRegion)
        addSubview(slider)

        for (index, mark) in marks.enumerated() {
            let button = NSButton(title: mark.title, target: self, action: #selector(chooseMark))
            button.tag = index
            button.isBordered = false
            button.font = .systemFont(ofSize: 10)
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = mark.help
            button.cell?.setAccessibilityLabel("\(name)，\(mark.title)")
            button.cell?.setAccessibilityHelp(mark.help)
            buttons.append(button)
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: slider.intrinsicContentSize.height + 20)
    }

    override func layout() {
        super.layout()
        slider.frame = NSRect(x: 0, y: 0, width: bounds.width, height: slider.intrinsicContentSize.height)
        trackRegion.frame = slider.frame
        for (index, button) in buttons.enumerated() {
            let width = min(bounds.width, max(34, ceil(button.intrinsicContentSize.width) + 4))
            let left = min(bounds.width - width, max(0, markX(at: index) - width / 2))
            button.frame = NSRect(x: left, y: slider.frame.maxY + 4, width: width, height: 16)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.secondaryLabelColor.setFill()
        for index in marks.indices {
            let rect = NSRect(x: markX(at: index) - 0.5, y: slider.frame.maxY, width: 1, height: 4)
            NSBezierPath(roundedRect: rect, xRadius: 0.5, yRadius: 0.5).fill()
        }
    }

    // The reference line follows the center of the native thumb, including at each endpoint.
    private func markX(at index: Int) -> CGFloat {
        guard let cell = slider.cell as? NSSliderCell else { return bounds.midX }
        let bar = cell.barRect(flipped: slider.isFlipped)
        let inset = cell.knobRect(flipped: slider.isFlipped).width / 2
        let fraction = (marks[index].value - slider.minValue) / (slider.maxValue - slider.minValue)
        return bar.minX + inset + max(0, bar.width - 2 * inset) * fraction
    }

    @objc private func chooseMark(_ button: NSButton) {
        slider.doubleValue = marks[button.tag].value
        changeValue()
    }

    @objc private func changeValue() {
        let value = slider.steppedValue()
        slider.doubleValue = value
        onChange?(value)
    }
}

final class HearingFineSlider: NSSlider {
    var step: Double = 1

    // Use the same fine grid for dragging, keyboard and accessibility adjustments.
    func steppedValue(offset: Int = 0) -> Double {
        let stepsPerUnit = 1 / step
        let index = (doubleValue * stepsPerUnit).rounded() + Double(offset)
        return min(maxValue, max(minValue, index / stepsPerUnit))
    }

    fileprivate func adjust(_ offset: Int) -> Bool {
        doubleValue = steppedValue(offset: offset)
        return sendAction(action, to: target)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 125: _ = adjust(-1)
        case 124, 126: _ = adjust(1)
        default: super.keyDown(with: event)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// AppKit exposes the cell as the slider in the accessibility tree.
private final class HearingFineSliderCell: NSSliderCell {
    override func accessibilityPerformIncrement() -> Bool { (controlView as? HearingFineSlider)?.adjust(1) ?? false }
    override func accessibilityPerformDecrement() -> Bool { (controlView as? HearingFineSlider)?.adjust(-1) ?? false }
}
