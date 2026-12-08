import AppKit

@MainActor
final class TrendDateRangeControl: NSView {
    private enum Part { case lower, upper, selection }
    private final class Handle: NSView {
        var step: ((Int) -> Bool)?
        override var acceptsFirstResponder: Bool { true }
        override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 2, dy: 2) }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 4, yRadius: 4).fill() }
        override func draw(_ dirtyRect: NSRect) {
            let shape = NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 4, yRadius: 4)
            NSColor.controlBackgroundColor.setFill()
            shape.fill()
            NSColor.separatorColor.setStroke()
            shape.stroke()
            NSColor.secondaryLabelColor.setStroke()
            NSBezierPath.strokeLine(from: NSPoint(x: bounds.midX, y: bounds.midY - 3),
                                    to: NSPoint(x: bounds.midX, y: bounds.midY + 3))
        }
        override func keyDown(with event: NSEvent) {
            switch event.specialKey {
            case .leftArrow: _ = step?(-1)
            case .rightArrow: _ = step?(1)
            default: super.keyDown(with: event)
            }
        }
        override func accessibilityPerformIncrement() -> Bool { step?(1) ?? false }
        override func accessibilityPerformDecrement() -> Bool { step?(-1) ?? false }
    }

    private let lower = Handle(), upper = Handle()
    private var timeline: TrendTimeline?
    private(set) var selection = 0...0
    private var drag: (part: Part, x: CGFloat, initial: ClosedRange<Int>)?
    var isDragging: Bool { drag != nil }
    var onDragEnd: (() -> Void)?
    var onChange: ((ClosedRange<Int>) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        for (handle, label) in [(lower, "起始日期"), (upper, "结束日期")] {
            addSubview(handle)
            handle.setAccessibilityElement(true)
            handle.setAccessibilityRole(.slider)
            handle.setAccessibilityLabel(label)
            handle.setAccessibilityHelp("使用左右方向键逐日调整")
            handle.focusRingType = .exterior
        }
        lower.step = { [weak self] in self?.step(.lower, by: $0) ?? false }
        upper.step = { [weak self] in self?.step(.upper, by: $0) ?? false }
        toolTip = "拖动两端选择日期，拖动中段平移。"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ timeline: TrendTimeline) {
        self.timeline = timeline
        selection = 0...timeline.lastDayOffset
        drag = nil
        refresh()
    }

    @discardableResult
    func select(_ requested: ClosedRange<Int>) -> Bool {
        guard let timeline else { return false }
        let selected = requested.clamped(to: 0...timeline.lastDayOffset)
        guard selected != selection else { return false }
        selection = selected
        refresh()
        onChange?(selection)
        return true
    }

    private func step(_ part: Part, by offset: Int) -> Bool {
        if part == .lower { return select(min(selection.lowerBound + offset, selection.upperBound)...selection.upperBound) }
        return select(selection.lowerBound...max(selection.lowerBound, selection.upperBound + offset))
    }

    private func refresh() {
        guard let timeline else { return }
        for (handle, value, limits) in [(lower, selection.lowerBound, 0...selection.upperBound),
                                        (upper, selection.upperBound, selection.lowerBound...timeline.lastDayOffset)] {
            handle.setAccessibilityMinValue(limits.lowerBound)
            handle.setAccessibilityMaxValue(limits.upperBound)
            handle.setAccessibilityValue(value)
            handle.setAccessibilityValueDescription(timeline.day(value).formatted(date: .complete, time: .omitted))
            handle.setAccessibilityEnabled(timeline.lastDayOffset > 0)
        }
        needsLayout = true
        needsDisplay = true
    }

    private var rail: NSRect { NSRect(x: 19, y: bounds.midY - 2, width: max(1, bounds.width - 38), height: 4) }
    private func position(_ day: Int) -> CGFloat {
        rail.minX + CGFloat(day) / CGFloat((timeline?.lastDayOffset ?? 0) + 1) * rail.width
    }

    override func layout() {
        super.layout()
        lower.frame = NSRect(x: position(selection.lowerBound) - 17, y: bounds.midY - 11, width: 16, height: 22)
        upper.frame = NSRect(x: position(selection.upperBound + 1) + 1, y: bounds.midY - 11, width: 16, height: 22)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSBezierPath(roundedRect: rail.insetBy(dx: -9, dy: 0), xRadius: 2, yRadius: 2).fill()
        NSColor.controlAccentColor.setFill()
        let start = position(selection.lowerBound) - 9, end = position(selection.upperBound + 1) + 9
        NSBezierPath(roundedRect: NSRect(x: start, y: rail.minY, width: end - start, height: rail.height),
                     xRadius: 2, yRadius: 2).fill()
    }

    // The parent tracks the entire drag, including when the pointer leaves the handle.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) {
        guard let timeline, timeline.lastDayOffset > 0 else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let part: Part
        if x <= lower.frame.maxX { part = .lower }
        else if x >= upper.frame.minX { part = .upper }
        else { part = .selection }
        drag = (part, x, selection)
        if part != .selection {
            let handle = part == .lower ? lower : upper
            window?.makeFirstResponder(handle)
            if x < handle.frame.minX || x > handle.frame.maxX {
                let day = Int(floor((x - rail.minX) / rail.width * CGFloat(timeline.lastDayOffset + 1)))
                _ = part == .lower ? select(min(day, selection.upperBound)...selection.upperBound)
                                   : select(selection.lowerBound...max(day, selection.lowerBound))
                drag?.initial = selection
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag, let timeline else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let offset = Int(((x - drag.x) / rail.width * CGFloat(timeline.lastDayOffset + 1)).rounded())
        let first = drag.initial.lowerBound, last = drag.initial.upperBound
        switch drag.part {
        case .lower: select(min(last, first + offset)...last)
        case .upper: select(first...max(first, last + offset))
        case .selection:
            let shift = max(-first, min(timeline.lastDayOffset - last, offset))
            select((first + shift)...(last + shift))
        }
    }
    override func mouseUp(with event: NSEvent) {
        guard drag != nil else { return }
        drag = nil
        onDragEnd?()
    }
}
