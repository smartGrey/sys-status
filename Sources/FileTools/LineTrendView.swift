import AppKit

@MainActor
final class LineTrendView: NSView {
    private struct PlotImage {
        let image: NSImage
        let scale: CGFloat
        let appearance: NSAppearance.Name
        let accent: NSColor
    }

    private var points: [GitLineTrend.Point] = []
    private var times: [TimeInterval] = []
    private var ceiling = 1.0
    private var tickCount = 1
    private var tracking: NSTrackingArea?
    private var mouseIndex: Int?
    private var keyboardIndex: Int?
    private var plotImage: PlotImage?
    private let axisFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { bounds.fill() }

    func show(_ trend: GitLineTrend) {
        plotImage = nil
        points = trend.points.reversed()
        times = []
        // Clock errors can put a child before its parent. Keep the branch order and
        // show the recorded date in the readout, even if the marks share an x position.
        for point in points {
            let time = point.date.timeIntervalSince1970
            times.append(max(times.last ?? time, time))
        }
        let peak = Double(points.map(\.lines).max() ?? 0)
        let target = max(1, peak / 3)
        let magnitude = pow(10, floor(log10(target)))
        let interval = [1.0, 2, 5, 10].map { $0 * magnitude }.first { $0 >= target } ?? magnitude * 10
        tickCount = max(1, Int(ceil(peak / interval)))
        ceiling = interval * Double(tickCount)
        mouseIndex = nil
        keyboardIndex = nil
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("已提交行数趋势，\(trend.branch)，\(points.count) 次提交。使用左右方向键查看。")
        updateReadout()
    }

    private var plottingRect: NSRect {
        let labelWidth = (ceiling.formatted(.number.precision(.fractionLength(0))) as NSString)
            .size(withAttributes: [.font: axisFont]).width
        let left = ceil(labelWidth) + 8
        return NSRect(x: left, y: 22, width: max(1, bounds.width - left - 5), height: max(1, bounds.height - 31))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { track(event) }
    override func mouseMoved(with event: NSEvent) { track(event) }
    override func mouseExited(with event: NSEvent) {
        mouseIndex = nil
        updateReadout()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        track(event)
    }

    override func resignFirstResponder() -> Bool {
        keyboardIndex = nil
        updateReadout()
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        let left = event.specialKey == .leftArrow
        guard left || event.specialKey == .rightArrow, !points.isEmpty else {
            super.keyDown(with: event)
            return
        }
        let index = keyboardIndex ?? mouseIndex ?? points.count - 1
        mouseIndex = nil
        keyboardIndex = max(0, min(points.count - 1, index + (left ? -1 : 1)))
        updateReadout()
    }

    private func track(_ event: NSEvent) {
        let plot = plottingRect
        let mouse = convert(event.locationInWindow, from: nil)
        let index = plot.insetBy(dx: -3, dy: -3).contains(mouse) ? commitIndex(at: mouse.x, in: plot) : nil
        guard index != mouseIndex else { return }
        mouseIndex = index
        updateReadout()
    }

    private func commitIndex(at offset: CGFloat, in plot: NSRect) -> Int? {
        guard !times.isEmpty else { return nil }
        var low = 0
        var high = times.count
        while low < high {
            let middle = low + (high - low) / 2
            if x(for: times[middle], in: plot) <= offset + 0.5 { low = middle + 1 }
            else { high = middle }
        }
        return max(0, low - 1)
    }

    private func updateReadout() {
        setAccessibilityValue((mouseIndex ?? keyboardIndex).map { readout(for: points[$0]) })
        needsDisplay = true
    }

    private func readout(for point: GitLineTrend.Point) -> String {
        let date = point.date.formatted(.dateTime.year().month().day().hour().minute())
        let delta = point.delta.map { ($0 > 0 ? "+" : "") + $0.formatted() + " 行" } ?? "增减未知"
        return "\(date) · \(point.lines.formatted()) 行 · \(delta)"
    }

    private func x(for time: TimeInterval, in rect: NSRect) -> CGFloat {
        guard let start = times.first, let end = times.last, end > start else { return rect.midX }
        return rect.minX + CGFloat((time - start) / (end - start)) * rect.width
    }

    private func position(of index: Int, in rect: NSRect) -> NSPoint {
        NSPoint(x: x(for: times[index], in: rect), y: rect.minY + rect.height * Double(points[index].lines) / ceiling)
    }

    private func drawCurve(in plot: NSRect) {
        let accent = NSColor.controlAccentColor
        let first = position(of: 0, in: plot)
        var vertices = [first]
        var distances: [CGFloat] = [0]
        var landings: [CGFloat] = [0]
        var previous = first
        for index in points.indices.dropFirst() {
            let point = position(of: index, in: plot)
            for next in [NSPoint(x: point.x, y: previous.y), point] {
                let last = vertices[vertices.count - 1]
                let length = abs(next.x - last.x) + abs(next.y - last.y)
                if length > 0 {
                    vertices.append(next)
                    distances.append(distances[distances.count - 1] + length)
                }
            }
            landings.append(distances[distances.count - 1])
            previous = point
        }

        let lineWidth: CGFloat = 1.5
        let halfMark: CGFloat = 2
        guard let end = distances.last, end > 0 else {
            let mark = NSBezierPath()
            mark.lineWidth = lineWidth
            accent.setStroke()
            mark.move(to: NSPoint(x: first.x - halfMark, y: first.y))
            mark.line(to: NSPoint(x: first.x + halfMark, y: first.y))
            mark.stroke()
            return
        }

        let line = NSBezierPath()
        line.lineWidth = lineWidth
        line.move(to: first)
        for vertex in vertices.dropFirst() { line.line(to: vertex) }
        (accent.blended(withFraction: 0.55, of: .windowBackgroundColor) ?? .secondaryLabelColor).setStroke()
        line.stroke()

        // Measure along the staircase so color follows both its horizontal and
        // vertical segments. Nearby commits share the overlapping part of the stroke.
        var ranges: [ClosedRange<CGFloat>] = []
        for landing in landings {
            let range = max(0, landing - halfMark)...min(end, landing + halfMark)
            if let last = ranges.last, last.upperBound >= range.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound...range.upperBound
            } else {
                ranges.append(range)
            }
        }
        let marks = NSBezierPath()
        marks.lineWidth = lineWidth
        var edge = 1
        func point(at distance: CGFloat) -> NSPoint {
            let from = vertices[edge - 1], to = vertices[edge]
            let fraction = (distance - distances[edge - 1]) / (distances[edge] - distances[edge - 1])
            return NSPoint(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction)
        }
        for range in ranges {
            while distances[edge] < range.lowerBound { edge += 1 }
            marks.move(to: point(at: range.lowerBound))
            while distances[edge] < range.upperBound {
                marks.line(to: vertices[edge])
                edge += 1
            }
            marks.line(to: point(at: range.upperBound))
        }
        accent.setStroke()
        marks.stroke()
    }

