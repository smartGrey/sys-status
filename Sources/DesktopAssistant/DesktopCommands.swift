import AppKit

enum DesktopRequest {
    case move(folder: DesktopFile, copy: Bool, rename: String?)
    case erase, duplicate
    case trash
    case folder(String)
}

// Only the board that issued the command may advance its selection. Capture
// the displayed order, including rows that can enter Recent's three-row window.
@MainActor
struct DesktopDeletion {
    private weak var board: DesktopBoard?
    private let revision: Int
    private let ids: Set<String>
    private let focusGroup: String
    private let group: String
    private let candidates: [String]
    private let query: String
    private let tag: String?

    init?(_ board: DesktopBoard, files: [DesktopItem], clickedRow: DesktopRow? = nil) {
        guard let focus = board.focusedRow, board.selection == Set(files.map(\.id)) else { return nil }
        // A file selected in its home group can be trashed from Recent, or vice versa.
        let row = clickedRow ?? focus
        focusGroup = focus.section.group.id
        self.board = board
        revision = board.selectionRevision
        ids = board.selection
        group = row.section.group.id
        let entries = row.section.entries
        candidates = entries.dropFirst(row.index + 1).map(\.id) + entries.prefix(row.index).reversed().map(\.id)
        query = board.search.stringValue
        tag = board.controller?.filtering
    }

    // Check before reload removes missing items from both boards' selections.
    var isCurrent: Bool {
        guard let board else { return false }
        return board.selectionRevision == revision && board.selection == ids && board.selectionGroup == focusGroup
            && board.down == nil && board.editing == nil && board.search.stringValue == query
            && (board.quick || board.controller?.filtering == tag)
    }

    func advance() {
        guard let board, board.selection.isEmpty,
            let section = board.sections.first(where: { $0.group.id == group }) else { return }
        let rows = board.accessible(section)
        let available = Set(rows.map(\.id))
        guard let next = candidates.first(where: { !ids.contains($0) && available.contains($0) }),
            let i = rows.firstIndex(where: { $0.id == next }) else { return }
        let row = DesktopRow(section: section, index: i)
        board.selectRow(row)
        board.revealSelection(row)
    }
}

