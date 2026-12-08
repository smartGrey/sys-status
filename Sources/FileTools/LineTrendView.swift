import AppKit

@MainActor
final class LineTrendView: NSView {
    private struct PlotImage {
        let image: NSImage
        let scale: CGFloat
        let appearance: NSAppearance.Name
        let accent: NSColor
    }

    private var points: ArraySlice<GitLineTrend.Point> = []
    private var times: ArraySlice<Date> = []
    private var dates: DateInterval?
    private var calendar = Calendar.current
    private var carry: Int?
    private(set) var lineRange: ClosedRange<Double> = 0...1
    private var tracking: NSTrackingArea?
    private var mouseIndex: Int?
    private var keyboardIndex: Int?
    private var plotImage: PlotImage?
    private let axisFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { bounds.fill() }

    func show(_ timeline: TrendTimeline, window: TrendTimeline.Window, fullHistory: Bool, dragging: Bool) {
        plotImage = nil
        points = timeline.points[window.commits]
        times = timeline.times[window.commits]
        dates = window.dates
        calendar = timeline.calendar
        let first = window.commits.lowerBound
        carry = first > 0 && times.first != window.dates.start ? timeline.points[first - 1].lines : nil
        var minimum = carry ?? points.first?.lines ?? 0
        var maximum = minimum
        for point in points {
            minimum = min(minimum, point.lines)
            maximum = max(maximum, point.lines)
        }
        let low = Double(minimum), high = Double(maximum)
        let span = fullHistory ? high : high - low
        let padding = span > 0 ? span * 0.05 : max(1, high * 0.01)
        let bottom = fullHistory ? 0 : floor(max(0, low - padding))
        let top = max(1, ceil(high + padding))
        if dragging {
            let expandedLow = low < lineRange.lowerBound ? bottom : lineRange.lowerBound
            let expandedHigh = high > lineRange.upperBound ? top : lineRange.upperBound
            lineRange = expandedLow...expandedHigh
        } else {
            lineRange = bottom...top
        }
        mouseIndex = nil
        keyboardIndex = nil
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("已提交行数趋势，\(timeline.branch)，\(points.count) 次提交。使用左右方向键查看。")
        let baseline = carry.map { "。区间开始时为 \($0.formatted()) 行" } ?? ""
        setAccessibilityHelp("纵轴从 \(lineRange.lowerBound.formatted()) 到 \(lineRange.upperBound.formatted()) 行" + baseline)
        updateReadout()
    }

    private func y(for lines: Double, in rect: NSRect) -> CGFloat {
        let portion = (lines - lineRange.lowerBound) / (lineRange.upperBound - lineRange.lowerBound)
        return rect.minY + portion * rect.height
    }

