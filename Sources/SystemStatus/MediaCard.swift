import SwiftUI

struct MediaCard: View {
    let reading: MediaReading

    var body: some View {
        let peak = reading.peak
        VStack(spacing: 0) {
            ForEach(MediaEngine.allCases, id: \.self) { engine in
                let rate = reading.samples.last?.rates[engine]
                let detail = rate.map {
                    "读取 \(MediaRate.display($0.read)) · 写入 \(MediaRate.display($0.written))"
                } ?? (reading.samples.count < 2 ? "采样中…" : "读写速率不可用")
                HStack(spacing: 9) {
                    HStack(spacing: 2) {
                        Text(engine.rawValue).font(.system(size: 11, weight: .medium))
                        Spacer(minLength: 0)
                        if let count = reading.counts[engine] {
                            Text("× \(count)").font(SystemPanelLayout.detailFont).foregroundStyle(.secondary)
                        }
                    }.frame(width: 78)
                    trend(engine, peak: peak)
                    value(rate).frame(width: 70, alignment: .trailing)
                }
                .frame(height: 22)
                .lineLimit(1)
                .contentShape(Rectangle())
                .help(detail)
                .accessibilityElement(children: .combine)
                .accessibilityHint(detail)
            }
        }
    }

    private func value(_ rate: MediaRate?) -> some View {
        let parts = rate.map { MediaRate.parts($0.total) }
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(parts?.number ?? "—").font(.system(size: 12, weight: .medium)).monospacedDigit()
            if let parts {
                Text(parts.unit).font(SystemPanelLayout.detailFont).foregroundStyle(.secondary)
            }
        }.minimumScaleFactor(0.8)
    }

    private func trend(_ engine: MediaEngine, peak: Double) -> some View {
        Canvas { context, size in
            let bottom = size.height - 1
            var axis = Path()
            axis.move(to: CGPoint(x: 0, y: bottom))
            axis.addLine(to: CGPoint(x: size.width, y: bottom))
            context.stroke(axis, with: .color(.secondary.opacity(0.25)), lineWidth: 0.6)
            guard let end = reading.samples.last?.time else { return }
            var points: [CGPoint] = []
            func drawSegment() {
                guard let first = points.first, let last = points.last else { return }
                if points.count == 1 {
                    context.fill(Path(ellipseIn: CGRect(x: first.x - 1, y: first.y - 1, width: 2, height: 2)), with: .color(.teal))
                    return
                }
                var path = Path()
                path.addLines(points)
                let tint = points.contains { $0.y < bottom - 0.25 } ? Color.teal : .secondary.opacity(0.45)
                context.stroke(path, with: .color(tint), style: StrokeStyle(lineWidth: 1.3, lineJoin: .round))
                path.addLine(to: CGPoint(x: last.x, y: bottom))
                path.addLine(to: CGPoint(x: first.x, y: bottom))
                context.fill(path, with: .color(tint.opacity(0.13)))
            }
            for sample in reading.samples {
                guard let rate = sample.rates[engine] else {
                    drawSegment()
                    points.removeAll(keepingCapacity: true)
                    continue
                }
                let x = (size.width - 1) * (1 - (end - sample.time) / MediaReading.duration)
                points.append(CGPoint(x: x, y: bottom - (bottom - 1) * rate.total / peak))
            }
            drawSegment()
        }.frame(height: 17).accessibilityHidden(true)
    }
}
