import AppKit
import SwiftUI

struct ShortcutView: View {
    @ObservedObject var controller: HearingShortcutController
    let action: HearingShortcutAction
    var body: some View {
        ZStack(alignment: .trailing) {
            ShortcutRecorder(controller: controller, action: action)
                .frame(maxWidth: .infinity).frame(height: 24)
            if controller.binding(action) != nil || controller.recording == action {
                Button { controller.clear(action) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 5)
                .accessibilityLabel("清除" + action.title + "快捷键")
            }
        }
        .frame(width: 96, height: 24)
    }
}

private struct ShortcutRecorder: NSViewRepresentable {
    @ObservedObject var controller: HearingShortcutController
    let action: HearingShortcutAction
    func makeNSView(context: Context) -> ShortcutRecordingControl { ShortcutRecordingControl(controller: controller, action: action) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShortcutRecordingControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: 24)
    }
    func updateNSView(_ view: ShortcutRecordingControl, context: Context) {
        let recording = controller.recording == action
        view.title = controller.title(action)
        view.invalidateIntrinsicContentSize()
        view.contentTintColor = recording ? .systemTeal : controller.binding(action) != nil && !controller.registered.contains(action) ? .systemOrange : .secondaryLabelColor
        view.toolTip = recording ? "Esc 取消，Delete 清除" : (action == .toggle ? "按一次切换自动监听" : "按住透传，松手结束。关闭自动监听后也可使用。")
        view.setAccessibilityLabel(action.title + "快捷键")
        view.setAccessibilityValue(view.title)
        view.setAccessibilityHelp(view.toolTip)
        view.synchronizeRecordingFocus()
    }
}

@MainActor
final class ShortcutRecordingControl: NSButton {
    private let controller: HearingShortcutController
    private let shortcutAction: HearingShortcutAction
    private var isRecording: Bool { controller.recording == shortcutAction }
    private var wasRecording = false
    init(controller: HearingShortcutController, action: HearingShortcutAction) {
        self.shortcutAction = action
        self.controller = controller
        super.init(frame: .zero)
        bezelStyle = .roundRect; controlSize = .small
        font = .systemFont(ofSize: 11, weight: .medium)
        target = self; self.action = #selector(record)
        setButtonType(.momentaryPushIn)
        focusRingType = .none
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            // Keep a visible focus cue for Tab navigation, not mouse clicks.
            let event = NSApp.currentEvent
            focusRingType = event?.type == .keyDown && event?.keyCode == 48 ? .exterior : .none
        }
        return accepted
    }
    @objc private func record() {
        guard let window else { return }
        window.makeKey()
        guard window.isKeyWindow, window.makeFirstResponder(self) else { return }
        if NSApp.currentEvent?.type != .keyDown { focusRingType = .none }
        controller.beginRecording(shortcutAction)
    }
    func endEditing() {
        if isRecording { controller.cancelRecording() }
        focusRingType = .none
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
    }
    func synchronizeRecordingFocus() {
        let ended = wasRecording && !isRecording
        wasRecording = isRecording
        guard ended else { return }
        // Avoid changing responder state during a SwiftUI update. A Tab event
        // has already moved focus by this point, so it must not be disturbed.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isRecording, self.window?.firstResponder === self else { return }
            self.endEditing()
        }
    }
    func handleRecordingKey(_ event: NSEvent) -> Bool {
        let handled = controller.handleRecordingKey(event)
        if handled && !isRecording { endEditing() }
        return handled
    }
    override func flagsChanged(with event: NSEvent) {
        if isRecording { controller.updateRecordingModifiers(event.modifierFlags) }
        else { super.flagsChanged(with: event) }
    }
    override func resignFirstResponder() -> Bool {
        if isRecording { controller.cancelRecording() }
        focusRingType = .none
        return super.resignFirstResponder()
    }
    override func keyDown(with event: NSEvent) {
        if isRecording {
            if handleRecordingKey(event) { return }
        } else if event.keyCode == 49 || event.keyCode == 36 {
            record(); return
        }
        super.keyDown(with: event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isRecording { return handleRecordingKey(event) }
        return super.performKeyEquivalent(with: event)
    }
}
