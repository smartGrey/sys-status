import Foundation

enum DesktopPreviewSize: String, Codable, CaseIterable, Sendable {
    case compact, medium, roomy, large

    var title: String {
        switch self {
        case .compact: "紧凑"
        case .medium: "适中"
        case .roomy: "宽松"
        case .large: "大幅"
        }
    }

    struct Metrics {
        let imageWidth, imageHeight, textWidth, font: CGFloat
        let lines: Int
        let folderWidth, gridWidth, infoWidth: CGFloat
    }

    // Widths include card padding. Image height excludes the filename and details.
    var metrics: Metrics {
        switch self {
        case .compact:
            .init(imageWidth: 344, imageHeight: 320, textWidth: 344, font: 13, lines: 12,
                  folderWidth: 284, gridWidth: 348, infoWidth: 284)
        case .medium:
            .init(imageWidth: 480, imageHeight: 500, textWidth: 440, font: 14, lines: 16,
                  folderWidth: 324, gridWidth: 428, infoWidth: 320)
        case .roomy:
            .init(imageWidth: 600, imageHeight: 640, textWidth: 520, font: 14, lines: 20,
                  folderWidth: 360, gridWidth: 484, infoWidth: 320)
        case .large:
            .init(imageWidth: 760, imageHeight: 680, textWidth: 620, font: 15, lines: 24,
                  folderWidth: 408, gridWidth: 564, infoWidth: 320)
        }
    }
}

struct DesktopPreviewLayout: Equatable, Sendable {
    private enum Side { case right, left, oppositePointer }
    private static let edge: CGFloat = 8
    private static let gap: CGFloat = 12

    let preset: DesktopPreviewSize
    let scale: CGFloat
    let maxWidth, maxHeight: CGFloat
    private let side: Side

    init(preset: DesktopPreviewSize, group: CGRect, screen: CGRect, scale: CGFloat) {
        self.preset = preset
        self.scale = scale
        maxHeight = floor(screen.height * 0.70)
        let area = screen.insetBy(dx: Self.edge, dy: Self.edge)
        let left = floor(group.minX - Self.gap - area.minX)
        let right = floor(area.maxX - group.maxX - Self.gap)
        let wanted = max(preset.metrics.imageWidth, preset.metrics.gridWidth)
        // Decide once for the widest card so a portrait and a landscape stay on the same side.
        if max(left, right) < 240 {
            side = .oppositePointer
            maxWidth = min(wanted, max(1, floor(area.width / 2) - Self.gap))
        } else {
            side = right >= wanted || right >= left ? .right : .left
            maxWidth = min(wanted, max(left, right))
        }
    }

    var imageBounds: CGSize {
        CGSize(width: max(1, min(maxWidth, preset.metrics.imageWidth) - 20), height: max(1, min(preset.metrics.imageHeight, maxHeight - 64)))
    }

    var tileSize: CGSize {
        let width = max(1, (min(maxWidth, preset.metrics.gridWidth) - 24 - 12) / 2)
        // Allow for two captions, the selection count and an optional remainder line.
        return CGSize(width: width, height: max(1, min(floor(width * 2 / 3), floor((maxHeight - 144) / 2))))
    }

    func placement(_ size: CGSize, group: CGRect, pointer: CGPoint, anchor: CGFloat, in screen: CGRect) -> CGRect {
        let area = screen.insetBy(dx: Self.edge, dy: Self.edge)
        let w = min(size.width, area.width)
        let h = min(size.height, area.height)
        let x: CGFloat
        switch side {
        case .right: x = group.maxX + Self.gap
        case .left: x = group.minX - Self.gap - w
        case .oppositePointer: x = pointer.x < area.midX ? area.maxX - w : area.minX
        }
        return CGRect(x: max(area.minX, min(x, area.maxX - w)),
                      y: max(area.minY, min(anchor - h / 2, area.maxY - h)), width: w, height: h)
    }
}
