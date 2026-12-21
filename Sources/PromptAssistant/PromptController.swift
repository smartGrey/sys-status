import SwiftUI

@MainActor
final class PromptController: NSObject, ObservableObject, NSWindowDelegate {
    let store: PromptStore
    @Published var document = PromptDocument() {
        didSet {
            let libraryChanged = oldValue.entries != document.entries
            if libraryChanged { library = PromptLibrary(document.entries) }
            if libraryChanged || oldValue.draft != document.draft { refreshMatches(rebuild: libraryChanged) }
            guard ready else { return }
            let before = PromptSnapshot(oldValue)
            if before != PromptSnapshot(document) {
                revision &+= 1
                if !restoring {
                    history.record(before, selection: selection, action: action)
                }
                selection = selection.clipped(to: document.composition.length)
                if agent.active { agent.cancel(); issue = "草稿已变更，本次 AI 请求已停止" }
            }
            if oldValue.entries != document.entries || oldValue.tags != document.tags || oldValue.groups != document.groups || oldValue.sort != document.sort {
                cachedIndex = nil
            }
            if document.values != oldValue.values, issue?.hasPrefix("请先填写") == true { issue = nil }
            dirty = true
            pending?.cancel()
            pending = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                if !Task.isCancelled { self?.flush() }
            }
        }
    }
    @Published var issue: String?
    enum Dialog: Identifiable {
        case settings, tags, memory, usage, editor(PromptEntry)
        var id: String {
            switch self {
            case .editor(let entry): entry.id.uuidString
            case .settings: "settings"
            case .tags: "tags"
            case .memory: "memory"
            case .usage: "usage"
            }
        }
    }
    private var sheetKeys: Any?
    @Published var dialog: Dialog? {
        didSet {
            if let sheetKeys { NSEvent.removeMonitor(sheetKeys); self.sheetKeys = nil }
            guard dialog != nil, let panel else { return }
            // The menu bar app has no application Edit menu. SwiftUI creates
            // separate windows for sheets, including the nested rules editor.
            sheetKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak panel] event in
                guard let panel, let sheet = event.window, sheet.sheetParent != nil else { return event }
                var root = sheet
                while let parent = root.sheetParent { root = parent }
                return root === panel && panel.edit(event, in: sheet) ? nil : event
            }
        }
    }
    @Published var matchesInDraft: [PromptMatch] = []
    @Published var hoveredMatch: UUID?
    private(set) var library = PromptLibrary([])
    private var matcher: Task<PromptMatcher, Never>?
    private var matching: Task<Void, Never>?
    let usage: PromptUsageStore
    @Published var copied: UUID?
    let browser = PromptBrowser()
    @Published var focusSearch = 0
    @Published var missing: String?
    @Published var selection = NSRange(location: 0, length: 0)
    @Published var showMarks = true
    @Published var history = PromptHistory()
    @Published var jump = 0
    var revealChange = false
    let agent = PromptAgent()
    var cachedIndex: PromptIndex?
    private(set) var revision = 0
    var action = PromptHistory.Action.edit
    var restoring = false
    weak var textView: PromptTextView?
    private var pending: Task<Void, Never>?
    private var feedback: Task<Void, Never>?
    private var ready = false
    private var dirty = false
    private var panel: PromptWindow?
    var keepOpen: (() -> Void)?
    var enabledChanged: ((Bool) -> Void)?

    init(url: URL) {
        store = PromptStore(url: url)
        usage = PromptUsageStore(url: url.deletingPathExtension().appendingPathExtension("usage.json"))
        super.init()
    }

    private func refreshMatches(rebuild: Bool) {
        matching?.cancel()
        let graph = library
        if rebuild || matcher == nil {
            matcher?.cancel()
            matcher = Task.detached(priority: .utility) { PromptMatcher(graph) }
        }
        let raw = document.composition.raw
        guard !raw.isEmpty, !graph.entries.isEmpty, let matcher else {
            matchesInDraft = []
            hoveredMatch = nil
            return
        }
        matching = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let index = await matcher.value
            let worker = Task.detached(priority: .utility) { index.matches(raw) }
            let matches = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, let self else { return }
            matchesInDraft = matches
            if !matches.contains(where: { $0.id == hoveredMatch }) { hoveredMatch = nil }
        }
    }

    func present(_ dialog: Dialog) {
        keepOpen?()
        browser.dismiss()
        self.dialog = dialog
    }

    lazy var menuItem: StatusMenuToggleItem = {
        let item = StatusMenuToggleItem.make(title: "提示词助手", action: #selector(toggle))
        item.target = self
        return item
    }()

    func restore() {
        do { document = try store.load() }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { document = .init() }
        catch {
            OperationFeedback.menu.show("提示词库无法读取，已保留原文件及备份")
            return
        }
        selection = NSRange(location: document.composition.length, length: 0)
        ready = true
        applyEnabled()
    }

    @objc func toggle() {
        if !ready { restore() }
        guard ready else { return }
        document.enabled.toggle()
        if !flush() {
            document.enabled.toggle()
            OperationFeedback.menu.show("提示词助手设置保存失败")
            return
        }
        applyEnabled()
    }

    private func applyEnabled() {
        menuItem.state = document.enabled ? .on : .off
        menuItem.refreshRow()
        enabledChanged?(document.enabled)
    }

    func matches(_ query: String, filter: Set<UUID>, requiringAll: Set<UUID> = []) -> [PromptEntry] {
        if cachedIndex == nil && !query.promptTrimmed.isEmpty {
            cachedIndex = PromptIndex(document: document, entries: document.matches(search: "", filter: [], library: library), library: library)
        }
        return document.matches(search: query, filter: filter, requiringAll: requiringAll, index: cachedIndex, library: library)
    }

    @discardableResult func flush() -> Bool {
        pending?.cancel()
        pending = nil
        guard dirty else { return true }
        do { try store.save(document); dirty = false; return true }
        catch { issue = "保存失败，修改仍在内存中。\(error.localizedDescription)"; return false }
    }

    func commitDocument(_ next: PromptDocument) throws {
        try store.save(next)
        document = next
        pending?.cancel()
        dirty = false
    }

    func stop() {
        agent.cancel()
        matcher?.cancel()
        matching?.cancel()
        dialog = nil
        flush()
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }

    func copy(_ blocks: [PromptBlock], values: [String: String], id: UUID, to board: NSPasteboard = .general) {
        let raw = PromptField.render(blocks, values: values)
        guard PromptComposition.images(in: raw).allSatisfy({ key in
            guard let path = document.pictures?[key] else { return false }
            return FileManager.default.fileExists(atPath: path)
        }) else { issue = "图片已失效，请重新插入"; return }
        let text = document.plainText(raw)
        write(text, id: id, to: board)
    }

    func write(_ text: String, id: UUID, to board: NSPasteboard) {
        guard !text.isEmpty else { issue = "没有可复制的内容"; return }
        board.clearContents()
        guard board.setString(text, forType: .string) else { issue = "复制失败，请重试"; return }
        copied = id
        feedback?.cancel()
        feedback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.3))
            if !Task.isCancelled { self?.copied = nil }
        }
    }

    var panelContent: PanelContent {
        PanelContent(show: { [weak self] anchor, screen, _ in
            guard let self, document.enabled else { return nil }
            let window = panel ?? makePanel()
            panel = window
            textView?.refreshPictures()
            position(anchor, screen)
            return window
        }, close: { [weak self] in
            self?.dialog = nil
            self?.panel?.orderOut(nil)
            self?.flush()
        }, follow: { [weak self] in self?.position($0, $1) }, isEditing: { [weak self] in self?.dialog != nil })
    }

    private func position(_ anchor: NSRect, _ screen: NSScreen) {
        guard let panel, !panel.inLiveResize else { return }
        panel.minSize = CGSize(width: min(760, screen.visibleFrame.width - 16), height: min(525, screen.visibleFrame.height - 12))
        panel.place(size: document.size, under: anchor, on: screen)
    }

    private func makePanel() -> PromptWindow {
        let window = PromptWindow(contentRect: CGRect(origin: .zero, size: document.size),
                                  styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isMovable = false
        window.isOpaque = false
        window.hasShadow = true
        window.backgroundColor = .clear
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        window.animationBehavior = .none
        window.title = "提示词助手"
        let host = NSHostingView(rootView: PromptPanel(owner: self, browser: browser))
        host.sizingOptions = []
        let gear = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "提示词助手设置")!,
                            target: self, action: #selector(showSettings))
        gear.isBordered = false
        let controls = NSHostingView(rootView: PromptHeader(owner: self, browser: browser))
        controls.sizingOptions = [.intrinsicContentSize]
        _ = PanelChrome(title: window.title, body: host, window: window, accessory: gear, afterTitle: controls)
        window.delegate = self
        window.owner = self
        window.protectsInteraction = { [weak self, weak window] in self?.dialog != nil || window?.attachedSheet != nil }
        return window
    }

    @objc private func showSettings() { present(.settings) }
    func windowWillStartLiveResize(_ notification: Notification) { browser.dismiss(); panel?.beginPinning?() }

    func windowDidEndLiveResize(_ notification: Notification) {
        if let panel { document.size = panel.frame.size }
    }
}