    private func drawStaticPlot(in plot: NSRect, start: TimeInterval, end: TimeInterval) {
        let labels: [NSAttributedString.Key: Any] = [.font: axisFont, .foregroundColor: NSColor.secondaryLabelColor]
        NSColor.separatorColor.setStroke()
        for index in 0...tickCount {
            let portion = Double(index) / Double(tickCount)
            let y = plot.minY + plot.height * portion
            let title = (ceiling * portion).formatted(.number.precision(.fractionLength(0))) as NSString
            let size = title.size(withAttributes: labels)
            title.draw(at: NSPoint(x: plot.minX - size.width - 7, y: y - size.height / 2), withAttributes: labels)
            NSBezierPath.strokeLine(from: NSPoint(x: plot.minX, y: y), to: NSPoint(x: plot.maxX, y: y))
        }
        let fractions: [Double] = start == end ? [0.5] : plot.width >= 360 ? [0, 0.5, 1] : [0, 1]
        let dateStyle = end - start < 86_400 ? Date.FormatStyle.dateTime.month().day().hour().minute()
            : end - start > 300 * 86_400 ? .dateTime.year().month().day() : .dateTime.month().day()
        for fraction in fractions {
            let label = Date(timeIntervalSince1970: start + (end - start) * fraction).formatted(dateStyle) as NSString
            let width = label.size(withAttributes: labels).width
            let location = plot.minX + plot.width * fraction
            let origin = max(plot.minX, min(plot.maxX - width, location - width / 2))
            label.draw(at: NSPoint(x: origin, y: 4), withAttributes: labels)
        }
        drawCurve(in: plot)
    }

    private func cachedPlot(in plot: NSRect, start: TimeInterval, end: TimeInterval) -> NSImage? {
        let size = bounds.size
        let scale = window?.backingScaleFactor ?? 1
        let appearance = effectiveAppearance.name
        let accent = NSColor.controlAccentColor
        if let plotImage, plotImage.image.size == size, plotImage.scale == scale,
           plotImage.appearance == appearance, plotImage.accent == accent {
            return plotImage.image
        }
        guard size.width > 0, size.height > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width * scale)),
                                            pixelsHigh: Int(ceil(size.height * scale)), bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(bitmap.pixelsWide) / size.width,
                                  y: CGFloat(bitmap.pixelsHigh) / size.height)
        context.cgContext.clear(NSRect(origin: .zero, size: size))
        drawStaticPlot(in: plot, start: start, end: end)
        NSGraphicsContext.restoreGraphicsState()
        bitmap.size = size
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        plotImage = PlotImage(image: image, scale: scale, appearance: appearance, accent: accent)
        return image
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let start = times.first, let end = times.last else { return }
        let plot = plottingRect
        if let image = cachedPlot(in: plot, start: start, end: end) { image.draw(in: bounds) }
        else { drawStaticPlot(in: plot, start: start, end: end) }

        let selected = (mouseIndex ?? keyboardIndex).map { position(of: $0, in: plot) }
        if let selected {
            NSColor.secondaryLabelColor.withAlphaComponent(0.45).setStroke()
            NSBezierPath.strokeLine(from: NSPoint(x: selected.x, y: plot.minY), to: NSPoint(x: selected.x, y: plot.maxY))
        }
        guard let index = mouseIndex ?? keyboardIndex, let point = selected else { return }
        let title = readout(for: points[index]) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11),
                                                         .foregroundColor: NSColor.labelColor]
        let size = title.size(withAttributes: attributes)
        let width = min(bounds.width, size.width + 12)
        let x = point.x + width + 9 <= bounds.maxX ? point.x + 9 : max(bounds.minX, point.x - width - 9)
        let height = size.height + 6
        let rect = NSRect(x: x, y: min(bounds.maxY - height, max(plot.minY, point.y - height / 2)),
                          width: width, height: height)
        let bubble = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        NSColor.windowBackgroundColor.setFill()
        bubble.fill()
        NSColor.separatorColor.setStroke()
        bubble.stroke()
        title.draw(in: rect.insetBy(dx: 6, dy: 3), withAttributes: attributes)
    }
}
