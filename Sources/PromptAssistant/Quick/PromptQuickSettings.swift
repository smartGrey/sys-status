import SwiftUI

enum PromptSettingsPage: String, CaseIterable {
    case connections = "API 连接"
    case instructions = "系统提示词"
    case quick = "快捷面板"

    var icon: String {
        switch self {
        case .connections: "network"
        case .instructions: "text.alignleft"
        case .quick: "command"
        }
    }
}

struct PromptSettingsToolbar: View {
    @Binding var page: PromptSettingsPage

    var body: some View {
        HStack(spacing: 12) {
            Text("提示词助手设置").font(.headline).fixedSize()
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                ForEach((1...PromptSettingsPage.allCases.count).reversed(), id: \.self) { count in
                    navigation(count).fixedSize()
                }
            }
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
    }

    private func navigation(_ count: Int) -> some View {
        let items = PromptSettingsPage.allCases
        let overflow = items.dropFirst(count)
        return HStack(spacing: 4) {
            ForEach(items.prefix(count), id: \.self) { item in
                let selected = page == item
                Button { page = item } label: {
                    Label(item.rawValue, systemImage: item.icon)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .padding(.horizontal, 11).frame(height: 29)
                        .background(selected ? Color.accentColor.opacity(0.12) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            if !overflow.isEmpty {
                Menu(overflow.contains(page) ? page.rawValue : "更多") {
                    ForEach(overflow, id: \.self) { item in
                        Button(item.rawValue, systemImage: item.icon) { page = item }
                    }
                }.menuStyle(.borderlessButton)
            }
        }
    }
}

struct PromptQuickSettings: View {
    @ObservedObject var quick: PromptQuickController
    @Binding var shortcut: ShortcutBinding?
    @Binding var error: String

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            section("快捷面板") {
                HStack(spacing: 14) {
                    symbol("command")
                    VStack(alignment: .leading, spacing: 4) {
                        Text("唤起快捷键").fontWeight(.medium)
                        Text("在任意输入框中搜索并取用提示词。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 0) {
                        KeyRecorder(quick: quick, shortcut: $shortcut, error: $error)
                            .frame(width: 130, height: 26)
                        if shortcut != nil || quick.recording {
                            Button {
                                quick.stopRecording()
                                shortcut = nil
                                error = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }.buttonStyle(.plain).accessibilityLabel("清除快捷键").help("清除快捷键")
                            .padding(.leading, 7)
                        }
                    }
                }
                if !error.isEmpty {
                    Text(error).font(.callout).foregroundStyle(.red)
                } else if let conflict = quick.conflict, shortcut == quick.saved {
                    problem(conflict) { quick.restore() }
                }
            }
            section("自动插入") {
                HStack(spacing: 14) {
                    symbol("accessibility")
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 7) {
                            Text("辅助功能权限").fontWeight(.medium)
                            Text(quick.trusted ? "已授权" : "未授权").font(.caption)
                                .foregroundStyle(quick.trusted ? Color.green : .secondary)
                        }
                        Text(quick.trusted ? "用于核对输入位置，无法插入时自动复制。" : "允许「状态栏扩展」核对输入位置。未授权时仅复制。")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if !quick.trusted {
                        Button("前往授权") { quick.authorize() }
                    }
                }
                if let issue = quick.componentIssue {
                    Divider()
                    problem(issue) { quick.retry() }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28).padding(.top, 26)
        .onAppear { quick.refreshTrust() }
        .onDisappear { quick.stopRecording() }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline).padding(.leading, 2)
            VStack(alignment: .leading, spacing: 12, content: content)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(.background, in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(.separator.opacity(0.45)))
        }
    }

    private func symbol(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
            .frame(width: 24).accessibilityHidden(true)
    }

    private func problem(_ message: String, retry: @escaping () -> Void) -> some View {
        HStack {
            Text(message).font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button("重试", action: retry)
        }
    }
}

private struct KeyRecorder: NSViewRepresentable {
    @ObservedObject var quick: PromptQuickController
    @Binding var shortcut: ShortcutBinding?
    @Binding var error: String

    func makeNSView(context: Context) -> PromptKeyButton { PromptKeyButton(quick: quick) }

    func updateNSView(_ button: PromptKeyButton, context: Context) {
        button.changed = { binding in shortcut = binding; error = "" }
        button.invalid = { message in error = message }
        let title = quick.recording ? "按下快捷键…" : shortcut?.display ?? "录制快捷键"
        if button.title != title {
            button.title = title
            button.contentTintColor = quick.recording ? .controlAccentColor : .labelColor
        }
    }
}

@MainActor final class PromptKeyButton: NSButton {
    private weak var quick: PromptQuickController?
    var changed: ((ShortcutBinding?) -> Void)?
    var invalid: ((String) -> Void)?

    init(quick: PromptQuickController) {
        self.quick = quick
        super.init(frame: .zero)
        target = self
        action = #selector(record)
        bezelStyle = .roundRect
        setAccessibilityLabel("唤起快捷键")
        toolTip = "点击录制，Esc 取消，Delete 清除"
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }

    @objc private func record() {
        guard let window, window.makeFirstResponder(self) else { return }
        quick?.startRecording(self)
    }
    func accept(_ event: NSEvent) -> Bool {
        guard quick?.recording == true else { return false }
        if event.isARepeat { return true }
        switch event.keyCode {
        case 53: break
        case 51, 117: changed?(nil)
        default:
            let value = ShortcutBinding(event: event)
            if let message = value.hearingValidationError { invalid?(message); return true }
            changed?(value)
        }
        quick?.stopRecording()
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
        return true
    }
    override func resignFirstResponder() -> Bool {
        quick?.stopRecording()
        return super.resignFirstResponder()
    }
    override func keyDown(with event: NSEvent) {
        if !accept(event) { super.keyDown(with: event) }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        accept(event) || super.performKeyEquivalent(with: event)
    }
}
