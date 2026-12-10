import AppKit

// The selectable units are leaves: a directory subtotal and its children must never
// both contribute to the selected total. A zero-line leaf still has a checkbox.
struct DirectorySelection {
    let leaves: [LineGroup]
    private var excluded: Set<LineGroup> = []
    private(set) var lines: Int
    var isAll: Bool { excluded.isEmpty }
    var isNone: Bool { excluded.count == leaves.count }

    private let unavailableExclusions: Set<String>
    var excludedPaths: Set<String> { unavailableExclusions.union(excluded.lazy.map(\.relativePath)) }

    init(groups: [LineGroup], restoring paths: Set<String> = [], partial: Bool = false) {
        var files: [LineGroup] = []
        for group in groups { group.forEachLeaf { files.append($0) } }
        leaves = files
        let restored = Set(files.filter { paths.contains($0.relativePath) })
        excluded = restored
        unavailableExclusions = partial ? paths.subtracting(files.lazy.map(\.relativePath)) : []
        lines = files.reduce(0) { $0 + (restored.contains($1) ? 0 : $1.lines) }
    }

    func state(of group: LineGroup) -> NSControl.StateValue {
        if group.children.isEmpty { return excluded.contains(group) ? .off : .on }
        let first = state(of: group.children[0])
        return group.children.dropFirst().contains { state(of: $0) != first } ? .mixed : first
    }

    mutating func toggle(_ group: LineGroup) {
        let enable = state(of: group) != .on
        group.forEachLeaf { leaf in
            if enable {
                if excluded.remove(leaf) != nil { lines += leaf.lines }
            } else if excluded.insert(leaf).inserted {
                lines -= leaf.lines
            }
        }
    }

    mutating func setAll(_ enable: Bool) {
        excluded = enable ? [] : Set(leaves)
        lines = enable ? leaves.reduce(0) { $0 + $1.lines } : 0
    }
}

private extension LineGroup {
    func forEachLeaf(_ visit: (LineGroup) -> Void) {
        if children.isEmpty { visit(self) }
        else { for child in children { child.forEachLeaf(visit) } }
    }
}

// On short displays the entire result remains reachable after both lists have
// yielded their spare height. Normal-sized windows scroll only inside the lists.
private final class ResultDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class ResultScrollView: NSScrollView {
    var minimumDocumentHeight: CGFloat = 0 {
        didSet { fitDocument(); needsLayout = true }
    }

    override func layout() {
        super.layout()
        fitDocument()
    }

    private func fitDocument() {
        guard let documentView else { return }
        var size = contentView.bounds.size
        guard size.width > 0 else { return }
        size.height = max(minimumDocumentHeight, size.height)
        if documentView.frame.size != size { documentView.setFrameSize(size) }
    }
}

private final class DirectoryOutline: NSOutlineView {
    var toggleSelected: ((LineGroup) -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " ", selectedRow >= 0,
           let item = item(atRow: selectedRow) as? LineGroup {
            toggleSelected?(item)
        } else {
            super.keyDown(with: event)
        }
    }
}

