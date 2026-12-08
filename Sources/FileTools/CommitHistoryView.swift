import AppKit

@MainActor
final class CommitHistoryView: NSStackView, NSTableViewDataSource, NSTableViewDelegate {
    private let heading = NSStackView()
    private let disclosure = NSButton()
    private let count = NSTextField(labelWithString: "")
    private let viewport = NSView()
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let empty = NSTextField(labelWithString: "所选日期没有提交")
    private let detailScroll = NSTextView.scrollableTextView()
    private var detail: NSTextView { detailScroll.documentView as! NSTextView }
    private var detailHeight: NSLayoutConstraint!
    private var timeline: TrendTimeline?
    private var rows = 0..<0
    private let commitHeight: CGFloat = 23
    private let dayHeight: CGFloat = 19
    let minimumViewport: CGFloat = 64
    private(set) var preferredViewport: CGFloat = 64
    var minimumHeight: CGFloat { heading.fittingSize.height + (isExpanded ? spacing + minimumViewport : 0) }
    var isExpanded: Bool { !viewport.isHidden }
    var commitLinks: GitCommitLinks?
    var onToggle: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        orientation = .vertical
        alignment = .leading
        spacing = 4
        disclosure.title = "提交记录"
        disclosure.isBordered = false
        disclosure.imagePosition = .imageLeading
        disclosure.font = .systemFont(ofSize: 13, weight: .medium)
        disclosure.target = self
        disclosure.action = #selector(toggle)
        count.font = .systemFont(ofSize: 12)
        count.textColor = .secondaryLabelColor
        for view in [disclosure, NSView(), count] { heading.addArrangedSubview(view) }
        for view in [heading, viewport] {
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        viewport.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumViewport).isActive = true
        for view in [scroll, empty, detailScroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            viewport.addSubview(view)
        }
        detail.isRichText = true
        detail.isEditable = false
        detail.isSelectable = true
        detail.drawsBackground = false
        detailScroll.drawsBackground = false
        detailScroll.autohidesScrollers = true
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.textContainerInset = NSSize(width: 0, height: 2)
        detail.textContainer?.lineFragmentPadding = 0
        detailHeight = detailScroll.heightAnchor.constraint(equalToConstant: 0)
        detailScroll.isHidden = true
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: viewport.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: viewport.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: viewport.topAnchor), scroll.bottomAnchor.constraint(equalTo: detailScroll.topAnchor),
            detailScroll.leadingAnchor.constraint(equalTo: viewport.leadingAnchor), detailScroll.trailingAnchor.constraint(equalTo: viewport.trailingAnchor),
            detailScroll.bottomAnchor.constraint(equalTo: viewport.bottomAnchor), detailHeight,
            empty.centerXAnchor.constraint(equalTo: viewport.centerXAnchor), empty.centerYAnchor.constraint(equalTo: viewport.centerYAnchor)
        ])
        empty.font = .systemFont(ofSize: 12)
        empty.textColor = .secondaryLabelColor
        table.style = .plain
        table.intercellSpacing = .zero
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.usesAutomaticRowHeights = false
        table.floatsGroupRows = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.backgroundColor = .clear
        let columns = [("time", "时刻", 62), ("subject", "提交标题", 165), ("added", "新增", 60),
                       ("removed", "删除", 60), ("delta", "净变化", 62)]
        for (key, title, width) in columns {
            let column = NSTableColumn(identifier: .init(key))
            column.title = title
            column.width = CGFloat(width)
            column.minWidth = key == "subject" ? 35 : CGFloat(width)
            column.resizingMask = key == "subject" ? .autoresizingMask : []
            if key != "time" && key != "subject" { column.headerCell.alignment = .right }
            table.addTableColumn(column)
        }
        table.autoresizingMask = [.width]
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("按日分组的提交记录")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        setExpanded(true)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func toggle() { onToggle?() }

    func setExpanded(_ expanded: Bool) {
        viewport.isHidden = !expanded
        disclosure.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        disclosure.setAccessibilityValue(expanded ? "已展开" : "已收起")
    }

    func show(_ timeline: TrendTimeline, window: TrendTimeline.Window, initial: Bool) {
        table.deselectAll(nil)
        self.timeline = timeline
        rows = window.rows
        count.stringValue = "选中时段 \(window.commits.count.formatted()) 次"
        if initial {
            var commits = 0
            var height = table.headerView?.frame.height ?? 20
            for row in timeline.rows[rows].reversed() {
                switch row {
                case .day: height += dayHeight
                case .commit: height += commitHeight; commits += 1
                }
                if commits == 7 { break }
            }
            preferredViewport = max(minimumViewport, height + 2)
        }
        empty.isHidden = !rows.isEmpty
        scroll.isHidden = rows.isEmpty
        table.reloadData()
        if !rows.isEmpty { table.scrollRowToVisible(0) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    private func entry(_ row: Int) -> TrendTimeline.Row? {
        guard row >= 0, row < rows.count else { return nil }
        return timeline?.rows[rows.upperBound - 1 - row]
    }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .day = entry(row) { return true }
        return false
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .commit = entry(row) { return true }
        return false
    }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        self.tableView(tableView, isGroupRow: row) ? dayHeight : commitHeight
    }

    private func summary(_ point: GitLineTrend.Point) -> (text: String, idRange: NSRange) {
        let date = point.date.formatted(date: .abbreviated, time: .shortened)
        let prefix = "\(point.subject)\n\(date) · \(point.author) · "
        let shortID = point.id.prefix(8)
        return ("\(prefix)\(shortID) · 提交后 \(point.lines.formatted()) 行",
                NSRange(location: prefix.utf16.count, length: shortID.utf16.count))
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if case .commit(let index) = entry(table.selectedRow), let point = timeline?.points[index] {
            let (text, idRange) = summary(point)
            let attributed = NSMutableAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor
            ])
            if let url = commitLinks?.url(for: point.id) {
                attributed.addAttribute(.link, value: url, range: idRange)
            }
            detail.textStorage?.setAttributedString(attributed)
            detail.scrollToBeginningOfDocument(nil)
            detail.toolTip = text
            detail.setAccessibilityValue(text)
            detailScroll.isHidden = false
            let size = (text as NSString).boundingRect(with: NSSize(width: max(1, viewport.bounds.width - 14), height: .infinity),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: detail.font!]).size
            detailHeight.constant = min(max(32, viewport.bounds.height / 3), ceil(size.height) + 6)
        } else {
            detailHeight.constant = 0
            detailScroll.isHidden = true
        }
    }

    private func signed(_ value: Int?, prefix: String = "+") -> String {
        guard let value else { return "—" }
        if value == 0 { return "0" }
        return (value < 0 ? "−" : prefix) + abs(value).formatted()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let entry = entry(row) else { return nil }
        let group = self.tableView(tableView, isGroupRow: row)
        let id = group ? NSUserInterfaceItemIdentifier("day") : tableColumn?.identifier
        guard let id else { return nil }
        let cell = table.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? NSTableCellView()
        if cell.textField == nil {
            cell.identifier = id
            let field = NSTextField(labelWithString: "")
            field.translatesAutoresizingMaskIntoConstraints = false
            field.lineBreakMode = .byTruncatingTail
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -3),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        let field = cell.textField!
        switch entry {
        case .day(let date):
            field.stringValue = date.formatted(.dateTime.year().month().day())
            field.font = .systemFont(ofSize: 11, weight: .medium)
            field.textColor = .secondaryLabelColor
        case .commit(let index):
            guard let point = timeline?.points[index] else { return nil }
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.alignment = .right
            field.textColor = .labelColor
            switch id.rawValue {
            case "time":
                field.stringValue = point.date.formatted(date: .omitted, time: .shortened)
                field.textColor = .secondaryLabelColor
                field.alignment = .left
            case "subject":
                field.stringValue = point.subject.isEmpty ? "（无提交标题）" : point.subject
                field.alignment = .left
            case "added":
                field.stringValue = signed(point.edits?.added)
                if (point.edits?.added ?? 0) > 0 { field.textColor = .systemGreen }
            case "removed":
                field.stringValue = signed(point.edits?.removed, prefix: "−")
                if (point.edits?.removed ?? 0) > 0 { field.textColor = .systemRed }
            default:
                field.stringValue = signed(point.delta)
                if let delta = point.delta, delta != 0 { field.textColor = delta > 0 ? .systemGreen : .systemRed }
                else { field.textColor = .secondaryLabelColor }
            }
            cell.toolTip = summary(point).text + "\n新增 \(signed(point.edits?.added)) · 删除 \(signed(point.edits?.removed, prefix: "−")) · 净变化 \(signed(point.delta))"
        }
        return cell
    }
}
