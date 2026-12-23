import AppKit
import Carbon

/// A run can make one insertion attempt. Once the panel returns for clipboard
/// confirmation, even a different selection can only be copied.
@MainActor
final class PromptQuickRun {
    private weak var owner: PromptController?
    private let screen: NSScreen
    private let board: NSPasteboard
    private let generation: Int
    private let session = UUID()
    private let shortcut: String
    private var focus: PromptInputFocus?
    private var keyboard = ""
    private var bundle = ""
    private var task: Task<Void, Never>?
    private var ended = false
    private var submitting = false
    private var manualCopy = false
    private(set) var panel: PromptQuickPanel?
    var finished: (() -> Void)?
    var unavailable: (() -> Void)?

    init(owner: PromptController, screen: NSScreen, shortcut: String, board: NSPasteboard = .general) {
        self.owner = owner
        self.screen = screen
        self.shortcut = shortcut
        self.board = board
        generation = board.changeCount
    }

    func show(canInsert: Bool, checkSecureField: Bool = false) {
        guard !IsSecureEventInputEnabled() else { end(); return }
        if let target = NSWorkspace.shared.frontmostApplication, let id = target.bundleIdentifier,
           canInsert || checkSecureField, NSApp.keyWindow == nil || target.processIdentifier == getpid() {
            let captured = PromptInputFocus.read(target.processIdentifier)
            if captured.protected { end(); return }
            if let candidate = captured.focus {
                focus = candidate
                keyboard = PromptPaletteService.keyboard()
                bundle = id
                if canInsert, Self.supportsInsertion(id), !keyboard.isEmpty {
                    task = Task { [weak self, session] in
                        let reply = await PaletteLink.request(.init(session: session, pid: candidate.pid, bundle: id))
                        guard let self, !self.ended else { return }
                        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == candidate.pid,
                              !IsSecureEventInputEnabled() else { self.end(); return }
                        if reply == .unavailable { self.unavailable?() }
                        self.present(inserting: reply == .ready && candidate.same())
                    }
                    return
                }
            }
        }
        present(inserting: false)
    }

    static func supportsInsertion(_ bundle: String) -> Bool {
        guard !bundle.isEmpty else { return false }
        return !["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
                 "org.alacritty", "net.kovidgoyal.kitty", "dev.warp.Warp-Stable",
                 "com.github.wez.wezterm"].contains(bundle)
    }

    private func present(inserting: Bool) {
        guard let owner else { end(); return }
        if !inserting { releaseFocus() }
        let panel = PromptQuickPanel(search: PromptReferenceSearch(owner: owner), shortcut: shortcut)
        self.panel = panel
        panel.finish = { [weak self] in self?.choose($0) }
        panel.present(on: screen, action: "↑ ↓  选择      ↩  " + (inserting ? "插入" : "复制") + "      Esc  取消")
    }

    private func releaseFocus() {
        focus?.stop()
        focus = nil
    }

    func cancelSelection() {
        if !submitting { end() }
    }

    func cancel() { end() }

    private func end() {
        guard !ended else { return }
        ended = true
        task?.cancel()
        releaseFocus()
        panel?.finish = nil
        panel?.dismiss()
        panel = nil
        finished?()
    }

    private func choose(_ id: UUID?) {
        guard !ended, !submitting else { return }
        guard let id, let owner, let entry = owner.library.entries[id], !IsSecureEventInputEnabled() else {
            end()
            return
        }
        guard let text = owner.exportText(owner.text(of: entry)), !text.isEmpty else {
            panel?.dismiss()
            end()
            OperationFeedback(screen: screen).show("内容已失效，请检查提示词和图片")
            return
        }
        submitting = true
        panel?.dismiss()
        guard let focus, !manualCopy else { copy(text, id); return }
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(28))
            guard let self, !self.ended else { return }
            guard !IsSecureEventInputEnabled() else { self.end(); return }
            let confirmed = await Self.insert(
                sameTarget: { self.keyboard == PromptPaletteService.keyboard() && focus.same() },
                send: {
                    let result = await PaletteLink.request(.init(session: self.session, pid: focus.pid,
                                                                 bundle: self.bundle, text: text))
                    if !self.ended, result == .unavailable { self.unavailable?() }
                    return result
                },
                verify: { focus.changed ? nil : focus.confirms(text) }
            )
            guard !self.ended else { return }
            if confirmed {
                self.owner?.frequency.record(id)
                self.end()
            } else { self.copy(text, id) }
        }
    }

    // IMK provides no delivery receipt. Only the readback may be retried.
    // nil means the original field has gone away, so further checks are pointless.
    static func insert(sameTarget: () -> Bool, send: () async -> PaletteLink.Reply,
                       verify: () -> Bool?) async -> Bool {
        guard !Task.isCancelled, sameTarget() else { return false }
        let result = await send()
        guard result == .submitted || result == .unknown else { return false }
        for delay in [20, 35, 55, 100, 135] {
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled, let matches = verify() else { return false }
            if matches { return true }
        }
        return false
    }

    private func copy(_ text: String, _ id: UUID) {
        guard !ended, !IsSecureEventInputEnabled() else { end(); return }
        releaseFocus()
        let outcome = Self.copy(text, to: board, ifUnchangedSince: manualCopy ? board.changeCount : generation)
        if outcome == .copied {
            owner?.frequency.record(id)
            OperationFeedback(screen: screen).show("已复制")
            end()
        } else {
            manualCopy = true
            submitting = false
            panel?.present(on: screen, action: outcome == .changed ? "剪贴板已更新 · ↩ 确认复制" : "复制失败 · ↩ 重试")
        }
    }

    enum CopyResult { case copied, changed, failed }

    static func copy(_ text: String, to board: NSPasteboard, ifUnchangedSince count: Int) -> CopyResult {
        guard board.changeCount == count else { return .changed }
        let claim = board.prepareForNewContents(with: .currentHostOnly)
        guard board.changeCount == claim, board.setString(text, forType: .string),
              board.changeCount == claim, board.string(forType: .string) == text else { return .failed }
        return .copied
    }
}
