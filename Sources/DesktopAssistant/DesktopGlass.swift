import AppKit

/// A small top-down sRGB map, sampled once per wallpaper, never from the screen.
struct DesktopTones: Sendable {
    private let values: [UInt8]
    private let width = 512
    private let height: Int

    init?(_ image: CGImage) {
        height = max(1, Int(Double(image.height) * Double(width) / Double(image.width)))
        guard
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), let data = ctx.data
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        values = stride(from: 0, to: width * height * 4, by: 4).map { i in
            let rgb = 54 * Int(bytes[i]) + 183 * Int(bytes[i + 1]) + 19 * Int(bytes[i + 2])
            return UInt8(rgb >> 8)
        }
    }

    func average(_ rect: CGRect, in bounds: CGRect) -> Double {
        sample(rect, in: bounds).mean
    }

    func sample(_ rect: CGRect, in bounds: CGRect) -> DesktopLight {
        let r = rect.intersection(bounds)
        guard !r.isEmpty else { return .fallback }
        let dx = Double(width) / bounds.width
        let dy = Double(height) / bounds.height
        let left = Int((r.minX - bounds.minX) * dx)
        let right = min(width, Int(ceil((r.maxX - bounds.minX) * dx)))
        let top = Int((r.minY - bounds.minY) * dy)
        let bottom = min(height, Int(ceil((r.maxY - bounds.minY) * dy)))
        guard left < right, top < bottom else { return .fallback }
        var low: UInt8 = 255, high: UInt8 = 0
        var sum = 0
        for y in top..<bottom {
            for x in left..<right {
                let value = values[y * width + x]
                sum += Int(value)
                low = min(low, value)
                high = max(high, value)
            }
        }
        return DesktopLight(low: Double(low) / 255, mean: Double(sum) / Double((right - left) * (bottom - top) * 255),
                            high: Double(high) / 255)
    }

    static func darkText(_ value: Double, style: DesktopStyle, previous: Bool?) -> Bool {
        let amount = style.brightness / 100
        let adjusted = value * (1 - abs(amount)) + max(amount, 0)
        let opacity = style.material == .native ? 0 : style.density / 100
        let level = adjusted * (1 - opacity) + 0.086 * opacity
        return level >= (previous == nil ? 0.52 : previous == true ? 0.47 : 0.57)
    }
}

extension DesktopStyle {
    @MainActor var toneColor: NSColor {
        (brightness < 0 ? NSColor.black : NSColor.white).withAlphaComponent(abs(brightness) / 100)
    }
}

/// The opaque wallpaper stays below both the material and the interactive board.
final class DesktopBackdrop: NSView {
    var wallpaper: NSImage? { didSet { needsDisplay = true } }
    var tones: DesktopTones?
    var glassTones: DesktopTones?
    let glass = DesktopGlassPlane()
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addSubview(glass)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSGradient(starting: DesktopPalette.color(0x4A525C), ending: DesktopPalette.color(0x1F242B))?
            .draw(in: bounds, angle: 65)
        wallpaper?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// The system glass container can merge or separate adjoining cards as the board scales.
/// Independent views share the board's logical bounds instead.
final class DesktopGlassPlane: NSView {
    private(set) var cards: [String: NSGlassEffectView] = [:]
    private let clip = CAShapeLayer()
    private var tone = NSColor.clear
    private var shapes: [NSBezierPath] = []

