import AppKit

@MainActor
final class NetworkDisplayEditor: NSViewController, NSTextFieldDelegate, NSPopoverDelegate {
    private typealias Threshold = NetworkDisplaySettings.Threshold

    private var settings: NetworkDisplaySettings
    private let save: (NetworkDisplaySettings) -> Bool
    private var numbers: [Threshold: NSTextField] = [:]
    private let slowColor = NSPopUpButton()
    private let successColor = NSPopUpButton()
    private let feedback = NSTextField(labelWithString: "")

    init(settings: NetworkDisplaySettings, save: @escaping (NetworkDisplaySettings) -> Bool) {
        self.settings = settings
        self.save = save
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let title = NSTextField(labelWithString: "显示设置")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        let scope = NSTextField(labelWithString: "适用于所有站点的复用和新建探测。")
        scope.textColor = .secondaryLabelColor
        scope.font = .systemFont(ofSize: 12)

        func row(_ threshold: Threshold, _ label: String, unit: String, color: NSPopUpButton?) -> [NSView] {
            let field = NSTextField(string: "")
            field.alignment = .right
            field.widthAnchor.constraint(equalToConstant: 65).isActive = true
            field.setAccessibilityLabel(label + "（" + unit + "）")
            field.delegate = self
            numbers[threshold] = field
            if let color {
                color.setAccessibilityLabel(label + "时的颜色")
                for swatch in ProbeHighlightColor.allCases {
                    color.addItem(withTitle: swatch.name)
                    let dot = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
                    color.lastItem?.image = dot?.withSymbolConfiguration(.init(paletteColors: [swatch.color]))
                }
                color.target = self
                color.action = #selector(pickColor)
            }
            return [NSTextField(labelWithString: label), field, NSTextField(labelWithString: unit), color ?? NSGridCell.emptyContentView]
        }

        let grid = NSGridView(views: [
            row(.response, "响应耗时超过", unit: "毫秒", color: slowColor),
            row(.success, "成功率低于", unit: "%", color: successColor),
            row(.wait, "等待条显示延迟", unit: "毫秒", color: nil)
        ])
        grid.columnSpacing = 7
        grid.rowSpacing = 8
        grid.yPlacement = .center
        let reset = NSButton(title: "恢复默认", target: self, action: #selector(restoreDefaults))
        reset.controlSize = .small
        feedback.font = .systemFont(ofSize: 11)
        feedback.textColor = HoverPalette.warning
        feedback.setAccessibilityRole(.staticText)
        let footer = NSStackView(views: [feedback, reset])
        footer.distribution = .fill
        reset.setContentHuggingPriority(.required, for: .horizontal)
        let stack = NSStackView(views: [title, scope, grid, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(3, after: title)
        let content = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            footer.widthAnchor.constraint(equalTo: grid.widthAnchor)
        ])
        view = content
        render()
        preferredContentSize = content.fittingSize
        content.setFrameSize(preferredContentSize)
    }

    private func render() {
        for (threshold, field) in numbers { field.integerValue = settings[keyPath: threshold.key] }
        slowColor.selectItem(withTitle: settings.slowColor.name)
        successColor.selectItem(withTitle: settings.successColor.name)
    }

    private func apply(_ next: NetworkDisplaySettings) {
        if next == settings || save(next) {
            settings = next
            feedback.stringValue = ""
        } else {
            feedback.stringValue = "未能保存显示设置"
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField,
              let threshold = numbers.first(where: { $0.value === field })?.key else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Int(text), threshold.accepts(value) {
            var next = settings
            next[keyPath: threshold.key] = value
            apply(next)
        } else {
            feedback.stringValue = switch threshold {
            case .response: "响应耗时须为正整数"
            case .success: "成功率须为 0–100 的整数"
            case .wait: "等待延迟须为非负整数"
            }
        }
        field.integerValue = settings[keyPath: threshold.key]
    }

    @objc private func pickColor(_ sender: NSPopUpButton) {
        guard let selected = ProbeHighlightColor.allCases.first(where: { $0.name == sender.titleOfSelectedItem }) else { return }
        var next = settings
        if sender === slowColor { next.slowColor = selected } else { next.successColor = selected }
        apply(next)
        sender.selectItem(withTitle: sender === slowColor ? settings.slowColor.name : settings.successColor.name)
    }

    @objc private func restoreDefaults() {
        for field in numbers.values where field.currentEditor() != nil { field.abortEditing() }
        apply(NetworkDisplaySettings())
        render()
    }

    func popoverWillClose(_ notification: Notification) {
        view.window?.makeFirstResponder(nil)
    }
}