extension DesktopAssistantController {
    func ask(_ title: String, value: String, button: String, detail: String = "", suffix: String = "") -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        let field = NSTextField(string: value)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        let stack = NSStackView(views: [field, NSTextField(labelWithString: suffix)])
        field.widthAnchor.constraint(equalToConstant: 300).isActive = true
        stack.frame.size = stack.fittingSize
        alert.accessoryView = stack
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "取消")
        field.selectText(nil)
        guard WindowPresentation.shared.run(alert) == .alertFirstButtonReturn else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func createGroup(with ids: [String]) {
        guard let name = ask("新建分组", value: "", button: "新建"), validGroupName(name) else { return }
        change { state in
            let group = DesktopGroup(name: name)
            state.groups.append(group)
            let slot =
                state.columns.firstIndex(where: \.isEmpty) ?? state.columns.indices.min {
                    state.columns[$0].count < state.columns[$1].count
                } ?? 0
            state.columns[slot].append(group.id)
            state.normalizeColumns()
            state.put(ids, in: group.id)
        }
    }

    func validGroupName(_ name: String) -> Bool {
        guard !name.isEmpty, !organization.groups.contains(where: { $0.name == name }) else {
            feedback("请输入未使用的分组名称")
            return false
        }
        return true
    }

    func setTag(_ id: String, on ids: [String]) {
        guard organization.tags.contains(where: { $0.id == id }) else { return }
        let remove = ids.allSatisfy { organization.labels[$0]?.contains(id) == true }
        change { state in
            for item in ids {
                state.labels[item]?.removeAll { $0 == id }
                if !remove { state.labels[item, default: []].append(id) }
            }
        }
    }

    func createFolder() {
        guard let name = ask("在桌面新建文件夹", value: "未命名文件夹", button: "新建") else { return }
        perform(.folder(name), sources: [])
    }

    func rename(_ item: DesktopItem, to name: String) {
        guard let file = validated(item), let rootIdentity, name != item.name else { return }
        do {
            let target = try DesktopFile(root, expected: rootIdentity)
            perform(.move(folder: target, copy: false, rename: name), sources: [file])
        } catch { report(error) }
    }

    func validated(_ item: DesktopItem) -> DesktopFile? {
        guard settings.enabled, let rootIdentity, let stamp = item.stamp, !DesktopIndex.isFinderRecord(item.name),
            item.url.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
            (try? DesktopStamp(root)) == rootIdentity
        else { return nil }
        do { return try DesktopFile(item.url, expected: stamp) } catch {
            feedback("“\(item.name)”已变化，请重新选择")
            refresh()
            return nil
        }
    }

    func trash(_ selected: [DesktopItem], from board: DesktopBoard, clickedRow: DesktopRow? = nil) {
        let files = selected.compactMap(validated)
        guard !files.isEmpty, files.count == selected.count else { return }
        perform(.trash, sources: files, deletion: DesktopDeletion(board, files: selected, clickedRow: clickedRow))
    }

    func duplicate(_ selected: [DesktopItem]) {
        let files = selected.compactMap(validated)
        guard !files.isEmpty, files.count == selected.count else { return }
        perform(.duplicate, sources: files)
    }

    func confirmErasure(_ selected: [DesktopItem], from board: DesktopBoard) {
        let files = selected.compactMap(validated)
        guard writable, !files.isEmpty, files.count == selected.count else { return }
        let alert = NSAlert()
        let what = files.count == 1 ? "「\(selected[0].name)」" : "这 \(files.count) 个项目"
        alert.messageText = "确定要彻底删除\(what)吗？"
        alert.informativeText = "此操作不可撤销。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "取消")
        let remove = alert.addButton(withTitle: "彻底删除")
        let cell = DesktopEraseCell(textCell: "彻底删除")
        cell.target = remove.target
        cell.action = remove.action
        remove.cell = cell
        remove.setAccessibilityLabel("彻底删除")
        remove.keyEquivalent = ""
        guard WindowPresentation.shared.run(alert) == .alertSecondButtonReturn else { return }
        perform(.erase, sources: files, deletion: DesktopDeletion(board, files: selected))
    }

    @discardableResult func accept(
        _ files: [DesktopFile], folder: DesktopItem?, copy: Bool, group: String?, before: String?,
        part: String? = nil, fromPanel: Bool = false
    ) -> Bool {
        do {
            guard let rootIdentity else { throw DesktopError("桌面暂时不可用") }
            guard writable, !files.isEmpty else { return false }
            let destination: DesktopFile
            if let folder {
                guard folder.folder, let target = validated(folder) else { return false }
                destination = target
            } else {
                destination = try DesktopFile(root, expected: rootIdentity)
                let existing = files.compactMap { file in
                    items.values.first { $0.url.standardizedFileURL.path == file.url.path && $0.stamp == file.stamp }?.id
                }
                if !existing.isEmpty {
                    guard existing.count == files.count, !copy else {
                        throw DesktopError("包含桌面上已有的项目，请分开拖入或使用访达复制")
                    }
                    let folders = Set(items.values.filter(\.folder).map(\.id))
                    surface?.board.touchGroups(containing: existing)
                    surface?.board.touch(group ?? DesktopGroup.inbox)
                    change { $0.put(existing, in: group ?? DesktopGroup.inbox, before: before, part: part, folders: folders) }
                    return true
                }
            }
            perform(
                .move(folder: destination, copy: copy, rename: nil), sources: files,
                group: group, before: before, part: part, fromPanel: fromPanel)
            return busy
        } catch {
            report(error)
            return false
        }
    }

    private func conflict(_ file: DesktopFile, existing: DesktopFile, copy: Bool) throws -> (String, DesktopFile?)? {
        let target = existing.url
        guard existing.stamp != file.stamp else { throw DesktopError("目标和来源是同一文件") }
        let alert = NSAlert()
        let canReplace = existing.stamp.regular && file.stamp.regular
        alert.messageText = "“\(target.deletingLastPathComponent().lastPathComponent)”已有“\(target.lastPathComponent)”"
        alert.informativeText = canReplace ? "替换会将目标位置的旧文件移到废纸篓。" : "若要合并文件夹，请在访达中处理。"
        alert.icon = NSWorkspace.shared.icon(forFile: target.path)
        alert.addButton(withTitle: canReplace ? "替换" : "在访达中显示")
        let stop = alert.addButton(withTitle: "停止")
        stop.keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "换个名字")
        alert.buttons[0].hasDestructiveAction = canReplace
        alert.buttons[0].keyEquivalent = ""
        alert.window.defaultButtonCell = nil
        switch WindowPresentation.shared.run(alert) {
        case .alertFirstButtonReturn:
            if canReplace { return (target.lastPathComponent, existing) }
            NSWorkspace.shared.activateFileViewerSelecting([target])
            return nil
        case .alertThirdButtonReturn:
            let candidate = try DesktopFileOperations.suggest(target, folder: file.stamp.folder)
            let ext = file.stamp.folder ? "" : candidate.pathExtension
            let suffix = ext.isEmpty ? "" : "." + ext
            var value = String(candidate.lastPathComponent.dropLast(suffix.count))
            var issue = ""
            while let input = ask(
                copy ? "拷贝时使用新名称" : "移入时使用新名称", value: value,
                button: copy ? "拷贝" : "移入", detail: issue, suffix: suffix)
            {
                value = input
                let name = input + suffix
                guard !input.isEmpty, (try? DesktopFileOperations.validate(name)) != nil else {
                    issue = "请输入有效名称"
                    continue
                }
                if try DesktopFile.existing(target.deletingLastPathComponent().appendingPathComponent(name)) == nil {
                    return (name, nil)
                }
                issue = "已有同名项目，请换个名字"
            }
            return nil
        default: return nil
        }
    }

    var writable: Bool { settings.enabled && awake && !busy && !protected && rootIdentity != nil }

    /// Copy the immutable drag inputs before the dragging session ends. Never infer deletion from a drag result.
    private func perform(
        _ request: DesktopRequest, sources: [DesktopFile], group: String? = nil, before: String? = nil, part: String? = nil,
        fromPanel: Bool = false, deletion: DesktopDeletion? = nil
    ) {
        guard writable, let identity = rootIdentity else {
            feedback("文件操作暂不可用")
            return
        }
        invalidateRead()
        busy = true
        let old = organization
        let engine = operations
        Task {
            var changes: [DesktopChange] = []
            var failure: Error?
            var stopped = false
            var erased = 0
            do {
                let desktop = try DesktopFile(root, expected: identity)
                if case .folder(let name) = request {
                    changes.append(try await Task.detached { try engine.makeFolder(named: name, in: desktop) }.value)
                }
                if case .erase = request {
                    try await Task.detached { try engine.eraseBatch(sources, desktop: desktop) }.value
                    erased = sources.count
                }
                for file in sources where erased == 0 {
                    try desktop.verify()
                    try file.verify()
                    switch request {
                    case .erase: break
                    case .duplicate:
                        changes.append(
                            try await Task.detached {
                                let name = try DesktopFileOperations.copyName(file)
                                return try engine.transfer(file, into: desktop, name: name, copy: true)
                            }.value)
                    case .trash:
                        changes.append(try await Task.detached { try engine.discard(file) }.value)
                    case .move(let target, let copy, let rename):
                        try target.verify()
                        let name = rename ?? file.url.lastPathComponent
                        try DesktopFileOperations.validate(name)
                        let url = target.url.appendingPathComponent(name)
                        try engine.checkFinderRecord(url)
                        let final: (String, DesktopFile?)
                        if let existing = try DesktopFile.existing(url) {
                            guard let choice = try conflict(file, existing: existing, copy: copy) else {
                                stopped = true
                                break
                            }
                            final = choice
                        } else {
                            final = (name, nil)
                        }
                        changes.append(
                            try await Task.detached {
                                try engine.transfer(file, into: target, name: final.0, copy: copy, replacing: final.1)
                            }.value)
                    case .folder: break
                    }
                    if stopped { break }
                }
            } catch {
                failure = error
                if case .erase = request { erased = (try? engine.pending()?.completed?.count) ?? 0 }
            }
            if !changes.isEmpty { record(old, changes: changes) }
            let duplicate: Bool
            if case .duplicate = request { duplicate = true } else { duplicate = false }
            if erased > 0 { history.removeAll() }
            await finishBatch(
                changes, group: group, before: before, restore: nil, part: part, duplicate: duplicate,
                fromPanel: fromPanel, deletion: failure == nil ? deletion : nil)
            if let failure { report(failure) }
            if stopped || failure != nil {
                feedback("已完成 \(changes.count+erased) 项，其余已停止")
            } else if erased > 0 {
                feedback("已彻底删除 \(erased) 项")
            } else if case .trash = request, sources.count == 1, !changes.isEmpty {
                let name = sources[0].url.lastPathComponent.replacingOccurrences(of: "\n", with: " ")
                let label = name.count > 32 ? "\(name.prefix(18))…\(name.suffix(12))" : name
                feedback("「\(label)」已移到废纸篓，可按 ⌘Z 撤销")
            } else if !changes.isEmpty {
                feedback("已完成 \(changes.count) 项，可按 ⌘Z 撤销")
            }
        }
    }

    func undo() {
        guard writable, let (previous, changes) = history.popLast() else { return }
        guard !changes.isEmpty else {
            var next = settings
            next.organization = previous
            next.organization.reconcile(items.values.filter { !$0.volume }.sorted { $0.added < $1.added }.map(\.id))
            if persist(next) { redraw() } else { history.append((previous, [])) }
            return
        }
        invalidateRead()
        busy = true
        let engine = operations
        Task {
            var left = changes
            do {
                while let change = left.last {
                    try await Task.detached { try engine.undo(change) }.value
                    left.removeLast()
                }
            } catch {
                history.append((previous, left))
                report(error)
            }
            await finishBatch([], group: nil, before: nil, restore: left.isEmpty ? previous : nil)
        }
    }

    private func finishBatch(
        _ changes: [DesktopChange], group: String?, before: String?, restore: DesktopOrganization?, part: String? = nil,
        duplicate: Bool = false, fromPanel: Bool = false, deletion: DesktopDeletion? = nil
    ) async {
        let (folder, mounts, internalDisks) = (root, settings.showDisks, settings.internalDisks)
        do {
            let result = try await Task.detached {
                try DesktopIndex.read(folder, mounts: mounts, internalDisks: internalDisks)
            }.value
            var layout = restore ?? organization
            var imported: [String] = []
            if duplicate {
                for change in changes {
                    guard
                        let original = items.values.first(where: { $0.url.standardizedFileURL.path == change.source?.url.path }
                        ),
                        let copy = result.entries.first(where: {
                            $0.stamp == change.result.stamp && $0.url.standardizedFileURL.path == change.result.url.path
                        }),
                        let g = layout.groups.first(where: { $0.items.contains(original.id) }),
                        let p = g.parts.first(where: { $0.items.contains(original.id) }),
                        let i = p.items.firstIndex(of: original.id)
                    else { continue }
                    layout.put([copy.id], in: g.id, before: p.items.dropFirst(i + 1).first, part: p.id)
                    layout.labels[copy.id] = layout.labels[original.id]
                }
            } else if let group {
                let ids = changes.compactMap { change in
                    result.entries.first(where: {
                        $0.url.standardizedFileURL.path == change.result.url.path && $0.stamp == change.result.stamp
                    })?.id
                }
                let folders = Set(result.entries.filter(\.folder).map(\.id))
                imported = ids
                layout.put(ids, in: group, before: before, part: part, folders: folders)
            }
            let advance = deletion?.isCurrent == true
            apply(result, organization: layout, imported: fromPanel ? [] : imported)
            if advance { deletion?.advance() }
            if fromPanel, let group {
                quickBoard?.revealPanelImport(imported, group: group)
            }
        } catch { readFailed(error) }
        busy = false
        checkJournal()
        refresh()
    }
}

final class DesktopEraseCell: NSButtonCell {
    override func draw(withFrame frame: NSRect, in view: NSView) {
        DesktopPalette.color(isHighlighted ? 0x98252C : 0xBD3037).setFill()
        let r = frame.insetBy(dx: 1, dy: 1)
        NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        let label = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white])
        label.draw(at: CGPoint(x: r.midX - label.size().width / 2, y: r.midY - label.size().height / 2))
    }
}