    override func draw(_ dirtyRect: NSRect) {
        tone.setFill()
        for path in shapes where !path.isEmpty && path.bounds.intersects(dirtyRect) { path.fill() }
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func sync(_ board: DesktopBoard, style: DesktopStyle) {
        let visible =
            board.usesNativeGlass
            ? board.sections.filter {
                $0.group.id != board.draggingGroup && board.presentedFrame($0).intersects(board.boardBounds)
            } : []
        let live = Set(visible.map { $0.group.id })
        for id in cards.keys where !live.contains(id) {
            cards.removeValue(forKey: id)?.removeFromSuperview()
        }
        if !shapes.isEmpty || style.nativeBrightness != 0 {
            shapes =
                style.nativeBrightness == 0
                ? []
                : visible.map {
                    board.cardPath(board.presentedFrame($0), style: style, floating: false)
                }
            tone = style.toneColor
            needsDisplay = true
        }
        guard !visible.isEmpty else { return }
        if frame != board.frame { frame = board.frame }
        if bounds != board.bounds { bounds = board.bounds }
        let path = CGMutablePath()
        for s in visible {
            let id = s.group.id
            let glass: NSGlassEffectView
            if let existing = cards[id] {
                glass = existing
            } else {
                glass = NSGlassEffectView()
                glass.contentView = NSView()
                cards[id] = glass
                addSubview(glass)
            }
            let rect = board.presentedFrame(s)
            glass.configure(rect, style: style, floating: false, light: board.darkLabels[id] == true)
            if style.gap == 0 {
                let card = board.cardPath(rect, style: style, floating: false).cgPath
                path.addPath(
                    board.boardBounds.contains(rect)
                        ? card
                        : card.intersection(CGPath(rect: board.boardBounds, transform: nil)))
            }
        }
        if style.gap != 0 { path.addRect(board.boardBounds) }
        if layer?.mask !== clip { layer?.mask = clip }
        clip.frame = bounds
        clip.path = path
    }
}

extension NSGlassEffectView {
    fileprivate func configure(_ rect: CGRect, style settings: DesktopStyle, floating: Bool, light: Bool) {
        let variant: NSGlassEffectView.Style = settings.glass == .clear ? .clear : .regular
        let radius = settings.gap == 0 && !floating ? 0 : min(settings.radius, rect.height / 2, rect.width / 2)
        let name: NSAppearance.Name = light && settings.glass == .regular ? .aqua : .darkAqua
        if appearance?.name != name { appearance = NSAppearance(named: name) }
        if style != variant { style = variant }
        if cornerRadius != radius { cornerRadius = radius }
        if frame != rect { frame = rect }
    }
}

private final class DesktopLiftGlass: NSGlassEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class DesktopLiftContents: NSView {
    weak var board: DesktopBoard?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let board, let owner = board.controller,
            var section = board.sections.first(where: { $0.group.id == board.draggingGroup }),
            let frame = board.liftFrame
        else { return }
        section.frame = frame
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.cgContext.translateBy(x: -frame.minX, y: -frame.minY)
        board.paintSection(section, owner: owner, floating: true)
        NSGraphicsContext.restoreGraphicsState()
    }
}

extension DesktopBoard {
    var usesNativeGlass: Bool {
        !quick && backdrop != nil && controller?.displayStyle.material == .native
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    func presentedFrame(_ section: DesktopSection) -> CGRect {
        let frame = section.frame
        guard let old = previousFrames[section.group.id] else { return frame }
        return frame.offsetBy(dx: (old.minX - frame.minX) * ease, dy: (old.minY - frame.minY) * ease)
    }

    func syncGlass() {
        guard let backdrop, let style = controller?.displayStyle else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if draggingGroup == nil && ease == 0 {
            var next: [String: Bool] = [:]
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            for section in sections {
                let id = section.group.id
                let sample = backdrop.tones?.average(section.frame, in: bounds) ?? 0.20
                next[id] = !reduced && DesktopTones.darkText(sample, style: style, previous: darkLabels[id])
            }
            darkLabels = next
            let searchInk = localInk(DesktopGroup.search, .header, in: search.frame)
            updateSearchAppearance(searchInk)
        }
        backdrop.glass.sync(self, style: style)
        guard usesNativeGlass, let liftFrame, draggingGroup != nil else {
            glassLift?.removeFromSuperview()
            glassLift = nil
            return
        }
        if glassLift == nil {
            let view = DesktopLiftGlass(frame: liftFrame)
            let contents = DesktopLiftContents()
            contents.board = self
            view.contentView = contents
            addSubview(view)
            glassLift = view
        }
        guard let lift = glassLift else { return }
        lift.configure(liftFrame, style: style, floating: true, light: darkLabels[draggingGroup ?? ""] == true)
        if boardBounds.contains(liftFrame) {
            lift.layer?.mask = nil
        } else {
            let mask = lift.layer?.mask ?? CALayer()
            mask.backgroundColor = NSColor.black.cgColor
            mask.frame = lift.convert(boardBounds, from: self)
            if lift.layer?.mask !== mask { lift.layer?.mask = mask }
        }
        lift.contentView?.needsDisplay = true
    }
}
