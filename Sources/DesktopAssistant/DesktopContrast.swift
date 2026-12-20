import AppKit

/// Encoded sRGB brightness, including the extremes under a single label.
struct DesktopLight: Equatable {
    let low, mean, high: Double
    static let fallback = DesktopLight(low: 0.2, mean: 0.2, high: 0.2)

    func mix(_ value: Double, opacity: Double) -> Self {
        func blend(_ x: Double) -> Double { x + (value - x) * opacity }
        return Self(low: blend(low), mean: blend(mean), high: blend(high))
    }

    func surface(_ style: DesktopStyle, lightGlass: Bool) -> Self {
        let adjusted = mix(style.brightness < 0 ? 0 : 1, opacity: abs(style.brightness) / 100)
        if style.material == .adjustable { return adjusted.mix(0.086, opacity: style.density / 100) }
        // Approximate the ranges observed on a grayscale ramp on this Mac.
        // Regular glass strongly compresses contrast and depends on its NSAppearance.
        if style.glass == .clear { return adjusted.mix(0.34, opacity: 0.29) }
        if lightGlass { return adjusted.mix(0.90, opacity: 0.58) }
        func dim(_ x: Double) -> Double {
            let value = min(0.72, x)
            return 0.08 + value * (1.08 - 0.75 * value)
        }
        return Self(low: dim(adjusted.low), mean: dim(adjusted.mean),
                    high: dim(adjusted.high))
    }
}

struct DesktopInk: Equatable {
    enum Region: Hashable {
        case header, more, arrow, recent, empty, add, remove, trash, scroll, top, bottom
        case file(String), overflow(String), divider(String), fold(String)
    }
    struct Key: Hashable {
        let group: String
        let region: Region
    }

    let light: DesktopLight
    let dark: Bool
    let backing: Double
    let shadow: Double
    let emphasis: Double

    static let panel = solid(dark: false)
    static func solid(dark: Bool) -> Self {
        Self(light: .fallback, dark: dark, backing: 0, shadow: 0, emphasis: 0)
    }

    var withoutBacking: Self {
        Self(light: light, dark: dark, backing: 0, shadow: shadow, emphasis: emphasis)
    }

    static func resolve(_ light: DesktopLight, previous: Bool?, scrolling: Bool, contrast: Bool) -> Self {
        // Widen the dead band while moving. Keep both lines of a filename together.
        let band = scrolling ? 0.075 : 0.025
        let threshold = 0.465 + (previous.map { $0 ? -band : band } ?? 0)
        let dark = light.mean >= threshold
        let worst = dark ? light.low : 1 - light.high
        let target = (dark ? 0.47 : 0.54) + (contrast ? 0.09 : 0)
        let backing = worst < target ? (target - worst) / (1 - worst) : 0
        let emphasis = contrast ? 1 : max(0, min(1, (target + 0.23 - worst) / 0.23))
        let texture = min(1, (light.high - light.low) * 3)
        return Self(light: light, dark: dark, backing: backing, shadow: emphasis * (0.09 + 0.16 * texture), emphasis: emphasis)
    }

    @MainActor var color: NSColor {
        guard dark else { return .white }
        let base = DesktopPalette.color(0x101C28)
        return base.blended(withFraction: emphasis, of: .black) ?? base
    }
    @MainActor func secondary(_ alpha: CGFloat) -> NSColor {
        color.withAlphaComponent(alpha + (1 - alpha) * emphasis)
    }
    @MainActor func title(_ id: String) -> NSColor {
        let tint = DesktopPalette.title(id, dark: dark)
        return tint.blended(withFraction: 0.69 * emphasis, of: color) ?? tint
    }
    @MainActor var opposite: NSColor { dark ? .white : .black }
}

extension DesktopBoard {
    func ink(_ base: DesktopInk, over wash: NSColor?) -> DesktopInk {
        guard !quick, let wash, let rgb = wash.usingColorSpace(.sRGB) else { return base }
        let value = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
        let light = base.light.mix(value, opacity: rgb.alphaComponent)
        return DesktopInk.resolve(light, previous: base.dark, scrolling: scrolling,
                                  contrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    func localInk(_ group: String, _ region: DesktopInk.Region, in rect: CGRect) -> DesktopInk {
        guard !quick, let backdrop, let style = controller?.displayStyle else { return .panel }
        let key = DesktopInk.Key(group: group, region: region)
        let previous = localInks[key]
        if let previous, draggingGroup != nil || ease > 0 { return previous }
        let workspace = NSWorkspace.shared
        let light: DesktopLight
        if workspace.accessibilityDisplayShouldReduceTransparency {
            light = .fallback
        } else {
            let tones = style.material == .native ? backdrop.glassTones : blurredTones
            let sample = (tones ?? backdrop.tones)?.sample(rect, in: bounds) ?? .fallback
            light = sample.surface(style, lightGlass: darkLabels[group] == true)
        }
        // Decide the row fill from the unselected background so hovering can't invert it repeatedly.
        let base = DesktopInk.resolve(light, previous: previous?.dark, scrolling: scrolling,
                                      contrast: workspace.accessibilityDisplayShouldIncreaseContrast)
        if localInks.count >= 2048 { localInks.removeAll(keepingCapacity: true) }
        localInks[key] = base
        return base
    }
}
