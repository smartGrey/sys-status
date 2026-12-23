import AppKit

// A source owns one outline even when it contains further sources. Build it
// from line fragments, never from the dirty rect or the deepest text attribute.
struct PromptReferenceShape {
    static let radius: CGFloat = 11
    let path: CGPath
    let start: CGRect
    let end: CGRect

    init(rows: [CGRect], standalone: Bool, depth: Int) {
        let inset: CGFloat = depth == 0 ? 1 : (depth == 1 ? 1.75 : 3)
        let left = rows.map(\.minX).min()!
        let right = rows.map(\.maxX).max()!
        let top = rows[0].minY + inset
        let bottom = rows.last!.maxY - inset
        let first = standalone ? left : rows[0].minX
        let last = standalone ? right : rows.last!.maxX
        let next = rows[0].maxY
        let previous = rows.last!.minY
        start = CGRect(x: first, y: top, width: right - first, height: min(next, bottom) - top)
        end = CGRect(x: left, y: max(top, previous), width: last - left, height: bottom - max(top, previous))
        let radius = Self.radius
        let outline = CGMutablePath()
        if first == left && last == right {
            outline.addRoundedRect(in: CGRect(x: left, y: top, width: right-left, height: bottom-top),
                                   cornerWidth: radius, cornerHeight: radius)
        } else if rows.count == 2 && first >= last {
            // The first and last partial lines have no horizontal overlap.
            // Connecting them would cover unrelated text on the same lines.
            // Core Graphics closes the two subpaths for filling and clipping,
            // leaving the straight wrap edges unpainted when stroking.
            func cap(from x: CGFloat, to edge: CGFloat, in rect: CGRect) {
                let r = min(radius, rect.height / 2, rect.width)
                outline.move(to: CGPoint(x: x, y: rect.minY))
                outline.addArc(tangent1End: CGPoint(x: edge, y: rect.minY),
                               tangent2End: CGPoint(x: edge, y: rect.maxY), radius: r)
                outline.addArc(tangent1End: CGPoint(x: edge, y: rect.maxY),
                               tangent2End: CGPoint(x: x, y: rect.maxY), radius: r)
                outline.addLine(to: CGPoint(x: x, y: rect.maxY))
            }
            cap(from: right, to: first, in: start)
            cap(from: left, to: last, in: end)
        } else {
            var corners = [CGPoint(x: first, y: top), CGPoint(x: right, y: top)]
            if last < right {
                corners += [CGPoint(x: right, y: previous), CGPoint(x: last, y: previous)]
            }
            corners += [CGPoint(x: last, y: bottom), CGPoint(x: left, y: bottom)]
            if first > left {
                corners += [CGPoint(x: left, y: next), CGPoint(x: first, y: next)]
            }
            // Round the outside of the stepped contour without rounding every
            // line or cutting gaps into an interior seam.
            let h = min(radius, (right - first) / 2)
            outline.move(to: CGPoint(x: first + h, y: top))
            for i in 1...corners.count {
                let a = corners[i-1], b = corners[i % corners.count], c = corners[(i+1) % corners.count]
                let r = min(radius, (abs(b.x-a.x) + abs(b.y-a.y)) / 2, (abs(c.x-b.x) + abs(c.y-b.y)) / 2)
                outline.addArc(tangent1End: b, tangent2End: c, radius: r)
            }
            outline.closeSubpath()
        }
        path = outline
    }

    func paint(in context: CGContext, nested: Bool, active: Bool) {
        if !nested {
            context.setFillColor(PromptInk.paper.cgColor)
            context.addPath(path)
            context.fillPath()
        }
        if active {
            context.setFillColor(PromptInk.hover.cgColor)
            context.addPath(path)
            context.fillPath()
        }
        guard nested else { return }
        // Clip the accent strokes to the two ends of the same path as the
        // hover fill. Horizontal edges are deliberately much finer.
        context.setStrokeColor(PromptInk.edge.withAlphaComponent(0.21).cgColor)
        context.setLineWidth(0.75)
        context.addPath(path)
        context.strokePath()
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: [
            CGRect(x: start.minX - 1, y: start.minY, width: Self.radius + 1, height: start.height),
            CGRect(x: end.maxX - Self.radius, y: end.minY, width: Self.radius + 1, height: end.height)
        ])
        context.setStrokeColor(PromptInk.edge.withAlphaComponent(0.45).cgColor)
        context.setLineWidth(0.95)
        context.addPath(path)
        context.strokePath()
    }
}

extension PromptLayoutManager {
    func contour(for run: PromptReferenceRun) -> PromptReferenceShape? {
        guard let container = textContainers.first, let storage = textStorage,
              run.range.length > 0, NSMaxRange(run.range) <= storage.length else { return nil }
        if contourWidth != container.containerSize.width {
            contours.removeAll(keepingCapacity: true)
            contourWidth = container.containerSize.width
        }
        if let shape = contours[run.range] { return shape }
        let string = storage.string as NSString
        func isBreak(_ n: Int) -> Bool {
            n < 0 || n >= string.length || UnicodeScalar(string.character(at: n)).map(CharacterSet.newlines.contains) == true
        }
        let whole = isBreak(run.range.location - 1)
        let stop = NSMaxRange(run.range)
        let standalone = whole && (isBreak(stop) || isBreak(stop - 1))
        let span = glyphRange(forCharacterRange: run.range, actualCharacterRange: nil)
        var rows = [CGRect]()
        enumerateLineFragments(forGlyphRange: span) { line, used, _, glyphs, _ in
            let part = NSIntersectionRange(glyphs, span)
            guard part.length > 0 else { return }
            var start = max(container.lineFragmentPadding, used.minX), end = used.maxX
            if part.location != glyphs.location || NSMaxRange(part) != NSMaxRange(glyphs) {
                var fragment = CGRect.null
                self.enumerateEnclosingRects(forGlyphRange: part,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                    fragment = fragment.union(rect)
                }
                if !fragment.isNull {
                    start = max(start, fragment.minX)
                    end = min(end, fragment.maxX)
                }
            }
            rows.append(CGRect(x: start, y: line.minY, width: max(0, end - start), height: line.height))
        }
        guard !rows.isEmpty else { return nil }
        let shape = PromptReferenceShape(rows: rows, standalone: standalone, depth: run.ref.depth)
        contours[run.range] = shape
        return shape
    }

    func drawReferences(in glyphs: NSRange, at origin: NSPoint) {
        guard !references.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        let chars = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        var clipped = false
        for run in references {
            if run.range.location >= NSMaxRange(chars) { break }
            guard NSIntersectionRange(chars, run.range).length > 0, let shape = contour(for: run) else { continue }
            if run.ref.depth == 0 {
                if clipped { context.restoreGState() }
                context.saveGState()
                context.addPath(shape.path)
                context.clip()
                clipped = true
            }
            shape.paint(in: context, nested: run.ref.depth > 0, active: hover.map { $0 == run.range } ?? matched.contains(run.range))
        }
        if clipped { context.restoreGState() }
        context.restoreGState()
    }
}
