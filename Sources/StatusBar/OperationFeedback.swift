import AppKit

/// Capture the action's screen before opening system UI or awaiting the result.
@MainActor
struct OperationFeedback {
    static var deliver: ((String, NSScreen) -> Void)?
    static weak var menuScreen: NSScreen?
    let screen: NSScreen?

    static var menu: Self { Self(screen: menuScreen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? .main) }
    static var shortcut: Self { Self(screen: .main) }

    func show(_ message: String) {
        if let destination = screen.flatMap({ NSScreen.screens.contains($0) ? $0 : nil }) ?? .main {
            Self.deliver?(message, destination)
        }
    }
}

struct FeedbackRow: Equatable {
    enum Direction {
        case input, output

        var symbol: String { self == .output ? "speaker.wave.2.fill" : "mic.fill" }
        var label: String { deviceLabel + "切换为" }
        var deviceLabel: String { self == .output ? "输出设备" : "输入设备" }
    }

    let direction: Direction
    let device: String
    var fineVolume = false

    var announcement: String {
        direction.label + device + (fineVolume ? "，音量微调已开启" : "")
    }
}

@MainActor
final class OperationToast {
    private var surfaces: [FeedbackSurface] = []
    private var dismissal: Timer?
    private var operationScreen: NSScreen?
    private var operationMessage: String?
    private var audio: (() -> [FeedbackRow])?
    private var remainingAudio: TimeInterval?
    private var displayedAudio: [FeedbackRow] = []

    func show(_ message: String, on screen: NSScreen) {
        if operationMessage == nil, audio != nil {
            remainingAudio = max(0, dismissal?.fireDate.timeIntervalSinceNow ?? 0)
        }
        displayedAudio = []
        operationScreen = screen
        operationMessage = message
        let surface = prepareSurfaces(1)[0]
        surface.show(message, on: screen)
        surface.announce(message)
        dismissAfter(1.5)
    }

    func showAudio(_ content: @escaping () -> [FeedbackRow]) {
        remainingAudio = nil
        audio = content
        if operationMessage == nil { presentAudio() }
    }

    func discardAudio() {
        audio = nil
        if operationMessage == nil { hide() }
    }

    func updateAudio() {
        guard operationMessage == nil, let rows = audio?(), rows != displayedAudio else { return }
        let wasEnabled = displayedAudio.contains(where: \.fineVolume)
        renderAudio(rows)
        if !wasEnabled && rows.contains(where: \.fineVolume) {
            surfaces.first?.announce("音量微调已开启")
        }
    }

    func screensChanged() {
        if let operationMessage, let operationScreen, NSScreen.screens.contains(operationScreen) {
            surfaces.first?.show(operationMessage, on: operationScreen)
        } else if operationMessage != nil {
            finishPresentation()
        } else if audio != nil {
            renderAudio(displayedAudio)
        }
    }

    private func presentAudio() {
        guard let rows = audio?(), !rows.isEmpty, !NSScreen.screens.isEmpty else { hide(); return }
        renderAudio(rows)
        if remainingAudio == nil { surfaces.first?.announce(rows.map(\.announcement).joined(separator: "，")) }
        dismissAfter(remainingAudio ?? (rows.count > 1 ? 5 : 4))
        remainingAudio = nil
    }

    private func renderAudio(_ rows: [FeedbackRow]) {
        displayedAudio = rows
        let screens = NSScreen.screens
        for (surface, screen) in zip(prepareSurfaces(screens.count), screens) {
            surface.show(rows, on: screen)
        }
    }

    private func prepareSurfaces(_ count: Int) -> [FeedbackSurface] {
        while surfaces.count > count { surfaces.removeLast().hide() }
        while surfaces.count < count { surfaces.append(FeedbackSurface()) }
        return surfaces
    }

    private func dismissAfter(_ seconds: TimeInterval) {
        dismissal?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishPresentation() }
        }
        dismissal = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishPresentation() {
        let hasPendingAudio = operationMessage != nil && audio != nil
        operationMessage = nil
        operationScreen = nil
        if hasPendingAudio { presentAudio() }
        else { hide() }
    }

    func hide() {
        dismissal?.invalidate()
        dismissal = nil
        operationScreen = nil
        operationMessage = nil
        audio = nil
        remainingAudio = nil
        displayedAudio = []
        surfaces.forEach { $0.hide() }
    }
}