    private var plottingRect: NSRect {
        let labelWidth = (lineRange.upperBound.formatted(.number.precision(.fractionLength(0))) as NSString)
            .size(withAttributes: [.font: axisFont]).width
        let left = ceil(labelWidth) + 8
        let bottomInset: CGFloat = 22
        let topInset: CGFloat = 2
        return NSRect(x: left, y: bottomInset, width: max(1, bounds.width - left - 5),
                      height: max(1, bounds.height - bottomInset - topInset))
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
        let index = keyboardIndex ?? mouseIndex ?? points.endIndex - 1
        mouseIndex = nil
        keyboardIndex = max(points.startIndex, min(points.endIndex - 1, index + (left ? -1 : 1)))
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
        var low = times.startIndex
        var high = times.endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if x(for: times[middle].timeIntervalSince1970, in: plot) <= offset + 0.5 { low = middle + 1 }
            else { high = middle }
        }
        return low > times.startIndex ? low - 1 : nil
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
        guard let dates else { return rect.midX }
        let start = dates.start.timeIntervalSince1970, end = dates.end.timeIntervalSince1970
        return rect.minX + CGFloat((time - start) / (end - start)) * rect.width
    }

    private func position(of index: Int, in rect: NSRect) -> NSPoint {
        NSPoint(x: x(for: times[index].timeIntervalSince1970, in: rect), y: y(for: Double(points[index].lines), in: rect))
    }

    private func drawCurve(in plot: NSRect) {
        let accent = NSColor.controlAccentColor
        let first: NSPoint
        if let carry {
            first = NSPoint(x: plot.minX, y: y(for: Double(carry), in: plot))
        } else if !points.isEmpty {
            first = position(of: points.startIndex, in: plot)
        } else { return }
        var vertices = [first]
        var distances: [CGFloat] = [0]
        var landings: [CGFloat] = []
        func append(_ point: NSPoint) {
            let last = vertices[vertices.count - 1]
            let length = abs(point.x - last.x) + abs(point.y - last.y)
            if length > 0 {
                vertices.append(point)
                distances.append(distances[distances.count - 1] + length)
            }
        }
        forEachDrawnCommit(in: plot) { index in
            let point = position(of: index, in: plot)
            append(NSPoint(x: point.x, y: vertices[vertices.count - 1].y))
            append(point)
            landings.append(distances[distances.count - 1])
        }
        append(NSPoint(x: plot.maxX, y: vertices[vertices.count - 1].y))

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

    // Keep first, last and both extrema per screen pixel on dense histories.
    // Hover and keyboard navigation still use every underlying commit.
    private func forEachDrawnCommit(in plot: NSRect, _ visit: (Int) -> Void) {
        let scale = window?.backingScaleFactor ?? 1
        guard points.count > Int(plot.width * scale) * 4 else {
            points.indices.forEach(visit)
            return
        }
        var index = points.startIndex
        while index < points.endIndex {
            let first = index
            let pixel = floor(x(for: times[first].timeIntervalSince1970, in: plot) * scale)
            var lowest = first, highest = first
            index += 1
            while index < points.endIndex, floor(x(for: times[index].timeIntervalSince1970, in: plot) * scale) == pixel {
                if points[index].lines < points[lowest].lines { lowest = index }
                if points[index].lines > points[highest].lines { highest = index }
                index += 1
            }
            visit(first)
            let last = index - 1
            for i in [min(lowest, highest), max(lowest, highest)] where i > first && i < last { visit(i) }
            if last != first { visit(last) }
        }
    }

    private func drawStaticPlot(in plot: NSRect) {
        let labels: [NSAttributedString.Key: Any] = [.font: axisFont, .foregroundColor: NSColor.secondaryLabelColor]
        NSColor.separatorColor.setStroke()
        let target = max(1, (lineRange.upperBound - lineRange.lowerBound) / 5)
        let magnitude = pow(10, floor(log10(target)))
        let steps = [1.0, 2, 2.5, 5, 10].map { ceil($0 * magnitude) }
        let step = steps.min { abs($0 - target) < abs($1 - target) } ?? 1
        let firstTick = ceil(lineRange.lowerBound / step) * step
        if firstTick > lineRange.lowerBound {
            NSBezierPath.strokeLine(from: NSPoint(x: plot.minX, y: plot.minY), to: NSPoint(x: plot.maxX, y: plot.minY))
        }
        for value in stride(from: firstTick, through: lineRange.upperBound, by: step) {
            let y = y(for: value, in: plot)
            let title = value.formatted(.number.precision(.fractionLength(0))) as NSString
            let size = title.size(withAttributes: labels)
            let labelY = min(y - size.height / 2, bounds.maxY - size.height - 1)
            title.draw(at: NSPoint(x: plot.minX - size.width - 7, y: labelY), withAttributes: labels)
            NSBezierPath.strokeLine(from: NSPoint(x: plot.minX, y: y), to: NSPoint(x: plot.maxX, y: y))
        }
        if let dates {
            var lastRight = -CGFloat.infinity
            for (date, title) in dateTicks(in: dates, width: plot.width) {
                let label = title as NSString
                let width = label.size(withAttributes: labels).width
                let location = x(for: date.timeIntervalSince1970, in: plot)
                let origin = max(bounds.minX, min(bounds.maxX - width, location - width / 2))
                guard origin >= lastRight + 5 else { continue }
                NSBezierPath.strokeLine(from: NSPoint(x: location, y: plot.minY), to: NSPoint(x: location, y: plot.minY - 4))
                label.draw(at: NSPoint(x: origin, y: 3), withAttributes: labels)
                lastRight = origin + width
            }
        }
        drawCurve(in: plot)
    }

    private func dateTicks(in dates: DateInterval, width: CGFloat) -> [(Date, String)] {
        let days = calendar.dateComponents([.day], from: dates.start, to: dates.end).day ?? 1
        let slots = max(2, Int(width / 64))
        let units: [(Calendar.Component, Int, Double)] = [
            (.hour, 1, 1.0/24), (.hour, 3, 0.125), (.hour, 6, 0.25), (.hour, 12, 0.5),
            (.day, 1, 1), (.day, 2, 2), (.weekOfYear, 1, 7), (.weekOfYear, 2, 14),
            (.month, 1, 30.44), (.month, 3, 91.3), (.month, 6, 182.6), (.year, 1, 365.25)
        ]
        let desired = Double(days) / Double(slots)
        let (unit, step, _) = units.first { $0.2 >= desired && (days == 1 || $0.0 != .hour) }
            ?? (.year, max(1, Int(ceil(desired / 365.25))), 365.25)
        guard var tick = calendar.dateInterval(of: unit, for: dates.start)?.start else { return [] }
        if unit == .month || unit == .year {
            let index = calendar.component(unit, from: tick) - (unit == .month ? 1 : 0)
            tick = calendar.date(byAdding: unit, value: -(index % step), to: tick) ?? tick
        }
        var style = Date.FormatStyle.dateTime.month().day()
        if unit == .hour { style = .dateTime.hour().minute() }
        if unit == .month { style = .dateTime.year().month() }
        if unit == .year { style = .dateTime.year() }
        var ticks: [(Date, String)] = []
        while tick < dates.end {
            if tick >= dates.start { ticks.append((tick, tick.formatted(style))) }
            guard let next = calendar.date(byAdding: unit, value: step, to: tick), next > tick else { break }
            tick = next
        }
        return ticks
    }

    private func cachedPlot(in plot: NSRect) -> NSImage? {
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
        drawStaticPlot(in: plot)
        NSGraphicsContext.restoreGraphicsState()
        bitmap.size = size
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        plotImage = PlotImage(image: image, scale: scale, appearance: appearance, accent: accent)
        return image
    }

    override func draw(_ dirtyRect: NSRect) {
        guard dates != nil else { return }
        let plot = plottingRect
        if let image = cachedPlot(in: plot) { image.draw(in: bounds) }
        else { drawStaticPlot(in: plot) }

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
