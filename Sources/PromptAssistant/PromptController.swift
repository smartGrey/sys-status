import SwiftUI

@MainActor
final class PromptController: NSObject, ObservableObject, NSWindowDelegate {
    let store: PromptStore
    lazy var quick = PromptQuickController(owner: self)
    @Published var document = PromptDocument() {
        didSet {
            let libraryChanged = oldValue.entries != document.entries
            let previous = composition
            let draftChanged = oldValue.draft != document.draft
            if libraryChanged {
                let oldLibrary = library
                library = PromptLibrary(document.entries)
                cachedRelations = nil
                if ready { history.refresh(from: oldLibrary, to: library) }
            }
            if libraryChanged || draftChanged {
                composition = PromptComposition(document.draft, library: library)
            }
            let expansionChanged = libraryChanged && previous.raw != composition.raw
            if expansionChanged && !draftChanged { selection = previous.remap(selection, to: composition) }
            let catalogChanged = libraryChanged || oldValue.tags != document.tags || oldValue.groups != document.groups
            if catalogChanged || oldValue.memory != document.memory || oldValue.digest != document.digest ||
                oldValue.instructions != document.instructions || oldValue.connection != document.connection ||
                draftChanged || oldValue.draftID != document.draftID {
                contextRevision &+= 1
            }
            if catalogChanged || oldValue.sort != document.sort || oldValue.folders != document.folders ||
                oldValue.manualOrder != document.manualOrder { cachedIndex = nil }
            if libraryChanged || draftChanged || oldValue.draftID != document.draftID {
                refreshMatches(rebuild: libraryChanged)
            }
            if oldValue.draftID != document.draftID { find.close(self, reset: true) }
            else if libraryChanged || draftChanged { find.refresh(self) }
            guard ready else { return }
            let before = PromptSnapshot(oldValue)
            if expansionChanged || before != PromptSnapshot(document) {
                revision &+= 1
                if !restoring && !libraryChanged {
                    history.record(before, selection: selection, action: action)
                }
                selection = selection.clipped(to: composition.length)
                if agent.active { agent.draftChanged(self, textChanged: previous.raw != composition.raw) }
            }
            if (agent.active || agent.started != nil), oldValue.connection != document.connection {
                agent.cancel(self)
            }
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
        case folder(PromptFolder, remove: Bool)
        case reviewRemoval(PromptRemoval), confirmRemoval(PromptRemoval)
        var id: String {
            switch self {
            case .editor(let entry): entry.id.uuidString
            case .reviewRemoval(let plan): "review-\(plan.item.id)"
            case .confirmRemoval(let plan): "remove-\(plan.item.id)"
            case .folder(let folder, _): folder.id.uuidString
            case .settings: "settings"
            case .tags: "tags"
            case .memory: "memory"
            case .usage: "usage"
            }
        }
    }
    @Published var dialog: Dialog?
    private var nextRemoval: PromptRemoval?
    var presentingDialog: Bool { dialog != nil || nextRemoval != nil }
    private(set) var draftRows = [PromptDraftRow]()
    @Published var matchesInDraft: [PromptMatch] = [] {
        didSet { draftRows = PromptDraftRow.ordered(composition.references, matches: matchesInDraft) }
    }
    @Published var hoveredTarget: PromptDraftRow.ID? {
        didSet { textView?.needsDisplay = true }
    }
    @Published private(set) var locatedTarget: PromptDraftRow.ID?
    var activeTarget: PromptDraftRow.ID? { hoveredTarget ?? locatedTarget }
    private var locating: Task<Void, Never>?

    func locate(_ target: PromptDraftRow.ID) {
        guard let view = textView, view.reveal(target) else { return }
        locating?.cancel()
        locatedTarget = target
        view.needsDisplay = true
        locating = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            self?.locatedTarget = nil
            self?.textView?.needsDisplay = true
        }
    }
    private(set) var library = PromptLibrary([])
    private(set) var composition = PromptComposition([])
    private var cachedRelations: PromptRelations?
    var relations: PromptRelations {
        if let cachedRelations { return cachedRelations }
        let index = PromptRelations(library, order: document.entries.map(\.id))
        cachedRelations = index
        return index
    }
    private(set) var contextRevision = 0
    private var matcher: Task<PromptMatcher, Never>?
    private var matching: Task<Void, Never>?
    let usage: PromptUsageStore
    let frequency: PromptFrequency
    var keyboardPasteboard: NSPasteboard = .general
    @Published var copied: UUID?
    let browser = PromptBrowser()
    let find = PromptFind()
    @Published var focusSearch = 0
    @Published var selection = NSRange(location: 0, length: 0)
    @Published var showMarks = true { didSet { find.refresh(self) } }
    @Published var history = PromptHistory()
    @Published var jump = 0
    var revealChange = false
    let agent: PromptAgent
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
    var memoryPanelSize: CGSize {
        let available = (panel?.screen ?? NSScreen.main)?.visibleFrame.size ?? document.size
        return CGSize(width: min(568, available.width - 32), height: min(562, available.height - 72))
    }
    var enabledChanged: ((Bool) -> Void)?