@MainActor
private final class FeedbackSurface {
    private let panel: NSPanel
    private let background = NSVisualEffectView()
    private let text = NSTextField(labelWithString: "")
    private let deviceFont = NSFont.systemFont(ofSize: 17, weight: .semibold)
    private let directionFont = NSFont.systemFont(ofSize: 15)
    private let markerFont = NSFont.systemFont(ofSize: 13, weight: .medium)

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "操作提示"
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        panel.contentView = background
        text.alignment = .center
        text.font = .systemFont(ofSize: 15, weight: .medium)
        text.lineBreakMode = .byTruncatingTail
    }

    func show(_ message: String, on screen: NSScreen) {
        text.stringValue = message
        let width = min(screen.frame.width - 24, ceil(text.intrinsicContentSize.width) + 44)
        background.subviews = [text]
        text.frame = NSRect(x: 16, y: 12, width: width - 32, height: 20)
        place(width: width, height: 44, on: screen)
    }

    func show(_ rows: [FeedbackRow], on screen: NSScreen) {
        let padding: CGFloat = 16
        let lineGap: CGFloat = 8
        let labelX = padding + 28
        let directionLabels = rows.map { directionLabel($0.direction) }
        let directionWidth = ceil(directionLabels.map { $0.intrinsicContentSize.width }.max() ?? 0) + 4
        let nameX = labelX + directionWidth + 6
        let marker = "音量微调"
        let markerWidth = labelWidth(marker, font: markerFont)
        let symbolSize: CGFloat = 15
        let markerSpace: CGFloat = rows.contains(where: \.fineVolume) ? 18 + markerWidth + 4 + symbolSize : 0
        let fixedWidth = nameX + markerSpace + padding
        let deviceLabels = rows.map { row in
            let field = NSTextField(labelWithString: row.device)
            field.font = deviceFont
            return field
        }
        // Allow for the text cell's horizontal inset before deciding that a name needs to wrap.
        let idealWidths = deviceLabels.map { ceil($0.intrinsicContentSize.width) + 8 }
        let nameWidth = max(1, min(idealWidths.max() ?? 0, 640, screen.frame.width - 48 - fixedWidth))
        let width = nameWidth + fixedWidth
        let markerX = nameX + nameWidth + 18
        background.subviews = []
        var y: CGFloat = 13
        for index in rows.indices.reversed() {
            let row = rows[index]
            let device: NSTextField
            let height: CGFloat
            if idealWidths[index] <= nameWidth {
                device = deviceLabels[index]
                height = ceil(device.intrinsicContentSize.height)
            } else {
                device = NSTextField(wrappingLabelWithString: row.device)
                device.font = deviceFont
                device.maximumNumberOfLines = 2
                device.lineBreakMode = .byWordWrapping
                device.cell?.truncatesLastVisibleLine = true
                device.preferredMaxLayoutWidth = nameWidth
                height = ceil(device.sizeThatFits(NSSize(width: nameWidth, height: .greatestFiniteMagnitude)).height)
            }
            device.frame = NSRect(x: nameX, y: y, width: nameWidth, height: height)
            background.addSubview(device)
            let center = y + height / 2
            addSymbol(row.direction.symbol, x: padding, centerY: center, size: 20, color: .secondaryLabelColor)
            placeLabel(directionLabels[index], x: labelX, centerY: center, width: directionWidth)
            if row.fineVolume {
                let mark = NSTextField(labelWithString: marker)
                mark.font = markerFont
                mark.textColor = .secondaryLabelColor
                placeLabel(mark, x: markerX, centerY: center, width: markerWidth)
                addSymbol("checkmark.circle.fill", x: markerX + markerWidth + 4, centerY: center,
                          size: symbolSize, color: .systemGreen)
            }
            y += height + lineGap
        }
        place(width: width, height: y - lineGap + 13, on: screen)
    }

    private func labelWidth(_ value: String, font: NSFont) -> CGFloat {
        let label = NSTextField(labelWithString: value)
        label.font = font
        return ceil(label.intrinsicContentSize.width)
    }

    private func directionLabel(_ direction: FeedbackRow.Direction) -> NSTextField {
        let phrase = NSMutableAttributedString(string: direction.label, attributes: [
            .font: directionFont, .foregroundColor: NSColor.secondaryLabelColor
        ])
        phrase.addAttributes([.font: NSFont.boldSystemFont(ofSize: directionFont.pointSize),
                              .underlineStyle: NSUnderlineStyle.single.rawValue],
                             range: NSRange(location: 0, length: direction.deviceLabel.utf16.count))
        let field = NSTextField(labelWithAttributedString: phrase)
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        return field
    }

    private func placeLabel(_ label: NSTextField, x: CGFloat, centerY: CGFloat, width: CGFloat) {
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: x, y: centerY - height / 2, width: width, height: height)
        background.addSubview(label)
    }

    private func addSymbol(_ name: String, x: CGFloat, centerY: CGFloat, size: CGFloat, color: NSColor) {
        let image = NSImageView()
        image.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
        image.contentTintColor = color
        image.imageScaling = .scaleProportionallyUpOrDown
        image.frame = NSRect(x: x, y: centerY - size / 2, width: size, height: size)
        background.addSubview(image)
    }

    private func place(width: CGFloat, height: CGFloat, on screen: NSScreen) {
        let frame = screen.frame
        panel.setFrame(NSRect(x: round(frame.midX - width / 2), y: round(frame.midY - height / 2),
                              width: width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    func announce(_ message: String) {
        NSAccessibility.post(element: background, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    func hide() { panel.orderOut(nil) }
}
