import AppKit

// AppKit clips the stock button images at fractional desktop scales (notably 110%).
// Keep its hit areas and actions, and draw the symbols directly in board coordinates.
private final class DesktopSearchButton: NSButtonCell {
    static func replacing(
        _ button: NSButtonCell?, in field: NSSearchField, symbol: String, label: String, colors: [NSColor]
    ) -> NSButtonCell? {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(.init(paletteColors: colors))
        guard let button, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(config) else { return button }
        let replacement = DesktopSearchButton(imageCell: image)
        replacement.isBordered = false
        replacement.controlView = field
        replacement.target = button.target
        replacement.action = button.action
        replacement.setAccessibilityLabel(label)
        return replacement
    }

    override func draw(withFrame frame: NSRect, in view: NSView) {
        guard let image else { return }
        let rect = CGRect(
            x: frame.midX - image.size.width / 2, y: view.bounds.midY - image.size.height / 2 - 0.75,
            width: image.size.width, height: image.size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: isHighlighted ? 0.55 : 0.86,
                   respectFlipped: true, hints: nil)
    }
}

private final class DesktopSearchCell: NSSearchFieldCell {
    // Keep AppKit's bordered field-editor insets for both buttons. The board draws the outline.
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawInterior(withFrame: cellFrame, in: controlView)
    }
}

enum DesktopEdit {
    case group(String)
    case file(DesktopItem)
    case part(String, String)
}
struct DesktopResize {
    let index: Int
    let widths: [CGFloat]
    let start: CGFloat
    var preview: [CGFloat]
}

struct DesktopResizeHandle {
    let index: Int
    let guide: CGRect
    let regions: [CGRect]

    func contains(_ point: CGPoint) -> Bool {
        guide.contains(point) && regions.contains { $0.contains(point) }
    }
}