    init(url: URL, agent: PromptAgent? = nil) {
        self.agent = agent ?? PromptAgent()
        store = PromptStore(url: url)
        frequency = PromptFrequency(url: url.deletingPathExtension().appendingPathExtension("frequency.json"))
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
        let raw = composition.raw
        let links = composition.links.map(\.range)
        if hoveredTarget != nil { hoveredTarget = nil }
        if locatedTarget != nil { locating?.cancel(); locatedTarget = nil }
        // Rebuild the reference rows immediately, even when no matches were visible.
        matchesInDraft = []
        guard !raw.isEmpty, !graph.entries.isEmpty, let matcher else { return }
        matching = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let index = await matcher.value
            let worker = Task.detached(priority: .utility) { index.matches(raw, excluding: links) }
            let matches = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, let self else { return }
            matchesInDraft = matches
        }
    }

    func present(_ dialog: Dialog) {
        panel?.keepPreviewOpen?()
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
        selection = NSRange(location: composition.length, length: 0)
        ready = true
        agent.restore(self)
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
        quick.restore()
    }

    var libraryIndex: PromptIndex {
        if let cachedIndex { return cachedIndex }
        let index = PromptIndex(document: document, entries: document.matches(search: "", filter: [], library: library), library: library)
        cachedIndex = index
        return index
    }

    func matches(_ query: String, filter: Set<UUID>, requiringAll: Set<UUID> = []) -> [PromptEntry] {
        document.matches(search: query, filter: filter, requiringAll: requiringAll,
                         index: query.promptTrimmed.isEmpty ? nil : libraryIndex, library: library)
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
        // The commit may have cancelled an in-flight request. Keep that write pending.
        guard document.memory == next.memory else { return }
        pending?.cancel()
        dirty = false
    }

    func stop() {
        quick.stop()
        agent.clear()
        locating?.cancel()
        matcher?.cancel()
        matching?.cancel()
        nextRemoval = nil
        dialog = nil
        flush()
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }

    func requestRemoval(_ id: UUID) {
        guard !presentingDialog, let plan = PromptRemoval(id, document: document, graph: library) else { return }
        present(plan.referenced ? .reviewRemoval(plan) : .confirmRemoval(plan))
    }

    func continueRemoval() {
        guard case .reviewRemoval(let plan) = dialog else { return }
        nextRemoval = plan
        dialog = nil
    }

    // Wait for the first sheet to leave the window before attaching a new one.
    func dialogDismissed() {
        guard let plan = nextRemoval else { return }
        nextRemoval = nil
        if dialog == nil { present(.confirmRemoval(plan)) }
    }

    func confirmRemoval() {
        guard case .confirmRemoval(let plan) = dialog else { return }
        dialog = nil
        guard PromptRemoval(plan.item.id, document: document, graph: library) == plan else {
            issue = "提示词或引用关系已变化，已取消删除。请重新查看影响范围。"
            return
        }
        do { try delete(plan.item) }
        catch { issue = "删除失败，原文和引用已保留。请重试。" }
    }

    func delete(_ entry: PromptEntry) throws {
        var next = document
        next.remove(entry)
        try commitDocument(next)
    }

    @discardableResult
    func copy(_ raw: String, id: UUID, to board: NSPasteboard = .general,
              additionalPictures: [String: String] = [:], toast: OperationFeedback? = nil,
              success: String = "已复制") -> Bool {
        guard let text = exportText(raw, pictures: additionalPictures) else {
            return copyFailed("图片已失效，请重新插入", toast)
        }
        return write(text, id: id, to: board, toast: toast, success: success)
    }

    func exportText(_ raw: String, pictures additionalPictures: [String: String] = [:]) -> String? {
        var doc = document
        if !additionalPictures.isEmpty {
            doc.pictures = (doc.pictures ?? [:]).merging(additionalPictures) { _, new in new }
        }
        guard PromptComposition.images(in: raw).allSatisfy({ key in
            guard let path = doc.pictures?[key] else { return false }
            return FileManager.default.fileExists(atPath: path)
        }) else { return nil }
        return doc.plainText(raw)
    }

    private func copyFailed(_ message: String, _ toast: OperationFeedback?) -> Bool {
        if let toast { toast.show(message) } else { issue = message }
        return false
    }

    @discardableResult
    func write(_ text: String, id: UUID, to board: NSPasteboard,
               toast: OperationFeedback? = nil, success: String = "已复制") -> Bool {
        guard !text.isEmpty else { return copyFailed("没有可复制的内容", toast) }
        board.clearContents()
        guard board.setString(text, forType: .string), board.string(forType: .string) == text else {
            return copyFailed("复制失败，请重试", toast)
        }
        if let toast {
            toast.show(success)
            return true
        }
        copied = id
        feedback?.cancel()
        feedback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.3))
            if !Task.isCancelled { self?.copied = nil }
        }
        return true
    }

    var panelContent: PanelContent {
        PanelContent(show: { [weak self] anchor, screen, _ in
            guard let self, document.enabled else { return nil }
            let window = panel ?? makePanel()
            panel = window
            window.observeChildKeys()
            textView?.refreshPictures()
            position(anchor, screen)
            return window
        }, close: { [weak self] in
            self?.nextRemoval = nil
            self?.dialog = nil
            self?.panel?.orderOut(nil)
            self?.flush()
        }, follow: { [weak self] in self?.position($0, $1) }, isEditing: { [weak self] in self?.presentingDialog == true })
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
        window.pinsOnFill = true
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
        _ = PanelChrome(title: window.title, body: host, window: window, accessory: gear, afterTitle: controls,
                        allowsTitlebarFill: true)
        window.willResizePanel = { [weak self] in self?.browser.dismiss() }
        window.delegate = self
        window.owner = self
        window.protectsInteraction = { [weak self, weak window] in self?.presentingDialog == true || window?.attachedSheet != nil }
        return window
    }

    @objc private func showSettings() { present(.settings) }
    func windowWillStartLiveResize(_ notification: Notification) { panel?.beginUserResize() }

    func windowDidEndLiveResize(_ notification: Notification) {
        if let size = panel?.userResizedSize { document.size = size }
    }
}

