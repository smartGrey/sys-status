import SwiftUI

@MainActor
final class PromptBrowser: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { clear() } } }
    @Published var filters = Set<UUID>()
    @Published var dragging: PromptLibraryDrag?
    @Published var openedDuringDrag: UUID?
    var browsingFolders: Bool { query.promptTrimmed.isEmpty }
    func folded(_ id: UUID, _ doc: PromptDocument) -> Bool {
        openedDuringDrag != id && doc.foldedFolders?.contains(id) == true
    }
    @Published var requiringAll = Set<UUID>()
    @Published private(set) var active: UUID?
    @Published private(set) var hover: UUID?
    @Published private(set) var showsRelations = false
    @Published private(set) var statistic: PromptRelations.Filter?
    @Published private(set) var reveal = 0
    enum Origin { case list, graph }
    private var hoverOrigin = Origin.list
    private var selectionOrigin = Origin.list
    var listFocused = false
    var searchFocused = false
    let anchors = NSMapTable<NSUUID, NSView>.strongToWeakObjects()
    let graphAnchors = NSMapTable<NSUUID, NSView>.strongToWeakObjects()
    private var panel: HoverPanel?
    private var waiting: Task<Void, Never>?
    private(set) var shown: UUID?
    @Published private var hiddenSelection = false

    // Row actions follow the preview target immediately. Only the floating
    // preview waits for dwell, and dismissing it may leave a selection behind.
    var previewTarget: UUID? { hover ?? (hiddenSelection ? nil : active) }

    func toggleRelations(_ owner: PromptController) {
        dismiss()
        statistic = nil
        showsRelations.toggle()
        if !showsRelations {
            selectionOrigin = .list
            if let active, !results(owner).contains(where: { $0.id == active }) { clear() }
        }
    }

    func filter(_ value: PromptRelations.Filter) {
        clear()
        statistic = statistic == value ? nil : value
    }

    func results(_ owner: PromptController) -> [PromptEntry] {
        let items = owner.matches(query, filter: filters, requiringAll: requiringAll)
        guard let statistic else { return items }
        let matching = owner.relations.members[statistic] ?? []
        return items.filter { matching.contains($0.id) }
    }

    // The temporary result is navigable, but is never counted as a search hit.
    func rows(_ owner: PromptController, results: [PromptEntry]? = nil) -> [PromptEntry] {
        projection(owner, results: results).compactMap(\.entry)
    }

    func projection(_ owner: PromptController, results: [PromptEntry]? = nil) -> [PromptListRow] {
        let entries = results ?? self.results(owner)
        var rows = [PromptListRow]()
        if showsRelations, let active, let entry = owner.library.entries[active], !entries.contains(where: { $0.id == active }) {
            rows.append(.item(entry, outside: true))
        }
        let doc = owner.document
        if browsingFolders, doc.folders?.isEmpty == false {
            let members = Dictionary(grouping: entries) { $0.folderID ?? PromptFolder.unfiled.id }
            for folder in doc.sections {
                let items = members[folder.id] ?? []
                if items.isEmpty && (!filters.isEmpty || statistic != nil) { continue }
                let closed = folded(folder.id, doc)
                rows.append(.heading(folder, count: items.count, folded: closed))
                if !closed { rows += items.map { .item($0) } }
            }
        } else { rows += entries.map { .item($0) } }
        return rows
    }

    func move(_ delta: Int, _ owner: PromptController) {
        let entries = rows(owner)
        guard !entries.isEmpty else { return }
        let current = entries.firstIndex { $0.id == active } ?? (delta == 1 ? -1 : entries.count)
        select(entries[max(0, min(entries.count - 1, current + delta))].id, owner)
    }

    func select(_ id: UUID, _ owner: PromptController, from origin: Origin = .list) {
        if origin == .graph, browsingFolders, let item = owner.library.entries[id] {
            let folder = item.folderID ?? PromptFolder.unfiled.id
            if folded(folder, owner.document) { owner.document.setFolded(false, folder) }
        }
        selectionOrigin = origin
        hover = nil
        active = id
        hiddenSelection = false
        reveal &+= 1
        schedule(owner, delay: 0)
    }

    func hovering(_ id: UUID, over: Bool, owner: PromptController, from origin: Origin = .list) {
        guard dragging == nil, !owner.presentingDialog, origin == .list || showsRelations else { return }
        if over {
            guard hover != id || hoverOrigin != origin else { return }
            hoverOrigin = origin
            hover = id
            let delay = DesktopHoverSettings().milliseconds(continuing: shown != nil && shown != active)
            schedule(owner, delay: id == active ? 0 : delay)
        } else if hover == id && hoverOrigin == origin {
            hover = nil
            schedule(owner, delay: 150)
        }
    }

    private func anchor(_ id: UUID) -> NSView? {
        let preferGraph = (hover == nil ? selectionOrigin : hoverOrigin) == .graph
        let list = anchors.object(forKey: id as NSUUID)
        let graph = showsRelations ? graphAnchors.object(forKey: id as NSUUID) : nil
        return (preferGraph ? [graph, list] : [list, graph]).compactMap { $0 }.first {
            $0.window?.isVisible == true && $0.visibleRect.intersects($0.bounds)
        }
    }

    func reanchor(_ id: UUID, owner: PromptController) {
        guard id == previewTarget, hover == nil, !owner.presentingDialog else { return }
        schedule(owner, delay: 0)
    }

    private func schedule(_ owner: PromptController, delay: Int) {
        waiting?.cancel()
        waiting = Task { [weak self, weak owner] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            else { await Task.yield() }
            guard !Task.isCancelled, let self, let owner else { return }
            guard let id = previewTarget, !owner.presentingDialog, let item = owner.library.entries[id],
                  self.anchor(id) != nil else {
                hide(animated: true)
                return
            }
            let body = await PromptPreviewBody.load(item, library: owner.library)
            guard !Task.isCancelled, id == previewTarget, !owner.presentingDialog else { return }
            guard let view = self.anchor(id), let window = view.window, let screen = window.screen else {
                hide(animated: true)
                return
            }
            // SwiftUI hosts can report the entire scroll viewport as visibleRect.
            let anchor = window.convertToScreen(view.convert(view.visibleRect.intersection(view.bounds), to: nil))
            let area = screen.visibleFrame.insetBy(dx: 10, dy: 10)
            let gap: CGFloat = 12
            let left = window.frame.minX - gap - area.minX
            let right = area.maxX - window.frame.maxX - gap
            let outside = max(left, right) >= 300
            let inside = max(showsRelations ? anchor.minX - area.minX : 0, area.maxX - anchor.maxX) - gap
            let width = min(404, outside ? max(left, right) : max(260, inside))
            let card = PromptPreviewCard(item: item, content: body, document: owner.document,
                                         relations: showsRelations ? owner.relations.summary(id) : nil,
                                         width: width, height: area.height * 0.6)
            let panel = panel ?? HoverPanel()
            self.panel = panel
            let size = panel.prepare(NSHostingView(rootView: card))
            let edge = outside ? window.frame : anchor
            let placeLeft = outside ? left >= right : showsRelations && anchor.minX - area.minX > area.maxX - anchor.maxX
            let x = placeLeft ? edge.minX - gap - size.width : edge.maxX + gap
            let y = max(area.minY, min(anchor.maxY, area.maxY) - size.height)
            var frame = NSRect(x: max(area.minX, min(x, area.maxX - size.width)), y: y,
                               width: size.width, height: size.height)
            if showsRelations && !outside {
                // Avoid the pointer and the counterpart on the other surface, especially when maximized.
                let pointer = NSEvent.mouseLocation
                let other = (view === anchors.object(forKey: id as NSUUID) ? graphAnchors : anchors).object(forKey: id as NSUUID)
                let counterpart = other.flatMap { view -> CGRect? in
                    let visible = view.bounds.intersection(view.visibleRect)
                    guard !visible.isEmpty, view.window === window else { return nil }
                    return window.convertToScreen(view.convert(visible, to: nil))
                } ?? .zero
                let alternate = placeLeft ? anchor.maxX + gap : anchor.minX - gap - size.width
                let options = [frame,
                               NSRect(origin: .init(x: alternate, y: y), size: size),
                               NSRect(origin: .init(x: frame.minX, y: anchor.minY - gap - size.height), size: size),
                               NSRect(origin: .init(x: frame.minX, y: anchor.maxY + gap), size: size)]
                let fits = options.filter { area.contains($0) && !$0.contains(pointer) && !$0.intersects(anchor) }
                frame = fits.first { !$0.intersects(counterpart) } ?? fits.first ?? frame
            }
            panel.present(frame, parent: window)
            shown = id
        }
    }

    private func hide(animated: Bool) {
        shown = nil
        panel?.dismiss(animated: animated)
    }

    func dismiss() {
        waiting?.cancel()
        hover = nil
        hiddenSelection = true
        hide(animated: false)
    }

    func clear() {
        dismiss()
        active = nil
    }

    func escape(_ owner: PromptController? = nil) -> Bool {
        if shown != nil || previewTarget != nil {
            dismiss()
            return true
        }
        if active != nil { clear(); return true }
        if showsRelations, let owner { toggleRelations(owner); return true }
        return false
    }

    func take(_ item: PromptEntry, _ owner: PromptController, toast: OperationFeedback? = nil) {
        dismiss()
        if owner.copy(owner.text(of: item), id: item.id, to: toast == nil ? .general : owner.keyboardPasteboard,
                      toast: toast, success: "已复制提示词") {
            owner.frequency.record(item.id)
        }
    }

    func insert(_ item: PromptEntry, _ owner: PromptController) {
        if showsRelations, !owner.text(of: item).isEmpty {
            toggleRelations(owner)
            if owner.find.isOpen { owner.find.close(owner) }
        }
        dismiss()
        owner.insert(item)
    }
}

