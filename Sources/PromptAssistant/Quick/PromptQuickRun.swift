import AppKit
import Carbon

/// One selection may write the pasteboard once and post at most one paste command.
@MainActor
final class PromptQuickRun {
    private weak var owner: PromptController?
    private let screen: NSScreen
    private let board: NSPasteboard
    private var target: NSRunningApplication?
    private var focus: PromptInputFocus?
    private var status: PromptPasteStatus = .noField
    private var task: Task<Void, Never>?
    private var ended = false
    private var submitting = false
    private var retryCopyOnly: UUID?
    private(set) var panel: PromptQuickPanel?
    var finished: (() -> Void)?

    init(owner: PromptController, screen: NSScreen, board: NSPasteboard = .general) {
        self.owner = owner
        self.screen = screen
        self.board = board
    }

    func show(access: PromptPasteStatus) {
        guard let owner, !IsSecureEventInputEnabled() else { end(); return }
        target = NSWorkspace.shared.frontmostApplication
        status = access
        if access != .unauthorized, let target {
            let captured = PromptInputFocus.capture(target)
            guard !captured.protected else { end(); return }
            focus = captured.focus
            focus?.onChange = { [weak self] check in self?.handleFocus(check) }
            focus?.observe()
        }
        if access == .ready, focus == nil { status = .noField }
        let panel = PromptQuickPanel(search: PromptReferenceSearch(owner: owner))
        self.panel = panel
        panel.finish = { [weak self] id, copyOnly in self?.choose(id, copyOnly: copyOnly) }
        panel.updateStatus(status)
        panel.present(on: screen)
    }

    private func setStatus(_ status: PromptPasteStatus) {
        self.status = status
        panel?.updateStatus(status)
    }

    private func handleFocus(_ check: PromptInputFocus.Check) {
        switch check {
        case .current: break
        case .protected: end()
        case .unauthorized: updateAccess(.unauthorized)
        case .moved, .unavailable:
            if status == .ready { setStatus(check == .moved ? .moved : .noField) }
        }
    }

    func updateAccess(_ access: PromptPasteStatus) {
        // Regaining permission must not turn a visible copy action into a paste.
        if access != .ready { setStatus(access) }
        else if status == .unauthorized || status == .restricted { setStatus(.noField) }
    }

    func cancelSelection() {
        if !submitting { end() }
    }

    func cancel() { end() }

    private func end(_ message: String? = nil) {
        guard !ended else { return }
        ended = true
        task?.cancel()
        focus?.stop()
        focus = nil
        panel?.finish = nil
        panel?.dismiss()
        panel = nil
        finished?()
        if let message { OperationFeedback(screen: screen).show(message) }
    }

    private var stillActive: Bool {
        guard !ended, !IsSecureEventInputEnabled() else { return false }
        guard let target else { return true }
        return !target.isTerminated && NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier
    }

    private func choose(_ id: UUID?, copyOnly: Bool) {
        guard !ended, !submitting else { return }
        guard let id, let owner, let entry = owner.library.entries[id], stillActive else { end(); return }
        guard let text = owner.exportText(owner.text(of: entry)), !text.isEmpty else {
            end("内容已失效，请检查提示词和图片")
            return
        }
        submitting = true
        let count = board.changeCount
        panel?.dismiss()
        task = Task { [weak self] in
            // Some editors hide their AX focus while the search field is key.
            // Wait for the original window, then validate before touching the clipboard.
            try? await Task.sleep(for: .milliseconds(28))
            guard !Task.isCancelled, let self, !self.ended else { return }
            await self.submit(text, id: id, copyOnly: copyOnly || self.retryCopyOnly == id, count: count)
        }
    }

    private func submit(_ text: String, id: UUID, copyOnly: Bool, count: Int) async {
        guard stillActive else { end(); return }
        if let focus {
            let check: PromptInputFocus.Check
            if status == .ready && !copyOnly {
                check = await PromptInputFocus.afterDismissal {
                    self.stillActive ? focus.check() : .moved
                }
            } else {
                check = focus.check()
            }
            handleFocus(check)
        } else if let target, AXIsProcessTrusted(), PromptInputFocus.capture(target).protected {
            end()
            return
        }
        guard stillActive, !Task.isCancelled else { end(); return }
        let generation: Int
        switch Self.copy(text, to: board, countAtChoice: count) {
        case .written(let claim): generation = claim
        case .changed: end("剪贴板已更新，已取消粘贴"); return
        case .failed:
            submitting = false
            retryCopyOnly = copyOnly ? id : nil
            panel?.showCopyFailure()
            panel?.present(on: screen)
            return
        }
        owner?.frequency.record(id)
        guard !copyOnly else { end("已复制"); return }
        guard status == .ready, let focus else { end("已复制，按 ⌘V 粘贴"); return }
        let check = focus.check()
        guard check != .protected, stillActive else { end(); return }
        let outcome = Self.paste(from: board, generation: generation,
                                 permitted: status == .ready && check == .current && PromptPasteStatus.access == .ready,
                                 send: { stillActive && Self.postPaste(to: focus.pid) })
        switch outcome {
        case .sent: end()
        case .changed: end("剪贴板已更新，已取消粘贴")
        case .copyOnly: end("已复制，按 ⌘V 粘贴")
        }
    }

    enum CopyResult: Equatable { case written(Int), changed, failed }
    enum PasteResult: Equatable { case sent, changed, copyOnly }

    static func copy(_ text: String, to board: NSPasteboard, countAtChoice: Int) -> CopyResult {
        // Only changes after this explicit choice can invalidate the paste.
        guard board.changeCount == countAtChoice else { return .changed }
        let claim = board.prepareForNewContents(with: .currentHostOnly)
        guard board.changeCount == claim else { return .changed }
        let written = board.setString(text, forType: .string)
        guard board.changeCount == claim else { return .changed }
        return written ? .written(claim) : .failed
    }

    static func paste(from board: NSPasteboard, generation: Int, permitted: Bool, send: () -> Bool) -> PasteResult {
        guard board.changeCount == generation else { return .changed }
        guard permitted, send() else { return .copyOnly }
        return .sent
    }

    private static func postPaste(to pid: pid_t) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }
}