private final class PromptWindow: StatusPanelWindow {
    weak var owner: PromptController?
    private var childKeys: Any?

    func observeChildKeys() {
        guard childKeys == nil else { return }
        // The menu bar app has no Edit menu. SwiftUI sheets and popovers
        // receive their own key events, including the nested rules editor.
        childKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.modifierFlags.contains(.command), let child = event.window,
                  !(child.firstResponder is PromptKeyButton),
                  child !== self else { return event }
            var window = child
            while let parent = window.sheetParent ?? window.parent {
                if parent === self { return self.edit(event, in: child) ? nil : event }
                window = parent
            }
            return event
        }
    }

    override func orderOut(_ sender: Any?) {
        if let childKeys { NSEvent.removeMonitor(childKeys); self.childKeys = nil }
        if let owner, owner.browser.showsRelations { owner.browser.toggleRelations(owner) }
        owner?.browser.dismiss()
        super.orderOut(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        if let owner, owner.find.isOpen, !owner.browser.showsRelations, !owner.presentingDialog, attachedSheet == nil {
            owner.find.close(owner)
        } else if let owner, owner.browser.escape(owner) { return }
        else { super.cancelOperation(sender) }
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { keepPreviewOpen?() }
        if (firstResponder as? PromptSourceView)?.mentionKey(event) == true { return }
        if let owner, event.type == .keyDown, !owner.presentingDialog, attachedSheet == nil,
           (firstResponder as? NSTextView)?.hasMarkedText() != true {
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if owner.find.isOpen && !owner.browser.showsRelations {
                if flags.isEmpty && event.keyCode == 53 { owner.find.close(owner); return }
                if owner.find.focused, event.keyCode == 36 || event.keyCode == 76, flags.isEmpty || flags == .shift {
                    owner.find.move(flags.isEmpty ? 1 : -1, in: owner)
                    return
                }
            }
            guard flags.isEmpty else { super.sendEvent(event); return }
            let browser = owner.browser
            if event.keyCode == 53, browser.escape(owner) { return }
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
        guard owner?.presentingDialog != true, attachedSheet == nil, event.window == nil || event.window === self else {
            return super.performKeyEquivalent(with: event)
        }
        if edit(event, in: self) { return true }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if let owner, event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            if event.keyCode == 3, flags == .command {
                if !owner.browser.showsRelations && (firstResponder is PromptTextView || owner.find.focused) { owner.find.open(owner) }
                else { owner.focusSearch += 1 }
                return true
            }
            if event.keyCode == 5, owner.find.isOpen, !owner.browser.showsRelations, flags == .command || flags == [.command, .shift] {
                owner.find.move(flags.contains(.shift) ? -1 : 1, in: owner)
                return true
            }
        }
        if event.type == .keyDown, flags == .command, event.keyCode == 36 || event.keyCode == 76,
           let owner, !owner.browser.showsRelations, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            owner.copyDraft(to: owner.keyboardPasteboard, toast: OperationFeedback(screen: screen))
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func edit(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.type == .keyDown, let responder = window.firstResponder,
              (responder as? NSTextView)?.hasMarkedText() != true else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        // Selectable SwiftUI Text responds to these actions without an NSTextView.
        // Keep routing local to the event window, including nested sheets.
        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a": return responder.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil)
            case "c":
                let toast = OperationFeedback(screen: window.screen)
                if let source = responder as? PromptSourceView, let owner {
                    source.copyFromKeyboard(to: owner.keyboardPasteboard, toast: toast)
                    return true
                }
                if window === self, !(responder is NSTextView), let owner, owner.browser.listFocused,
                   let id = owner.browser.active, let item = owner.library.entries[id] {
                    owner.browser.take(item, owner, toast: toast)
                    return true
                }
                return responder.tryToPerform(#selector(NSText.copy(_:)), with: nil)
            default: break
            }
        }
        guard let editor = responder as? NSTextView else { return false }
        if flags == [.command, .shift], event.keyCode == 6 {
            if let source = editor as? PromptSourceView { source.travel(redo: true) } else { editor.undoManager?.redo() }
            return true
        }
        guard flags == .command else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "x": editor.cut(nil)
        case "v": if editor.isFieldEditor || editor is PromptSourceView { editor.paste(nil) } else { editor.pasteAsPlainText(nil) }
        case "z":
            if let source = editor as? PromptSourceView { source.travel(redo: false) } else { editor.undoManager?.undo() }
        default: return false
        }
        return true
    }
}