@MainActor
final class FileToolResultPanel: NSPanel, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let body = NSStackView()
    private var outerScroll: ResultScrollView?
    private let minimumWidth: CGFloat = 464
    private let minimumListHeight: CGFloat = 70
    private let margin: CGFloat = 24
    private var groups: [LineGroup] = []
    private let outline = DirectoryOutline()
    private var selection = DirectorySelection(groups: [])
    private let number = NSTextField(labelWithString: "")
    private let caption = NSTextField(labelWithString: "")
    private var totalLabel = ""
    private let controls = NSStackView()
    private let selectAll = NSButton()
    private let clearAll = NSButton()
    private let scroll = NSScrollView()
    private let disclosure = NSButton()
    private var detailsBottom: NSLayoutConstraint!
    private var scrollWidth: NSLayoutConstraint?
    private var compactHeight: CGFloat = 180
    private var trend: GitLineTrend?
    private var trendRepository: GitLineTrend.Repository?
    private var trendTask: Task<Void, Never>?
    private let trendSection = NSStackView()
    private let trendView = LineTrendView()
    private var timeline: TrendTimeline?
    private let dateControl = TrendDateRangeControl()
    private let dateLabel = NSTextField(labelWithString: "")
    private let dateHeading = NSStackView()
    private let allDates = NSButton(title: "全部日期", target: nil, action: nil)
    private let history = CommitHistoryView()
    private var directoryPreferredHeight: NSLayoutConstraint?
    private let trendBranchLabel = NSTextField(labelWithString: "")
    private let trendBranchMenu = ResultMenuButton(frame: .zero, pullsDown: true)
    private let trendCommits = NSTextField(labelWithString: "")
    private let trendStatus = NSTextField(labelWithString: "")
    var hasManualSize = false
    private let reselectButton = NSButton()
    private let refreshSpinner = NSProgressIndicator()
    var onRefresh: ((FileToolResultPanel) -> Void)?
    private let locationMenu = ResultLocationButton(frame: .zero, pullsDown: true)
    private let reselect: () -> Void
    let target: URL
    var locationChoices: NSMenu? { locationMenu.numberOfItems > 0 ? locationMenu.menu : nil }
    private let favoriteButton = NSButton()
    private let favoriteError = NSTextField(labelWithString: "收藏保存失败")
    private let toggleFavorite: () async throws -> Bool
    private let canAddFavorite: Bool
    private let saveSelection: (Set<String>) throws -> Void
    private let retrySelection = NSButton(title: "重试", target: nil, action: nil)
    private var isFavorite: Bool
    var excludedPaths: Set<String> { selection.excludedPaths }

    init(_ message: FileTool.Message, isFavorite: Bool, screen: NSScreen? = nil,
         excludedPaths: Set<String>, saveSelection: @escaping (Set<String>) throws -> Void,
         toggleFavorite: @escaping () async throws -> Bool,
         reselect: @escaping () -> Void) {
        self.saveSelection = saveSelection
        self.isFavorite = isFavorite
        self.toggleFavorite = toggleFavorite
        if case .lines = message.content { canAddFavorite = true } else { canAddFavorite = false }
        self.reselect = reselect
        target = message.target
        var initialFrame = NSRect(x: 0, y: 0, width: 464, height: 180)
        if let screen {
            initialFrame.origin = NSPoint(x: screen.visibleFrame.midX - initialFrame.width / 2,
                                          y: screen.visibleFrame.midY - initialFrame.height / 2)
        }
        super.init(contentRect: initialFrame,
                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        title = message.tool.title
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isFloatingPanel = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        addTitlebarAction(for: message.tool)
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 12
        body.translatesAutoresizingMaskIntoConstraints = false
        let content = contentView!
        var document = content
        if case .lines(let count) = message.content, count.repositoryRoot != nil {
            let outer = ResultScrollView(frame: content.bounds)
            outerScroll = outer
            outer.translatesAutoresizingMaskIntoConstraints = false
            outer.drawsBackground = false
            outer.hasVerticalScroller = true
            outer.autohidesScrollers = true
            outer.verticalScrollElasticity = .none
            content.addSubview(outer)
            document = ResultDocumentView(frame: content.bounds)
            outer.documentView = document
            NSLayoutConstraint.activate([
                outer.leadingAnchor.constraint(equalTo: content.leadingAnchor), outer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                outer.topAnchor.constraint(equalTo: content.topAnchor), outer.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
        document.addSubview(body)
        detailsBottom = body.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -margin)
        let bottomLimit = body.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -margin)
        // Branch loading can reveal rows before the scroll document has grown.
        // Let the bottom edge move during that layout pass.
        if outerScroll != nil {
            detailsBottom.priority = .init(999)
            bottomLimit.priority = .init(999)
        }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumWidth),
            body.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: margin),
            body.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -margin),
            body.topAnchor.constraint(equalTo: document.topAnchor, constant: margin),
            bottomLimit
        ])

        let titleFont = NSFont.systemFont(ofSize: 14, weight: .medium)
        let targetName = message.target.lastPathComponent
        let name: NSView
        if message.tool == .count {
            locationMenu.isBordered = false
            locationMenu.controlSize = .small
            locationMenu.font = titleFont
            locationMenu.cell?.lineBreakMode = .byTruncatingMiddle
            locationMenu.addItem(withTitle: targetName)
            locationMenu.setAccessibilityLabel("\(targetName)，选择统计位置")
            locationMenu.absolutePath = message.target.path
            locationMenu.setAccessibilityHelp(message.target.path)
            name = locationMenu
        } else {
            let label = NSTextField(labelWithString: targetName)
            label.font = titleFont
            label.lineBreakMode = .byTruncatingMiddle
            label.toolTip = message.target.path
            name = label
        }
        let icon = NSImageView()
        let isFile: Bool
        if case .lines(let count) = message.content { isFile = !count.isDirectory }
        else { isFile = message.tool == .count && !message.target.hasDirectoryPath }
        icon.image = NSImage(systemSymbolName: isFile ? "doc.text" : "folder", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        let heading = NSStackView(views: [icon, name])
        heading.alignment = .centerY
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        heading.setVisibilityPriority(.mustHold, for: name)
        if canAddFavorite || isFavorite {
            favoriteButton.isBordered = false
            favoriteButton.title = ""
            favoriteButton.imagePosition = .imageOnly
            favoriteButton.target = self
            favoriteButton.action = #selector(changeFavorite)
            favoriteButton.controlSize = .small
            favoriteButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            heading.setCustomSpacing(4, after: name)
            heading.addArrangedSubview(favoriteButton)
            heading.setVisibilityPriority(.mustHold, for: favoriteButton)
            favoriteButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
            favoriteButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true
            updateFavorite(isFavorite)
        }
        if message.tool == .count {
            favoriteError.textColor = .systemRed
            favoriteError.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            favoriteError.isHidden = true
            heading.addArrangedSubview(favoriteError)
            retrySelection.target = self
            retrySelection.action = #selector(persistSelection)
            retrySelection.bezelStyle = .accessoryBarAction
            retrySelection.isHidden = true
            heading.addArrangedSubview(retrySelection)
        }
        heading.addArrangedSubview(NSView())
        addRow(heading)
        switch message.content {
        case .lines(let count):
            let label = count.issues.count == 0 ? "总行数" : "已统计行数"
            addMetric(count.lines, unit: "行", label: label)
            selection = DirectorySelection(groups: count.groups, restoring: excludedPaths, partial: count.issues.count > 0)
            if !count.groups.isEmpty {
                addDirectoryDetails(count.groups, total: count.lines)
            }
            if isFavorite, count.isDirectory, count.issues.count == 0,
               !excludedPaths.isEmpty, selection.excludedPaths != excludedPaths {
                // Drop paths observed to be gone. If recreated later they count as new files.
                persistSelection()
            }
            if let reason = count.issues.first { addNote("部分内容未能读取。\n" + reason, warning: true) }
            if let row = body.arrangedSubviews.last { body.setCustomSpacing(8, after: row) }
            addNote(count.isDirectory
                    ? "统计代码、脚本、文档和配置，包含空行和注释。跳过点号开头的隐藏项、常见依赖、构建产物、数据和生成文件。无符合口径的目录显示 0 行。"
                    : "按所选文件的实际行数统计，包含空行和注释。")
        case .cleanup(let result):
            addMetric(result.total, unit: "个文件", label: "共清理")
            separator()
            addCategory("Finder 文件夹记录（.DS_Store）", count: result.finderRecords)
            addCategory("Mac 文件附加信息（._）", count: result.appleDoubleFiles)
            if let reason = result.issues.first {
                addNote("有 \(result.issues.count) 项处理失败。\n" + reason, warning: true)
            } else if result.total == 0 {
                addNote("未发现可清理的 Mac 附加文件")
            }
        case .failure(let reason):
            selection = DirectorySelection(groups: [], restoring: excludedPaths, partial: true)
            addNote(message.tool == .count ? "无法统计行数" : "未能清理目录", warning: true)
            addNote(reason)
        }
        compactHeight = ceil(body.fittingSize.height) + margin * 2
        outerScroll?.minimumDocumentHeight = compactHeight
        contentMinSize = NSSize(width: minimumWidth, height: compactHeight)
        resizeContent(height: compactHeight)
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }

    func setActionsEnabled(_ enabled: Bool) {
        reselectButton.isEnabled = enabled
        locationMenu.isEnabled = enabled
        favoriteButton.isEnabled = enabled
    }

    func inheritLayout(from previous: FileToolResultPanel) {
        hasManualSize = previous.hasManualSize
        let width = max(frame.width, previous.frame.width)
        let height = hasManualSize ? max(frame.height, previous.frame.height) : frame.height
        let target = NSRect(x: previous.frame.minX, y: previous.frame.maxY - height, width: width, height: height)
        setFrame(constrainFrameRect(target, to: previous.screen), display: false)
    }

    func restoreDisclosures(from previous: FileToolResultPanel) {
        history.setExpanded(previous.history.isExpanded)
        guard !groups.isEmpty else { return }
        func restore(_ old: [LineGroup], into new: [LineGroup]) {
            let expanded = Dictionary(uniqueKeysWithValues: old.filter {
                !$0.children.isEmpty && previous.outline.isItemExpanded($0)
            }.map { ($0.relativePath, $0) })
            guard !expanded.isEmpty else { return }
            for item in new {
                guard let prior = expanded[item.relativePath] else { continue }
                outline.expandItem(item)
                restore(prior.children, into: item.children)
            }
        }
        restore(previous.groups, into: groups)
        if previous.disclosure.state == .on {
            disclosure.state = .on
            toggleDetails()
        }
    }

    func loadTrend(in root: URL) {
        readTrend({ try GitLineTrend.inspect(root) }) { panel, result in
            switch result {
            case .success(let repository):
                guard !repository.branches.isEmpty else { return }
                panel.addTrendSection(repository)
                if let branch = repository.checkedOut { panel.loadBranch(branch, in: repository) }
            case .failure:
                let note = panel.addNote("提交趋势暂不可用。")
                panel.compactHeight += ceil(panel.body.spacing + note.fittingSize.height)
                panel.sizeForContents()
            }
        }
    }

    func cancelTrend() {
        trendTask?.cancel()
        trendTask = nil
    }

    @objc private func selectTrendBranch(_ sender: NSMenuItem) {
        guard let branch = sender.representedObject as? String, let repository = trendRepository else { return }
        loadBranch(branch, in: repository)
    }

    private func loadBranch(_ branch: String, in repository: GitLineTrend.Repository) {
        cancelTrend()
        if trend?.branch == branch {
            setTrendStatus(historyNote)
            sizeForContents()
            return
        }
        setTrendStatus("正在读取分支历史…")
        sizeForContents()
        readTrend({ try GitLineTrend.load(in: repository, branch: branch) }) { panel, result in
            switch result {
            case .success(let value): panel.showTrend(value)
            case .failure:
                panel.setTrendStatus("无法读取所选分支的历史。")
                panel.sizeForContents()
            }
        }
    }

    private func readTrend<Value: Sendable>(_ load: @escaping @Sendable () throws -> Value,
                                           apply: @escaping (FileToolResultPanel, Result<Value, Error>) -> Void) {
        let worker = Task.detached(priority: .utility, operation: load)
        trendTask = Task { [weak self] in
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            trendTask = nil
            apply(self, result)
        }
    }

    private func addTrendSection(_ repository: GitLineTrend.Repository) {
        trendRepository = repository
        let title = NSTextField(labelWithString: "提交趋势")
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        let name = NSTextField(labelWithString: repository.root.lastPathComponent)
        let dot = NSTextField(labelWithString: "·")
        for label in [name, dot, trendBranchLabel, trendCommits] {
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingMiddle
        }
        name.toolTip = repository.root.path
        name.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        trendBranchLabel.stringValue = repository.checkedOut ?? ""
        trendBranchLabel.toolTip = repository.checkedOut
        trendBranchLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        trendCommits.setContentCompressionResistancePriority(.required, for: .horizontal)
        trendCommits.isHidden = true

        trendBranchMenu.controlSize = .small
        trendBranchMenu.isBordered = false
        trendBranchMenu.font = .systemFont(ofSize: 12)
        trendBranchMenu.cell?.lineBreakMode = .byTruncatingMiddle
        trendBranchMenu.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        trendBranchMenu.setAccessibilityLabel("提交趋势分支")
        trendBranchMenu.addItem(withTitle: repository.checkedOut ?? "选择分支")
        trendBranchMenu.menu?.autoenablesItems = false
        for branch in repository.branches {
            let item = NSMenuItem(title: branch == repository.checkedOut ? "\(branch)（当前检出）" : branch,
                                  action: #selector(selectTrendBranch(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = branch
            trendBranchMenu.menu?.addItem(item)
        }
        let canChoose = repository.branches.count > 1 || repository.checkedOut == nil
        let branch: NSView = canChoose ? trendBranchMenu : trendBranchLabel
        let heading = NSStackView(views: [title, NSView(), name, dot, branch, trendCommits])
        heading.spacing = 5
        heading.alignment = .centerY

        trendSection.orientation = .vertical
        trendSection.alignment = .leading
        trendSection.spacing = 6
        let dateTitle = NSTextField(labelWithString: "日期范围")
        dateTitle.font = .systemFont(ofSize: 12, weight: .medium)
        dateLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        dateLabel.textColor = .secondaryLabelColor
        allDates.bezelStyle = .accessoryBarAction
        allDates.controlSize = .small
        allDates.target = self
        allDates.action = #selector(resetDates)
        dateHeading.alignment = .centerY
        for item in [dateTitle, dateLabel, NSView(), allDates] { dateHeading.addArrangedSubview(item) }
        dateControl.onDragEnd = { [weak self] in
            guard let self, let timeline else { return }
            showPlot(timeline, window: timeline.window(dateControl.selection))
        }
        dateControl.onChange = { [weak self] offsets in self?.applyDates(offsets, initial: false) }
        history.onToggle = { [weak self] in
            guard let self else { return }
            history.setExpanded(!history.isExpanded)
            sizeForContents()
        }
        for row in [heading, dateHeading, dateControl, trendView, trendStatus, history] {
            trendSection.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: trendSection.widthAnchor).isActive = true
        }
        trendSection.setCustomSpacing(0, after: dateControl)
        dateControl.heightAnchor.constraint(equalToConstant: 24).isActive = true
        dateHeading.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
        trendView.heightAnchor.constraint(equalToConstant: 180).isActive = true
        for view in [dateHeading, dateControl, trendView, history] { view.isHidden = true }
        trendStatus.font = .systemFont(ofSize: 11)
        trendStatus.textColor = .secondaryLabelColor
        trendStatus.isHidden = true
        if let note = body.arrangedSubviews.last { body.setCustomSpacing(16, after: note) }
        let divider = separator()
        addRow(trendSection)
        compactHeight += ceil(16 + divider.fittingSize.height + body.spacing)
        sizeForContents()
    }

    private func showTrend(_ value: GitLineTrend) {
        trend = value
        trendBranchLabel.stringValue = value.branch
        trendBranchLabel.toolTip = value.branch
        trendBranchMenu.item(at: 0)?.title = value.branch
        trendBranchMenu.toolTip = value.branch
        trendBranchMenu.synchronizeTitleAndSelectedItem()
        for item in trendBranchMenu.itemArray.dropFirst() {
            item.state = (item.representedObject as? String) == value.branch ? .on : .off
        }
        if let count = value.commitCount {
            trendCommits.stringValue = value.isShallow ? "· \(count.formatted()) 次本地提交" : "· 共 \(count.formatted()) 次提交"
        } else {
            trendCommits.stringValue = "· 已载入 \(value.points.count.formatted()) 次"
        }
        trendCommits.isHidden = false
        if let timeline = TrendTimeline(branch: value.branch, newestFirst: value.points) {
            self.timeline = timeline
            for view in [dateHeading, dateControl, trendView, history] { view.isHidden = false }
            history.commitLinks = value.commitLinks
            dateControl.show(timeline)
            applyDates(dateControl.selection, initial: true)
        }
        setTrendStatus(historyNote)
        sizeForContents()
    }

    @objc private func resetDates() {
        if let timeline { dateControl.select(0...timeline.lastDayOffset) }
    }

    private func applyDates(_ offsets: ClosedRange<Int>, initial: Bool) {
        guard let timeline else { return }
        let window = timeline.window(offsets)
        let start = window.dates.start.formatted(date: .abbreviated, time: .omitted)
        let end = timeline.day(offsets.upperBound).formatted(date: .abbreviated, time: .omitted)
        dateLabel.stringValue = offsets.lowerBound == offsets.upperBound ? start : "\(start) – \(end)"
        allDates.isHidden = offsets == 0...timeline.lastDayOffset
        showPlot(timeline, window: window)
        history.show(timeline, window: window, initial: initial)
    }

    private func showPlot(_ timeline: TrendTimeline, window: TrendTimeline.Window) {
        trendView.show(timeline, window: window, fullHistory: dateControl.selection == 0...timeline.lastDayOffset,
                       dragging: dateControl.isDragging)
    }

    private var historyNote: String {
        var notes: [String] = []
        if trend?.isIncomplete == true { notes.append("本地提交历史不完整") }
        if timeline?.hasClockSkew == true { notes.append("部分提交时间早于父提交，按记录日期展示，增减按父提交计算") }
        return notes.joined(separator: "。")
    }

    private func setTrendStatus(_ status: String) {
        trendStatus.stringValue = status
        trendStatus.isHidden = status.isEmpty
    }

    private func updateFavorite(_ selected: Bool) {
        let label = selected ? "取消收藏" : "收藏此位置"
        favoriteButton.image = NSImage(systemSymbolName: selected ? "star.fill" : "star", accessibilityDescription: nil)
        favoriteButton.contentTintColor = selected ? .systemOrange : .secondaryLabelColor
        favoriteButton.setAccessibilityLabel(label)
        favoriteButton.toolTip = label
        favoriteButton.isHidden = !selected && !canAddFavorite
    }

    @objc private func changeFavorite() {
        guard favoriteButton.isEnabled else { return }
        let feedback = OperationFeedback(screen: screen)
        favoriteButton.isEnabled = false
        Task {
            defer { favoriteButton.isEnabled = true }
            do {
                let selected = try await toggleFavorite()
                isFavorite = selected
                updateFavorite(selected)
                retrySelection.isHidden = true
                favoriteError.isHidden = true
                feedback.show(selected ? "已收藏" : "已取消收藏")
            } catch { showFavoriteError(error.localizedDescription) }
        }
    }

    func showFavoriteError(_ reason: String, title: String = "收藏保存失败") {
        favoriteError.stringValue = title
        favoriteError.toolTip = reason
        favoriteError.setAccessibilityHelp(reason)
        favoriteError.isHidden = false
    }

    func setRefreshing(_ refreshing: Bool) {
        reselectButton.isHidden = refreshing
        if refreshing { refreshSpinner.startAnimation(nil) } else { refreshSpinner.stopAnimation(nil) }
    }

    private func addTitlebarAction(for tool: FileTool) {
        if tool == .count {
            reselectButton.title = ""
            reselectButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            reselectButton.imagePosition = .imageOnly
            reselectButton.toolTip = "重新统计当前位置"
            reselectButton.setAccessibilityLabel("刷新统计")
            reselectButton.action = #selector(refreshCount)
        } else {
            reselectButton.title = "重新选择"
            reselectButton.toolTip = "重新选择要处理的位置"
            reselectButton.action = #selector(chooseAgain)
        }
        reselectButton.bezelStyle = .accessoryBarAction
        reselectButton.controlSize = .small
        reselectButton.target = self
        reselectButton.sizeToFit()
        let size = reselectButton.frame.size
        reselectButton.translatesAutoresizingMaskIntoConstraints = false
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 12, height: size.height + 4))
        accessory.view.addSubview(reselectButton)
        NSLayoutConstraint.activate([
            reselectButton.leadingAnchor.constraint(equalTo: accessory.view.leadingAnchor),
            reselectButton.centerYAnchor.constraint(equalTo: accessory.view.centerYAnchor)
        ])
        if tool == .count {
            refreshSpinner.style = .spinning
            refreshSpinner.controlSize = .small
            refreshSpinner.isDisplayedWhenStopped = false
            refreshSpinner.setAccessibilityLabel("正在重新统计")
            refreshSpinner.translatesAutoresizingMaskIntoConstraints = false
            accessory.view.addSubview(refreshSpinner)
            NSLayoutConstraint.activate([
                refreshSpinner.centerXAnchor.constraint(equalTo: reselectButton.centerXAnchor),
                refreshSpinner.centerYAnchor.constraint(equalTo: reselectButton.centerYAnchor)
            ])
        }
        accessory.layoutAttribute = .right
        addTitlebarAccessoryViewController(accessory)
    }

    @objc private func chooseAgain() { reselect() }
    @objc private func refreshCount() { onRefresh?(self) }

    private func addRow(_ view: NSView) {
        body.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
    }

    @discardableResult private func addNote(_ text: String, warning: Bool = false) -> NSTextField {
        let note = NSTextField(wrappingLabelWithString: text)
        note.font = .systemFont(ofSize: 12)
        note.textColor = warning ? .labelColor : .secondaryLabelColor
        note.preferredMaxLayoutWidth = minimumWidth - margin * 2
        note.maximumNumberOfLines = 5
        note.lineBreakMode = .byWordWrapping
        note.toolTip = text
        addRow(note)
        return note
    }

    @discardableResult private func separator() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        addRow(line)
        return line
    }

    private func addMetric(_ value: Int, unit: String, label: String) {
        totalLabel = label
        caption.stringValue = label
        caption.textColor = .secondaryLabelColor
        caption.font = .systemFont(ofSize: 12)
        body.addArrangedSubview(caption)
        body.setCustomSpacing(2, after: caption)
        number.stringValue = value.formatted()
        number.font = .monospacedDigitSystemFont(ofSize: 32, weight: .semibold)
        let suffix = NSTextField(labelWithString: unit)
        suffix.textColor = .secondaryLabelColor
        let row = NSStackView(views: [number, suffix])
        row.alignment = .firstBaseline
        row.spacing = 6
        body.addArrangedSubview(row)
    }

    private func addCategory(_ name: String, count: Int) {
        let number = NSTextField(labelWithString: count.formatted())
        number.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let row = NSStackView(views: [NSTextField(labelWithString: name), NSView(), number])
        addRow(row)
    }

    private func addDirectoryDetails(_ entries: [LineGroup], total: Int) {
        groups = entries
        disclosure.title = "目录详情"
        disclosure.isBordered = false
        disclosure.setButtonType(.toggle)
        disclosure.imagePosition = .imageLeading
        disclosure.target = self
        disclosure.action = #selector(toggleDetails)
        updateDisclosure()
        controls.addArrangedSubview(disclosure)
        controls.addArrangedSubview(NSView())
        for (button, title) in [(selectAll, "全选"), (clearAll, "取消全选")] {
            button.title = title
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.target = self
            button.action = #selector(changeAll(_:))
            controls.addArrangedSubview(button)
        }
        addRow(controls)
        outline.toggleSelected = { [weak self] entry in self?.toggleGroup(entry) }
        refreshSelection()

        let path = NSTableColumn(identifier: .init("directory"))
        let amount = NSTableColumn(identifier: .init("lines"))
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        amount.width = max(64, (total.formatted() as NSString).size(withAttributes: [.font: font]).width + 16)
        amount.resizingMask = []
        path.width = minimumWidth - margin * 2 - amount.width - 16
        path.resizingMask = .autoresizingMask
        outline.addTableColumn(path)
        outline.addTableColumn(amount)
        outline.outlineTableColumn = path
        outline.headerView = nil
        outline.style = .plain
        outline.rowHeight = 25
        outline.intercellSpacing = NSSize(width: 2, height: 2)
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.dataSource = self
        outline.delegate = self
        outline.setAccessibilityLabel("文件和目录的统计行数")
        outline.autoresizingMask = [.width]
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        outline.backgroundColor = .clear
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumListHeight).isActive = true
        directoryPreferredHeight = scroll.heightAnchor.constraint(equalToConstant: minimumListHeight)
        directoryPreferredHeight?.priority = .defaultHigh
        outline.reloadData()
    }

    private func updateDisclosure() {
        let open = disclosure.state == .on
        disclosure.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        disclosure.setAccessibilityValue(open ? "已展开" : "已收起")
        selectAll.isHidden = !open
        clearAll.isHidden = !open
    }

    @objc private func toggleDetails() {
        updateDisclosure()
        if disclosure.state == .on {
            let index = body.arrangedSubviews.firstIndex(of: controls)!
            body.insertArrangedSubview(scroll, at: index + 1)
            scrollWidth = scroll.widthAnchor.constraint(equalTo: body.widthAnchor)
            scrollWidth?.isActive = true
        } else {
            scrollWidth?.isActive = false
            body.removeArrangedSubview(scroll)
            scroll.removeFromSuperview()
        }
        sizeForContents()
    }

    private func sizeForContents() {
        let directoryOpen = scroll.superview != nil
        let historyOpen = timeline != nil && history.isExpanded
        let directoryRows = CGFloat(outline.numberOfRows) * (outline.rowHeight + outline.intercellSpacing.height)
        let directoryPreferred = min(240, max(minimumListHeight, directoryRows + 2))
        directoryPreferredHeight?.constant = directoryPreferred
        directoryPreferredHeight?.isActive = directoryOpen && historyOpen
        detailsBottom.isActive = directoryOpen || historyOpen

        let trendRows = trendSection.arrangedSubviews.filter { !$0.isHidden }
        let trendHeight = trendRows.reduce(CGFloat(0)) { height, row in
            height + (row === history ? history.minimumHeight : row.fittingSize.height)
        }
        let trendSpacing = trendRows.dropLast().reduce(CGFloat(0)) { height, row in
            let spacing = trendSection.customSpacing(after: row)
            return height + (spacing == NSStackView.useDefaultSpacing ? trendSection.spacing : spacing)
        }
        let minimum = ceil(compactHeight + trendHeight + trendSpacing + (directoryOpen ? body.spacing + minimumListHeight : 0))
        let desired = minimum + (directoryOpen ? directoryPreferred - minimumListHeight : 0)
            + (historyOpen ? history.preferredViewport - history.minimumViewport : 0)
        let available = screen.map { $0.visibleFrame.height - (frame.height - contentView!.bounds.height) } ?? desired
        outerScroll?.minimumDocumentHeight = minimum
        contentMinSize.height = min(minimum, available)
        resizeContent(height: min(available, max(minimum, hasManualSize ? contentView!.bounds.height : desired)))
    }

    func outlineViewItemDidExpand(_ notification: Notification) { fitExpandedRows() }
    func outlineViewItemDidCollapse(_ notification: Notification) { fitExpandedRows() }

    private func fitExpandedRows() {
        if scroll.superview != nil { sizeForContents() }
    }

    @objc private func changeAll(_ sender: NSButton) {
        selection.setAll(sender === selectAll)
        refreshSelection()
        persistSelection()
    }

    @objc private func checkDirectory(_ sender: NSButton) {
        let row = outline.row(for: sender)
        guard row >= 0, let entry = outline.item(atRow: row) as? LineGroup else { return }
        toggleGroup(entry)
    }

    private func toggleGroup(_ group: LineGroup) {
        selection.toggle(group)
        refreshSelection()
        persistSelection()
    }

    @objc private func persistSelection() {
        guard isFavorite else { return }
        do {
            try saveSelection(excludedPaths)
            if !retrySelection.isHidden { favoriteError.isHidden = true }
            retrySelection.isHidden = true
        } catch {
            showFavoriteError(error.localizedDescription)
            retrySelection.isHidden = false
        }
    }

    private func refreshSelection() {
        number.stringValue = selection.lines.formatted()
        caption.stringValue = selection.isAll ? totalLabel : "已选行数"
        selectAll.isEnabled = !selection.isAll
        clearAll.isEnabled = !selection.isNone
        guard scroll.superview != nil else { return }
        // Refresh the checkbox column without rebuilding the tree or changing its expansion.
        outline.reloadData(forRowIndexes: IndexSet(integersIn: 0..<outline.numberOfRows),
                           columnIndexes: IndexSet(integer: 0))
    }

    private func resizeContent(height: CGFloat) {
        let size = NSSize(width: contentView!.bounds.width, height: height)
        var target = frameRect(forContentRect: NSRect(origin: .zero, size: size))
        target.origin = NSPoint(x: frame.minX, y: frame.maxY - target.height)
        setFrame(constrainFrameRect(target, to: screen), display: true)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? LineGroup)?.children.count ?? groups.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? LineGroup)?.children ?? groups)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let group = item as? LineGroup else { return false }
        return !group.children.isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let group = item as? LineGroup, let id = tableColumn?.identifier else { return nil }
        if tableColumn === outline.outlineTableColumn {
            let button = outline.makeView(withIdentifier: id, owner: self) as? NSButton
                ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(checkDirectory(_:)))
            button.identifier = id
            button.title = group.name
            button.alignment = .left
            button.lineBreakMode = .byTruncatingMiddle
            button.allowsMixedState = true
            button.state = selection.state(of: group)
            button.toolTip = group.name
            return button
        }
        let cell = outline.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? NSTableCellView()
        if cell.textField == nil {
            cell.identifier = id
            let field = NSTextField(labelWithString: "")
            field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            field.alignment = .right
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2)
            ])
        }
        cell.textField?.stringValue = group.lines.formatted()
        cell.toolTip = "共 \(group.lines.formatted()) 行"
        return cell
    }
}