struct PromptRowAnchor: NSViewRepresentable {
    let id: UUID
    let table: NSMapTable<NSUUID, NSView>
    var reveal: Int?

    // SwiftUI can also create disposable measurement views during a resize.
    // Only a mounted anchor may replace the preview target.
    final class Anchor: NSView {
        weak var table: NSMapTable<NSUUID, NSView>?
        var key: NSUUID?
        var reveal: Int? {
            didSet { if reveal != oldValue { showSelection() } }
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            register()
            showSelection()
        }
        func register() {
            guard window != nil, let key, let table, table.object(forKey: key) !== self else { return }
            table.setObject(self, forKey: key)
        }
        // A deep component may scroll horizontally inside the vertical graph.
        // Reveal just this node in each viewport, even if its group is taller
        // than the panel. Hover changes never update the selection request.
        private func showSelection() {
            guard let reveal, window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reveal == reveal, let window else { return }
                window.contentView?.layoutSubtreeIfNeeded()
                var parent = enclosingScrollView
                while let scroll = parent, let document = scroll.documentView {
                    let rect = document.convert(bounds, from: self)
                    if !scroll.documentVisibleRect.contains(rect) {
                        document.scrollToVisible(rect.insetBy(dx: -8, dy: -8))
                    }
                    parent = scroll.enclosingScrollView
                }
            }
        }
    }
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ nsView: Anchor, context: Context) {
        nsView.table = table
        nsView.key = id as NSUUID
        nsView.reveal = reveal
        nsView.register()
    }
}