private final class PromptWindow: StatusPanelWindow {
    weak var owner: PromptController?
    override func orderOut(_ sender: Any?) {
        owner?.browser.dismiss()
        super.orderOut(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        if owner?.browser.escape() != true { super.cancelOperation(sender) }
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { owner?.keepOpen?() }
        if let owner, event.type == .keyDown, owner.dialog == nil,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           (firstResponder as? NSTextView)?.hasMarkedText() != true {
            let browser = owner.browser
            if event.keyCode == 53, browser.escape() { return }
            if browser.searchFocused || browser.listFocused {
                switch event.keyCode {
                case 125, 126:
                    browser.move(event.keyCode == 125 ? 1 : -1, owner)
                    return
                case 48:
                    let rows = browser.rows(owner)
                    if let item = rows.first(where: { $0.id == browser.active }) ?? rows.first {
                        browser.insert(item, owner)
                        return
                    }
                default: break
                }
            }
        }
        super.sendEvent(event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command {
            if event.keyCode == 36 { owner?.copyDraft(); return true }
            if event.keyCode == 8, let owner, owner.browser.listFocused,
               let id = owner.browser.active, let item = owner.library.entries[id] {
                owner.browser.take(item, owner)
                return true
            }
            if event.keyCode == 3 { owner?.focusSearch += 1; return true }
        }
        return edit(event, in: self) || super.performKeyEquivalent(with: event)
    }

    func edit(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.type == .keyDown, let editor = window.firstResponder as? NSTextView, !editor.hasMarkedText() else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == [.command, .shift], event.keyCode == 6 {
            if let editor = editor as? PromptLibraryTextView { editor.travel(redo: true) }
            else if editor is PromptTextView { owner?.redoDraft() } else { editor.undoManager?.redo() }
            return true
        }
        guard flags == .command else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": editor.selectAll(nil)
        case "x": editor.cut(nil)
        case "c": editor.copy(nil)
        case "v": if editor.isFieldEditor || editor is PromptTextView { editor.paste(nil) } else { editor.pasteAsPlainText(nil) }
        case "z":
            if let editor = editor as? PromptLibraryTextView { editor.travel(redo: false) }
            else if editor is PromptTextView { owner?.undoDraft() } else { editor.undoManager?.undo() }
        default: return false
        }
        return true
    }
}