@MainActor
final class DesktopBoard: NSView, NSSearchFieldDelegate, NSDraggingSource, NSViewToolTipOwner, BackgroundCursorSource {
    weak var controller: DesktopAssistantController?
    weak var revealButton: NSSegmentedControl?
    let quick: Bool
    var area: NSRect = .zero
    weak var backdrop: DesktopBackdrop?
    var glassLift: NSGlassEffectView?
    var blurredWallpaper: NSImage?
    var darkLabels: [String: Bool] = [:]
    var blurredTones: DesktopTones?
    var localInks: [DesktopInk.Key: DesktopInk] = [:]
    private var darkSearch: Bool?
    private var searchPrompt = DesktopBoard.searchHint
    var sections: [DesktopSection] = []
    var columns: [DesktopColumn] = []
    private(set) var handles: [DesktopResizeHandle] = []
    var selection: Set<String> = []
    // The active end of a selection moves independently of its Shift origin.
    var anchor: String?
    var selectionGroup: String?
    var rangeStart: String?
    var horizontalAim: CGFloat?
    var selectionRevision = 0
    var previewDismissed = false
    var scrollStates: [String: DesktopScrollState] = [:]
    var horizontal: CGFloat = 0
    var width: CGFloat = 0
    var panelHeight: CGFloat = 0
    var panelOffset: CGFloat = 0
    var hover = NSPoint(x: -1, y: -1)
    var down: NSPoint?
    var trashPress: DesktopRow?
    var wallpaper = DesktopWallpaperClick()
    var toggleSystemDesktop: @MainActor () -> Void = DesktopWindow.toggleSystemDesktop
    weak var dismissingPress: NSEvent?
    var downItem: String?
    var downGroup: String?
    var marquee: NSRect?
    var marqueeSession: DesktopMarquee?
    var sourceIDs: [String] = []
    var incoming: (sequence: Int, files: [DesktopFile])?
    var localDrop = false
    var draggingGroup: String?
    var groupPreview: DesktopOrganization?
    var resize: DesktopResize?
    var previousInsertion: NSRect?
    var insertion: NSRect?
    var folderTarget: NSRect?
    var targetText: String?
    var revealDropTimer: Timer?
    var pendingDrop: DesktopDrop?
    var lockedDrop: (point: CGPoint, target: DesktopDrop)?
    var dragPoint: CGPoint?
    var liftFrame: CGRect?
    var animation: Timer?
    var edgeTimer: Timer?
    var previousFrames: [String: CGRect] = [:]
    var previousRows: [String: CGFloat] = [:]
    var animationStart: TimeInterval = 0
    var ease: CGFloat = 0
    var desktopRecentExpanded = false
    var recentExpanded: Bool {
        get { quick ? controller?.panelGroup == DesktopGroup.recent : desktopRecentExpanded }
        set {
            if quick { controller?.panelGroup = newValue ? DesktopGroup.recent : nil } else { desktopRecentExpanded = newValue }
        }
    }
    var recentCount = 0
    var frozen: [String: CGRect]?
    var frozenHorizontal: CGFloat = 0
    private var lastLayoutBox: CGRect = .zero
    var savedScroll: [String: DesktopScrollState] = [:]
    var highlighted: Set<String> = []
    var highlightEnd: TimeInterval = 0
    var unseen: Set<String> { controller?.unseen ?? [] }
    var followTimers: [String: Timer] = [:]
    var lastInteraction: [String: TimeInterval] = [:]
    var awaitingFollow = Set<String>()
    var importTargets: [String: String] = [:]
    var arrivals: Int { unseen.count }
    private static let searchFont = NSFont.systemFont(ofSize: 16)
    private static let searchHint = "搜索文件名、标签、分隔线"
    private static let hintWidth = ceil((searchHint as NSString).size(withAttributes: [.font: searchFont]).width)
    let search = NSSearchField()
    let editor = NSTextField()
    var editing: DesktopEdit?
    var popover: NSPopover?
    var scrollTimer: Timer?
    var scrolling = false
    var interacting: Bool {
        down != nil || editing != nil || !sourceIDs.isEmpty || incoming != nil || insertion != nil || targetText != nil
            || scrolling
    }
    var filtering: Bool { !search.stringValue.isEmpty || (!quick && controller?.filtering != nil) }
    func accessible(_ section: DesktopSection) -> [DesktopItem] {
        if section.group.collapsed { return [] }
        if section.group.id == DesktopGroup.recent && !recentExpanded { return Array(section.entries.prefix(3)) }
        return section.entries
    }
    var selected: [DesktopItem] {
        var seen = Set<String>()
        return selectionOrder.flatMap { accessible($0) }.filter { selection.contains($0.id) && seen.insert($0.id).inserted }
    }
    private var selectionOrder: [DesktopSection] {
        sections.filter { $0.group.id == selectionGroup } + sections.filter { $0.group.id != selectionGroup }
    }
    var panelSearchFrame: CGRect { CGRect(x: 14, y: 8, width: bounds.width - 28, height: 44) }
    var searchDragRect: CGRect {
        guard !quick, !search.isHidden else { return .null }
        // Stop at the editor's leading edge so selecting text stays native.
        let leading = search.bounds.divided(atDistance: search.searchTextBounds.minX, from: .minXEdge).slice
        return search.convert(leading, to: self).insetBy(dx: 0, dy: -5)
    }
    var panelBar: CGFloat { quick ? 62 : 0 }
    private var tracking: NSTrackingArea?
    var thumbnails: [String: NSImage] = [:]
    var requested: Set<String> = []
    var icons: [String: NSImage] = [:]
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(owner: DesktopAssistantController, quick: Bool) {
        self.quick = quick
        controller = owner
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 510))
        setAccessibilityLabel(quick ? "桌面快速取用" : "分组桌面")
        let cell = DesktopSearchCell(textCell: "")
        search.cell = cell
        search.isEditable = true
        search.cell?.isScrollable = true
        search.placeholderString = Self.searchHint
        search.delegate = self
        search.controlSize = .large
        search.font = Self.searchFont
        search.isBordered = true
        search.drawsBackground = false
        search.focusRingType = .none
        search.sendsSearchStringImmediately = true
        cell.searchButtonCell = DesktopSearchButton.replacing(
            cell.searchButtonCell, in: search, symbol: "magnifyingglass", label: "搜索", colors: [.white])
        cell.cancelButtonCell = DesktopSearchButton.replacing(
            cell.cancelButtonCell, in: search, symbol: "xmark.circle.fill", label: "清除搜索", colors: [.black, .white])
        editor.delegate = self
        editor.font = .systemFont(ofSize: 15)
        editor.isHidden = true
        addSubview(search)
        addSubview(editor)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { controller?.hoverPreview.cancel(on: self); return }
        center.addObserver(self, selector: #selector(keyChanged), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(keyChanged), name: NSWindow.didResignKeyNotification, object: window)
    }

    @objc private func keyChanged() {
        if window?.isKeyWindow == true { refreshSelectionPreview() }
        else {
            cancelTrashPress()
            controller?.hoverPreview.cancel(on: self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        DispatchQueue.main.async { [weak self] in self?.refreshSelectionPreview() }
        return true
    }

    override func resignFirstResponder() -> Bool {
        controller?.hoverPreview.cancel(on: self)
        return super.resignFirstResponder()
    }

    func updateSearchAppearance(_ reading: DesktopInk) {
        let dark = reading.dark
        let placeholder = NSAttributedString(
            string: searchPrompt, attributes: [.font: Self.searchFont, .foregroundColor: reading.secondary(0.76)])
        if search.placeholderAttributedString != placeholder {
            search.placeholderAttributedString = placeholder
        }
        guard dark != darkSearch, let cell = search.cell as? NSSearchFieldCell else { return }
        darkSearch = dark
        let ink: NSColor = dark ? .black : .white
        search.appearance = NSAppearance(named: dark ? .aqua : .darkAqua)
        search.textColor = ink
        search.currentEditor()?.textColor = ink
        cell.searchButtonCell = DesktopSearchButton.replacing(
            cell.searchButtonCell, in: search, symbol: "magnifyingglass", label: "搜索", colors: [ink])
        cell.cancelButtonCell = DesktopSearchButton.replacing(
            cell.cancelButtonCell, in: search, symbol: "xmark.circle.fill", label: "清除搜索",
            colors: [dark ? .white : .black, ink])
        search.needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let region = NSTrackingArea(
            rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self)
        addTrackingArea(region)
        tracking = region
    }

    override func layout() {
        super.layout()
        reload()
    }
    var viewport: NSRect { quick || area.isEmpty ? bounds : area }
    var boardBounds: NSRect {
        let margin = CGFloat(controller?.settings.style.margin ?? 22)
        var box = viewport.insetBy(dx: quick ? 6 : margin, dy: quick ? 0 : margin)
        box.origin.y += panelBar
        box.size.height = max(0, box.height - panelBar)
        return box
    }

    func flash(_ ids: Set<String>) {
        highlighted = ids
        highlightEnd = ProcessInfo.processInfo.systemUptime + 1.2
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.22) { [weak self] in self?.needsDisplay = true }
    }

    func scrollTo(_ section: DesktopSection, value: CGFloat) {
        var state = DesktopScrollState()
        state.remember(section, at: value)
        scrollStates[section.group.id] = state
    }

    func expireRecent() {
        guard let owner = controller, let recent = owner.organization.group(DesktopGroup.recent) else { return }
        if owner.rows(recent, query: search.stringValue, filterTags: !quick).entries.count != recentCount { reload() }
    }
    func reload() {
        guard let owner = controller, bounds.width > 0, bounds.height > panelBar else { return }
        let box = boardBounds
        let gap = CGFloat(owner.settings.style.gap)
        var state = groupPreview ?? owner.organization
        if let resize { state.weights = resize.preview }
        let query = search.stringValue
        revealButton?.selectedSegment = owner.revealed ? 1 : 0
        if quick, !filtering, owner.panelGroup == DesktopGroup.recent,
            let recent = owner.organization.group(DesktopGroup.recent),
            owner.rows(recent, query: "", filterTags: false).entries.isEmpty
        {
            owner.panelGroup = nil
        }
        if !quick {
            if filtering, lastLayoutBox != box {
                // Never freeze frames from a previous display or zoom level.
                if frozen != nil { scrollStates = savedScroll }
                frozen = nil
                sections.removeAll()
            }
            lastLayoutBox = box
            if filtering, frozen == nil, !sections.isEmpty {
                savedScroll = scrollStates
                freezeSearchLayout()
                scrollStates = [:]
            } else if !filtering, frozen != nil {
                scrollStates = savedScroll
                frozen = nil
            }
        }
        var groups: [String: DesktopGroup] = [:]
        var rows: [String: DesktopRows] = [:]
        var heights: [String: CGFloat] = [:]
        let sort = state.columns.flatMap { $0 }
        for var g in state.groups {
            if g.id == DesktopGroup.search && quick || g.id == DesktopGroup.disks && !owner.settings.showDisks { continue }
            if quick && filtering && g.id == DesktopGroup.recent { continue }
            let row = owner.rows(g, query: query, filterTags: !quick)
            if g.id == DesktopGroup.recent { recentCount = row.entries.count }
            if quick {
                if filtering && row.entries.isEmpty && row.dividers.isEmpty { continue }
                g.collapsed =
                    !filtering && owner.panelGroup != g.id && !(owner.panelGroup == nil && g.id == DesktopGroup.recent)
            }
            rows[g.id] = row
            groups[g.id] = g
            // During a drag, preview the landing position that will remain after clearing the query.
            let sizing = draggingGroup == DesktopGroup.search && filtering
                ? owner.rows(g, query: "", filterTags: false) : row
            if g.id == DesktopGroup.search {
                heights[g.id] = 46
            } else if g.collapsed || g.id == DesktopGroup.recent && sizing.entries.isEmpty {
                heights[g.id] = DesktopLayout.header
            } else {
                var h = max(DesktopLayout.row, sizing.height)
                if g.id == DesktopGroup.recent && !recentExpanded { h = min(h, DesktopLayout.row * 3) }
                heights[g.id] = DesktopLayout.header + h + 9
            }
        }
        for s in sections
        where !s.group.collapsed && groups[s.group.id]?.collapsed == true
            && (selectionGroup == s.group.id || selectionGroup == nil)
        {
            selection.subtract(s.entries.map(\.id))
        }
        sections.removeAll(keepingCapacity: true)
        if quick {
            let ids = [DesktopGroup.recent] + sort.filter { $0 != DesktopGroup.recent }
            panelHeight = heights.values.reduce(0, +)
            panelOffset = min(max(0, panelOffset), max(0, panelHeight - box.height))
            columns = [
                .init(
                    source: 0, ids: ids.filter { heights[$0] != nil }, frame: box,
                    heights: ids.compactMap { heights[$0] }, top: box.minY - panelOffset)
            ]
        } else {
            let cols = DesktopLayout.columns(state, heights: heights, box: box, gap: gap, horizontal: 0)
            width = max(0, (cols.last?.frame.maxX ?? box.minX) - box.minX)
            horizontal = min(max(0, horizontal), max(0, width - box.width))
            columns = cols
        }
        for col in columns {
            var y = col.top
            for (index, pair) in zip(col.ids, col.heights).enumerated() {
                let (id, height) = pair
                if index == col.bottomStart { y += col.extraGap }
                guard let group = groups[id], let row = rows[id] else { continue }
                let rect = NSRect(x: col.frame.minX - horizontal, y: y, width: col.frame.width, height: height)
                let frame = draggingGroup == DesktopGroup.search
                    ? rect : (frozen?[id]?.offsetBy(dx: frozenHorizontal - horizontal, dy: 0) ?? rect)
                y += height + (quick ? 0 : gap)
                var section = DesktopSection(group: group, frame: frame, rows: row, offset: 0)
                if !quick, !section.body.isEmpty, !group.collapsed {
                    let scroll = scrollStates[id] ?? DesktopScrollState(follows: !filtering && group.ordinary)
                    section.offset = scroll.resolve(section)
                    if !filtering && scrollStates[id] == nil { scrollTo(section, value: section.offset) }
                }
                sections.append(section)
            }
        }
        selection.formIntersection(sections.flatMap { accessible($0) }.map(\.id))
        if quick {
            let fieldHeight = ceil(search.intrinsicContentSize.height)
            search.isHidden = false
            search.frame = NSRect(
                x: 21, y: round(panelSearchFrame.midY - fieldHeight / 2), width: bounds.width - 42, height: fieldHeight)
        } else if let section = sections.first(where: { $0.group.id == DesktopGroup.search }) {
            // The bordered cell gives the editor a 1 pt inset on each side. Its intrinsic
            // height includes extra space below the text that varies with desktop zoom.
            let height = ceil(Self.searchFont.ascender - Self.searchFont.descender) + 2
            search.frame = section.frame.insetBy(dx: 8, dy: (section.frame.height - height) / 2)
            search.isHidden = owner.groupsHidden || !box.contains(search.frame) || draggingGroup == DesktopGroup.search
            if let tag = state.tags.first(where: { $0.id == owner.filtering }) {
                searchPrompt = "筛选 · \(tag.name)  (Esc)"
            } else {
                searchPrompt = search.searchTextBounds.width >= Self.hintWidth ? Self.searchHint : "文件名、标签、分隔线"
            }
        }
        if owner.groupsHidden && !quick {
            sections.removeAll()
            columns.removeAll()
            selection.removeAll()
        }
        if marqueeSession == nil { resolveFocus() }
        updateVisibleRows()
        if marquee != nil { refreshMarquee() }
        handles = makeResizeHandles()
        syncGlass()
        owner.hoverPreview.revalidate(self)
        resumeFollowing()
        window?.invalidateCursorRects(for: self)
        BackgroundCursor.refresh(self)
        needsDisplay = true
    }

    func updateVisibleRows() {
        guard let owner = controller else { return }
        removeAllToolTips()
        let box = boardBounds
        for section in sections {
            for i in section.visible(in: box) {
                let visible = section.rect(i).intersection(section.body).intersection(box)
                let button = section.trashButton(i, in: box)
                if let button { addToolTip(button, owner: self, userData: nil) }
                if !owner.settings.hover.enabled && !visible.isEmpty {
                    var label = visible
                    if let button { label.size.width = button.minX - label.minX }
                    addToolTip(label, owner: self, userData: nil)
                }
                if !filtering && section.group.ordinary
                    && (quick ? window?.isVisible == true : owner.desktopVisible)
                    && draggingGroup == nil && visible.height >= DesktopLayout.row - 1
                    && visible.width >= section.body.width - 1,
                    owner.unseen.remove(section.entries[i].id) != nil
                {
                    (quick ? owner.surface?.board : owner.quickBoard)?.needsDisplay = true
                }
            }
        }
    }

    func view(
        _ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
        userData data: UnsafeMutableRawPointer?
    ) -> String {
        guard let s = section(at: point), let i = s.index(at: point) else { return "" }
        let name = s.entries[i].name
        if trashHit(at: point) != nil {
            return s.group.id == DesktopGroup.recent ? "将原文件「\(name)」移到废纸篓" : "将「\(name)」移到废纸篓"
        }
        return controller?.settings.hover.enabled == false ? name : ""
    }
    func freezeSearchLayout() {
        frozen = Dictionary(uniqueKeysWithValues: sections.map { ($0.group.id, $0.frame) })
        frozenHorizontal = horizontal
    }
    func focusSearch() {
        if !quick {
            controller?.groupsHidden = false
            reload()
            if let f = sections.first(where: { $0.group.id == DesktopGroup.search })?.frame {
                horizontal += min(0, f.minX - boardBounds.minX) + max(0, f.maxX - boardBounds.maxX)
                reload()
            }
        }
        window?.makeFirstResponder(search)
    }
    func finishSearch() {
        search.stringValue = ""
        window?.makeFirstResponder(self)
        popover?.close()
        reload()
        controller?.flush()
    }

    func controlTextDidBeginEditing(_ obj: Notification) { needsDisplay = true }
    func controlTextDidChange(_ obj: Notification) {
        guard obj.object as? NSSearchField === search else { return }
        panelOffset = 0
        popover?.close()
        if !quick && frozen != nil && filtering { scrollStates = [:] }
        reload()
        if quick && !filtering { controller?.surface?.board.resumeFollowing() }
    }
    func controlTextDidEndEditing(_ obj: Notification) {
        needsDisplay = true
        if obj.object as? NSTextField === editor { endEditing(commit: true) }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        let cancel = commandSelector == #selector(cancelOperation(_:))
        let enter = commandSelector == #selector(insertNewline(_:))
        if textView.hasMarkedText() { return false }
        if control === editor && (cancel || enter) {
            endEditing(commit: enter)
            if editing == nil { window?.makeFirstResponder(self) }
            return true
        }
        if cancel {
            finishSearch()
            return true
        }
        if enter {
            window?.makeFirstResponder(self)
            if let first = sections.first(where: { !accessible($0).isEmpty }) {
                let row = DesktopRow(section: first, index: 0)
                selectRow(row)
                revealSelection(row)
            }
            return true
        }
        return false
    }

    func cancelTransient() {
        wallpaper.reset()
        BackgroundCursor.end(self)
        controller?.hoverPreview.cancel(on: self)
        followTimers.values.forEach { $0.invalidate() }
        followTimers.removeAll()
        awaitingFollow.removeAll()
        importTargets.removeAll()
        endEditing(commit: false)
        resetPointer()
        if frozen != nil { scrollStates = savedScroll }
        frozen = nil
        popover?.close()
    }
    func selectEditorText() {
        editor.currentEditor()?.selectedRange = NSRange(location: 0, length: (editor.stringValue as NSString).length)
    }
    func beginEdit(_ target: DesktopEdit, text: String, frame: CGRect) {
        controller?.hoverPreview.cancel()
        guard editing == nil, let window else { return }
        editing = target
        editor.frame = CGRect(
            x: max(frame.minX, boardBounds.minX), y: max(boardBounds.minY, min(frame.minY, boardBounds.maxY - 28)),
            width: min(frame.width, boardBounds.width), height: 28)
        editor.stringValue = text
        editor.isHidden = false
        window.makeKey()
        // selectText(_:) starts a second session and ends this one on macOS 27.
        guard window.makeFirstResponder(editor), editor.currentEditor() != nil else {
            editing = nil
            editor.isHidden = true
            return
        }
        selectEditorText()
        if case .file(let item) = target, !item.folder, !item.url.pathExtension.isEmpty {
            editor.currentEditor()?.selectedRange = NSRange(
                location: 0, length: ((text as NSString).deletingPathExtension as NSString).length)
        }
    }

    func editFile(_ item: DesktopItem) {
        guard !item.volume else { return }
        for s in selectionOrder where !s.group.collapsed {
            guard let i = s.entries.firstIndex(where: { $0.id == item.id }),
                s.rect(i).intersects(s.body.intersection(boardBounds))
            else { continue }
            let rect = s.rect(i)
            beginEdit(
                .file(item), text: item.name,
                frame: CGRect(x: rect.minX + 49, y: rect.midY - 14, width: rect.width - 52, height: 28))
            return
        }
    }
    private var endingEdit = false
    func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
        control !== editor || endingEdit || validEdit()
    }
    private func validEdit() -> Bool {
        guard let editing, let owner = controller else { return true }
        let name = editor.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch editing {
        case .group(let id): return owner.organization.group(id)?.name == name || owner.validGroupName(name)
        case .file(let item):
            guard (try? DesktopFileOperations.validate(name)) != nil else {
                owner.feedback("请输入有效名称")
                return false
            }
            if let file = try? DesktopFile.existing(owner.root.appendingPathComponent(name)), file.stamp != item.stamp {
                owner.feedback("已有同名项目，请换个名字")
                return false
            }
        case .part: break
        }
        return true
    }
    func endEditing(commit: Bool) {
        guard !endingEdit else { return }
        endingEdit = true
        defer { endingEdit = false }
        if commit && !validEdit() {
            selectEditorText()
            return
        }
        guard let editing, let owner = controller else { return }
        let name = editor.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if commit {
            switch editing {
            case .group(let id):
                if owner.organization.group(id)?.name != name {
                    owner.change { $0.edit(id) { $0.name = name } }
                }
            case .file(let item):
                if name != item.name {
                    owner.rename(item, to: name)
                }
            case .part(let id, let part):
                owner.change { state in
                    state.edit(id) { group in
                        if let i = group.parts.firstIndex(where: { $0.id == part }) {
                            group.parts[i].title = name
                            group.prune()
                        }
                    }
                }
            }
        }
        switch editing {
        case .group(let id), .part(let id, _): touch(id)
        case .file(let item): touchGroups(containing: [item.id])
        }
        self.editing = nil
        editor.abortEditing()
        editor.isHidden = true
        if window?.firstResponder === editor { window?.makeFirstResponder(self) }
        owner.flush()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        if searchDragRect.contains(convert(point, from: superview)) { return self }
        return super.hitTest(point)
    }
    func backgroundCursor(at point: CGPoint) -> NSCursor? {
        guard controller?.menuTracking.isActive == false, !inLiveResize, down == nil,
            sourceIDs.isEmpty, incoming == nil else { return nil }
        if resizeHandle(at: point) != nil { return .columnResize }
        if trashHit(at: point) != nil { return .pointingHand }
        if searchDragRect.contains(point) { return .openHand }
        if !search.isHidden, search.searchTextBounds.contains(search.convert(point, from: self)) { return .iBeam }
        if !editor.isHidden, editor.frame.contains(point) { return .iBeam }
        if let s = section(at: point), s.title.contains(point), clickableTitle(s) {
            return editableName(s).contains(point) ? .iBeam : .pointingHand
        }
        return nil
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        updateHover(convert(event.locationInWindow, from: nil))
        BackgroundCursor.update(self, at: event.locationInWindow)
    }
    override func mouseExited(with event: NSEvent) {
        cancelTrashPress()
        BackgroundCursor.end(self)
        updateHover(NSPoint(x: -1, y: -1))
    }
    override func mouseDown(with event: NSEvent) { pointerDown(event) }
    override func mouseUp(with event: NSEvent) {
        pointerUp(event)
        refreshSelectionPreview()
    }
    override func mouseDragged(with event: NSEvent) { pointerDragged(event) }
    override func rightMouseDown(with event: NSEvent) { contextMenu(event) }
    override func scrollWheel(with event: NSEvent) { scroll(event) }
    override func keyDown(with event: NSEvent) {
        if !handleKey(event) { super.keyDown(with: event) }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.contains(.command), handleKey(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { controller?.hoverPreview.cancel(); return updateDrop(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { updateDrop(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { clearDrop(); refreshSelectionPreview() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { commitDrop(sender) }
    override func draggingEnded(_ sender: NSDraggingInfo) { clearDrop(); refreshSelectionPreview() }

    override func draw(_ dirtyRect: NSRect) { paint(dirtyRect) }
    override func resetCursorRects() {
        super.resetCursorRects()
        if canShowTrash {
            let box = boardBounds
            for section in sections {
                for i in section.visible(in: box) {
                    if let button = section.trashButton(i, in: box) { addCursorRect(button, cursor: .pointingHand) }
                }
            }
        }
        for s in sections where clickableTitle(s) {
            let title = s.title.intersection(boardBounds)
            guard !title.isEmpty else { continue }
            let name = editableName(s).intersection(title)
            if name.isEmpty {
                addCursorRect(title, cursor: .pointingHand)
            } else {
                // Cursor rectangles cannot overlap reliably.
                let (above, rest) = title.divided(atDistance: name.minY - title.minY, from: .minYEdge)
                let (middle, below) = rest.divided(atDistance: name.height, from: .minYEdge)
                let (left, tail) = middle.divided(atDistance: name.minX - middle.minX, from: .minXEdge)
                let right = tail.divided(atDistance: name.width, from: .minXEdge).remainder
                for r in [above, below, left, right] where !r.isEmpty { addCursorRect(r, cursor: .pointingHand) }
                addCursorRect(name, cursor: .iBeam)
            }
        }
        if !searchDragRect.isNull { addCursorRect(searchDragRect, cursor: .openHand) }
        for handle in handles {
            for region in handle.regions { addCursorRect(region, cursor: .columnResize) }
        }
    }
}