struct PromptPreviewCard: View {
    let title: String
    let content: PromptPreviewBody
    let pictures: [String: String]?
    let tags: [PromptTag]
    let relations: String?
    let width: CGFloat
    let height: CGFloat

    init(item: PromptEntry, content: PromptPreviewBody, document: PromptDocument,
         relations: String? = nil, width: CGFloat, height: CGFloat) {
        title = item.title
        self.content = content
        pictures = document.pictures
        tags = document.tags.filter { item.tags.contains($0.id) }
        self.relations = relations
        self.width = width
        self.height = height
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title).font(.headline).lineLimit(height < 170 && !tags.isEmpty ? 1 : 2)
            if let relations { Text(relations).font(.caption).foregroundStyle(.secondary) }
            if !tags.isEmpty {
                HStack(spacing: 5) {
                    ForEach(tags.prefix(3)) { tag in PromptBadge(tag: tag) }
                    if tags.count > 3 { Text("+\(tags.count-3)").foregroundStyle(.secondary) }
                }
            }
            Divider()
            PromptReadOnlyBody(content: content, pictures: pictures, width: width - 36,
                               height: max(58, height - 100 - (relations == nil ? 0 : 29) - (tags.isEmpty ? 0 : 32)))
                .fixedSize().allowsHitTesting(false)
        }.padding(18).frame(width: width, alignment: .leading)
    }
}

extension PromptController {
    func summary(_ item: PromptEntry) -> String {
        document.summary(text(of: item))
    }
}

extension PromptDocument {
    func summary(_ body: String) -> String {
        plainText(body)
    }
}

struct PromptHeader: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var browser: PromptBrowser
    @FocusState private var searchFocus: Bool

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("名称、分组或标签", text: $browser.query)
                    .textFieldStyle(.plain).focused($searchFocus)
                    .onSubmit {
                        if let entry = selected {
                            browser.take(entry, owner, toast: OperationFeedback(screen: NSApp.keyWindow?.screen))
                        }
                    }
                    .onChange(of: searchFocus) { browser.searchFocused = searchFocus }
                if !browser.query.isEmpty {
                    Button { browser.query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 8).frame(minWidth: 148, idealWidth: 190, maxWidth: 190).frame(height: 27)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
            Button { owner.present(.editor(.init())) } label: { Label("新建提示词", systemImage: "plus") }.fixedSize()
            Button { browser.toggleRelations(owner) } label: {
                Label("引用关系", systemImage: "arrow.triangle.branch")
                    .foregroundStyle(browser.showsRelations ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
                    .padding(.horizontal, 6).frame(height: 26)
                    .background(browser.showsRelations ? Color.accentColor.opacity(0.14) : .clear,
                                in: RoundedRectangle(cornerRadius: 7))
            }.fixedSize().accessibilityAddTraits(browser.showsRelations ? .isSelected : [])
            Divider().frame(height: 15)
            Button { owner.present(.tags) } label: { Label("管理标签", systemImage: "tag") }.fixedSize()
        }
        .buttonStyle(.borderless)
        .onChange(of: owner.focusSearch) { searchFocus = true }
        .allowsWindowActivationEvents()
    }

    private var selected: PromptEntry? {
        let rows = browser.rows(owner)
        return rows.first { $0.id == browser.active } ?? rows.first
    }
}
