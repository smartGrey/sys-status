import AppKit
import OSLog
import SwiftUI

struct FinderSnapshot: Codable, Equatable {
    var positions: [String: CGPoint]
    var stamps: [String: DesktopStamp]
    var icon: CGFloat
    var text: CGFloat
    var right: Bool
    var topology: [String: CGRect]

    func sameView(as other: Self) -> Bool {
        topology == other.topology && icon == other.icon && text == other.text && right == other.right
    }

    func blockers(at point: CGPoint, except key: String) -> [String] {
        positions.compactMap { id, p in
            id != key && abs(p.x - point.x) < icon && abs(p.y - point.y) < icon ? id : nil
        }
    }
}

private struct FinderMove {
    let key: String
    let stamp: DesktopStamp
    let from: CGPoint
    let to: CGPoint
}

struct FinderAnchor: Equatable {
    let key: String
    let point: CGPoint
    let labelWidth: CGFloat
}

struct FinderPlacement {
    var targets: [String: CGPoint] = [:]
    var crowded: Set<String> = []
    var missing = 0
}

struct FinderGrid {
    let area: CGRect
    let snapshot: FinderSnapshot
    let anchors: [FinderAnchor]

    func plan(horizontal: CGFloat, vertical: CGFloat, margin: CGFloat) -> FinderPlacement {
        let radius = snapshot.icon / 2
        let dx = snapshot.icon + horizontal, dy = snapshot.icon + vertical
        let box = area.insetBy(dx: margin, dy: margin)
        let cols = Int((box.width + (snapshot.right ? 0 : horizontal)) / dx)
        let rows = Int((box.height + (snapshot.right ? vertical : 0)) / dy)
        let fixed = snapshot.positions.filter { snapshot.stamps[$0.key] == nil }.map(\.value)
        var seats: [CGPoint] = []
        for col in 0..<max(0, cols) {
            for row in 0..<max(0, rows) {
                let x = box.minX + CGFloat(col) * dx + radius
                let y = box.minY + CGFloat(row) * dy + radius
                let point = CGPoint(x: x.rounded(), y: y.rounded())
                if fixed.allSatisfy({ abs($0.x - point.x) >= dx || abs($0.y - point.y) >= dy }) { seats.append(point) }
            }
        }
        var result = FinderPlacement()
        for anchor in anchors {
            guard !seats.isEmpty else { result.missing += 1; continue }
            func distance(_ p: CGPoint) -> CGFloat {
                abs(p.x - anchor.point.x) / dx * 2.5 + abs(p.y - anchor.point.y) / dy
            }
            let best = seats.indices.min { distance(seats[$0]) < distance(seats[$1]) }!
            result.targets[anchor.key] = seats.remove(at: best)
            if (snapshot.right && anchor.labelWidth + 18 > horizontal)
                || (!snapshot.right && (anchor.labelWidth > dx || vertical < snapshot.text * 2 + 8))
            {
                result.crowded.insert(anchor.key)
            }
        }
        return result
    }

    static func check(_ positions: [String: CGPoint], in snapshot: FinderSnapshot, bounds: [CGRect]) -> Bool {
        guard !positions.isEmpty, Set(positions.keys) == Set(snapshot.stamps.keys) else { return false }
        var used = snapshot.positions.filter { snapshot.stamps[$0.key] == nil }.map(\.value)
        let d = snapshot.icon
        for p in positions.values {
            guard p.x.rounded() == p.x, p.y.rounded() == p.y,
                bounds.contains(where: { $0.insetBy(dx: d / 2, dy: d / 2).contains(p) }),
                used.allSatisfy({ abs($0.x - p.x) >= d || abs($0.y - p.y) >= d })
            else { return false }
            used.append(p)
        }
        return true
    }

    // Final targets are disjoint. Each current occupant must leave before its slot can be used.
    fileprivate static func moves(_ targets: [String: CGPoint], from snapshot: FinderSnapshot) throws -> [FinderMove] {
        guard check(targets, in: snapshot, bounds: Array(snapshot.topology.values)) else {
            throw DesktopError("图标位置不完整或相互重叠")
        }
        var ready: [FinderMove] = []
        var waiting: [String: [FinderMove]] = [:]
        var remaining: [String: Int] = [:]
        for key in targets.keys.sorted() {
            guard let stamp = snapshot.stamps[key], let from = snapshot.positions[key], let to = targets[key] else {
                throw DesktopError("图标清单不一致")
            }
            guard from != to else { continue }
            let step = FinderMove(key: key, stamp: stamp, from: from, to: to)
            let blockers = snapshot.blockers(at: to, except: key)
            remaining[key] = blockers.count
            if blockers.isEmpty { ready.append(step) }
            for id in blockers { waiting[id, default: []].append(step) }
        }
        var index = 0
        while index < ready.count {
            for step in waiting[ready[index].key] ?? [] {
                remaining[step.key]? -= 1
                if remaining[step.key] == 0 { ready.append(step) }
            }
            index += 1
        }
        guard ready.count == remaining.count else { throw DesktopError("图标位置互相占用，无法安全移动。请先腾出空位。") }
        guard !ready.isEmpty else { throw DesktopError("图标已在目标位置") }
        return ready
    }
}

@MainActor
struct FinderDesktopLayout {
    let directory: URL
    var backup: URL { directory.appendingPathComponent("finder-positions.json") }
    var recovery: URL { directory.appendingPathComponent("finder-pending.json") }
    var lastSnapshot: URL { FileManager.default.fileExists(atPath: recovery.path) ? recovery : backup }
    var hasBackup: Bool { FileManager.default.fileExists(atPath: lastSnapshot.path) }
    var readOverride: (() throws -> FinderSnapshot)?
    var moveOverride: ((String, CGPoint, CGPoint) throws -> Void)?
    static func coordinates(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - rect.maxY, width: rect.width, height: rect.height)
    }

    private func run(_ code: String) throws -> NSAppleEventDescriptor {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: code) else { throw DesktopError("无法创建访达请求") }
        let result = script.executeAndReturnError(&error)
        guard error == nil else {
            let message = error?["NSAppleScriptErrorMessage"] as? String ?? "请检查自动化权限"
            throw DesktopError("无法操作访达。" + message)
        }
        return result
    }

    func read() throws -> FinderSnapshot {
        if let readOverride { return try readOverride() }
        let v = try run(
            """
            with timeout of 5 seconds
                tell application "Finder"
                    set opts to icon view options of window of desktop
                    return {arrangement of opts, label position of opts, icon size of opts, text size of opts, URL of every item of desktop, desktop position of every item of desktop, URL of every item of desktop}
                end tell
            end timeout
            """)
        guard v.atIndex(1)?.enumCodeValue == 0x6e617272 else { throw DesktopError("请先将访达桌面的排序方式设为“无”，并关闭叠放。") }
        if let prefs = UserDefaults.standard.persistentDomain(forName: "com.apple.finder")?["DesktopViewSettings"]
            as? [String: Any],
            let grouping = prefs["GroupBy"] as? String, grouping.lowercased() != "none"
        {
            throw DesktopError("请先在访达桌面关闭叠放。")
        }
        guard let icon = v.atIndex(3)?.int32Value, icon > 0, let text = v.atIndex(4)?.int32Value,
            let urls = v.atIndex(5), let points = v.atIndex(6), let check = v.atIndex(7),
            urls.numberOfItems > 0, urls.numberOfItems == points.numberOfItems, urls.numberOfItems == check.numberOfItems
        else {
            throw DesktopError("无法读取完整的访达桌面")
        }
        var positions: [String: CGPoint] = [:], stamps: [String: DesktopStamp] = [:]
        for i in 1...urls.numberOfItems {
            guard let key = urls.atIndex(i)?.stringValue, check.atIndex(i)?.stringValue == key,
                let url = URL(string: key), url.isFileURL, let point = points.atIndex(i), point.numberOfItems == 2,
                let x = point.atIndex(1)?.int32Value, let y = point.atIndex(2)?.int32Value,
                positions[key] == nil
            else { throw DesktopError("访达项目有变化，请重新预览") }
            positions[key] = CGPoint(x: Int(x), y: Int(y))
            if !DesktopIndex.isFinderRecord(url.lastPathComponent),
                url.deletingLastPathComponent().standardizedFileURL.path == URL.desktopDirectory.standardizedFileURL.path
            {
                stamps[key] = try DesktopStamp(url)
            }
        }
        var topology: [String: CGRect] = [:]
        for screen in NSScreen.screens { topology[DesktopDisplay.id(screen)] = Self.coordinates(screen.visibleFrame) }
        return FinderSnapshot(
            positions: positions, stamps: stamps, icon: CGFloat(icon), text: CGFloat(text),
            right: v.atIndex(2)?.enumCodeValue == 0x6c726774, topology: topology)
    }

    // Only a canonical file URL and integer coordinates enter the script. Finder's ordering
    // can change after every move, so never address items by a previously saved index.
    static func script(key: String, from: CGPoint, to: CGPoint) throws -> String {
        guard let url = URL(string: key), url.isFileURL, url.absoluteString == key,
            key.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 127 }),
            !key.contains("\""), !key.contains("\\")
        else { throw DesktopError("无法安全识别访达项目") }
        return """
            with timeout of 5 seconds
                tell application "Finder"
                    set candidates to every item of desktop whose URL is "\(key)"
                    if (count of candidates) is not 1 then error "桌面项目已变化"
                    set f to item 1 of candidates
                    if desktop position of f is not {\(Int(from.x)), \(Int(from.y))} then error "图标位置已变化"
                    set desktop position of f to {\(Int(to.x)), \(Int(to.y))}
                    return desktop position of f
                end tell
            end timeout
            """
    }
    private func move(_ key: String, stamp: DesktopStamp, from: CGPoint, to: CGPoint) throws {
        if let moveOverride { try moveOverride(key, from, to); return }
        guard readOverride == nil, let url = URL(string: key), try DesktopStamp(url) == stamp else {
            throw DesktopError("桌面项目已更换")
        }
        let result = try run(Self.script(key: key, from: from, to: to))
        guard result.numberOfItems == 2, result.atIndex(1)?.int32Value == Int32(to.x),
            result.atIndex(2)?.int32Value == Int32(to.y)
        else { throw DesktopError("访达未接受目标位置，已停止") }
    }

    enum Action: String { case arrange, restore }

    func apply(_ changes: [String: CGPoint], from snapshot: FinderSnapshot, action: Action) async throws {
        let log = DesktopAssistantController.log
        log.notice("Finder layout started: \(action.rawValue, privacy: .public)")
        var stage = "plan"
        var completed: [FinderMove] = []
        var pending = false
        var preserved: URL?
        do {
            let steps = try FinderGrid.moves(changes, from: snapshot)
            stage = "preview-changed"
            guard try read() == snapshot else { throw DesktopError("桌面已变化，请重新预览") }
            stage = "backup"
            if lastSnapshot == recovery {
                let url = directory.appendingPathComponent("finder-interrupted-" + UUID().uuidString + ".json")
                try FileManager.default.copyItem(at: recovery, to: url)
                preserved = url
            }
            // Keep the previous undo point until the new layout has passed verification.
            let original = try AppDataFile.write(snapshot, to: recovery)
            pending = true
            var expected = snapshot
            for step in steps {
                stage = "move"
                try move(step.key, stamp: step.stamp, from: step.from, to: step.to)
                completed.append(step)
                expected.positions[step.key] = step.to
                await Task.yield()
                stage = "read-back"
                let actual = try read()
                stage = "display-or-style-changed"
                guard actual.sameView(as: expected) else { throw DesktopError("显示器或访达显示设置已变化") }
                stage = "items-or-coordinates-changed"
                guard actual == expected else { throw DesktopError("桌面项目或图标位置已变化，已停止") }
            }
            stage = "save"
            try original.write(to: backup, options: .atomic)
            try FileManager.default.removeItem(at: recovery)
            log.notice("Finder layout verified: \(action.rawValue, privacy: .public), writes=\(completed.count)")
        } catch {
            log.error(
                "Finder layout failed: \(action.rawValue, privacy: .public), stage=\(stage, privacy: .public), confirmed=\(completed.count)")
            guard pending else { throw error }
            guard rollback(completed, to: snapshot) else {
                throw DesktopError("未能完全还原，已保留原位置记录。请检查桌面并使用“恢复上次原生布局”。")
            }
            if let preserved {
                try Data(contentsOf: preserved).write(to: recovery, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: recovery)
            }
            throw error
        }
    }

    private func rollback(_ completed: [FinderMove], to snapshot: FinderSnapshot) -> Bool {
        let log = DesktopAssistantController.log
        var reverted = 0
        // Reverse the dependencies. Never infer ownership from a failed or timed-out write.
        for step in completed.reversed() {
            guard let live = try? read(), live.sameView(as: snapshot) else { break }
            guard live.stamps[step.key] == step.stamp, live.positions[step.key] == step.to,
                live.blockers(at: step.from, except: step.key).isEmpty
            else { continue }
            do {
                try move(step.key, stamp: step.stamp, from: step.to, to: step.from)
                reverted += 1
            } catch { break }
        }
        let restored = (try? read()) == snapshot
        log.notice("Finder layout rollback: verified=\(restored), writes=\(reverted)")
        return restored
    }
}

extension DesktopAssistantController {
    func finderAnchors(_ snap: FinderSnapshot, screen: NSScreen) throws -> [FinderAnchor] {
        guard let board = surface?.board, !board.filtering, !groupsHidden, !revealed,
            board.width <= board.boardBounds.width + 0.5, board.editing == nil
        else {
            throw DesktopError("请先退出搜索、筛选或编辑，并将所有分组放在一屏内。")
        }
        let origin = FinderDesktopLayout.coordinates(screen.frame).origin
        let factor = CGFloat(settings.style.zoom) / 100
        var anchors: [FinderAnchor] = []
        var keys: [String: String] = [:]
        for key in snap.stamps.keys {
            guard let path = URL(string: key)?.standardizedFileURL.path, keys[path] == nil else {
                throw DesktopError("访达项目无法区分")
            }
            keys[path] = key
        }
        for section in board.sections where section.group.ordinary {
            guard !section.group.collapsed, !section.group.parts.contains(where: { $0.folded && !$0.items.isEmpty }),
                section.maxOffset < 0.5
            else {
                throw DesktopError("请先展开「\(section.group.name)」及其中的分隔段，并调整到无需滚动即可显示全部文件。")
            }
            for (i, item) in section.entries.enumerated() {
                guard let key = keys[item.url.standardizedFileURL.path], snap.stamps[key] == item.stamp else {
                    if item.hidden { continue }
                    throw DesktopError("桌面与访达项目不一致，请刷新后重试")
                }
                let box = section.icon(i)
                let point = CGPoint(x: origin.x + box.midX * factor, y: origin.y + box.midY * factor)
                let width = (item.name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: snap.text)]).width
                anchors.append(.init(key: key, point: point, labelWidth: width))
            }
        }
        guard !anchors.isEmpty, anchors.count == snap.stamps.count else { throw DesktopError("请先确认访达与助手显示了相同的文件") }
        return anchors
    }

    func previewFinder(restore: Bool) {
        guard writable, let screen = DesktopDisplay.target(settings.display) else { return }
        do {
            let window = try makeFinderPreview(restore: restore, screen: screen)
            finderWindow?.close()
            finderWindow = window
            WindowPresentation.shared.show(window, centeredOn: screen)
        } catch { report(error) }
    }

    func makeFinderPreview(restore: Bool, screen: NSScreen) throws -> NSWindow {
        let snapshot = try finder.read()
        let anchors = restore ? [] : try finderAnchors(snapshot, screen: screen)
        let grid = FinderGrid(
            area: FinderDesktopLayout.coordinates(screen.visibleFrame), snapshot: snapshot, anchors: anchors)
        var saved: [String: CGPoint]?
        if restore {
            let old = try JSONDecoder().decode(FinderSnapshot.self, from: Data(contentsOf: finder.lastSnapshot))
            guard old.stamps == snapshot.stamps && old.sameView(as: snapshot) else {
                throw DesktopError("桌面项目、屏幕或显示设置与备份不一致，已停止恢复")
            }
            saved = old.positions.filter { old.stamps[$0.key] != nil }
        }
        let view = FinderPreview(owner: self, screen: screen, grid: grid, saved: saved)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = restore ? "恢复上次原生布局" : "整理原生桌面"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        return window
    }
}

private struct FinderPreview: View {
    unowned let owner: DesktopAssistantController
    let screen: NSScreen
    let grid: FinderGrid
    let saved: [String: CGPoint]?
    @State private var horizontal = 230.0
    @State private var vertical = 16.0
    @State private var margin = 22.0
    @State private var busy = false
    @State private var note = ""
    var body: some View {
        let plan =
            saved.map { FinderPlacement(targets: $0) } ?? grid.plan(horizontal: horizontal, vertical: vertical, margin: margin)
        let areas = saved == nil ? [grid.area] : Array(grid.snapshot.topology.values)
        let bounds = areas.reduce(CGRect.null) { $0.union($1) }
        let allowed = plan.missing == 0 && FinderGrid.check(plan.targets, in: grid.snapshot, bounds: areas)
        VStack(alignment: .leading, spacing: 12) {
            Text(saved == nil ? "目标屏幕 · \(screen.localizedName)   将在此屏排列 \(grid.anchors.count) 个图标" : "恢复到备份时的位置").font(
                .headline)
            Canvas { ctx, size in
                let k = min(size.width / bounds.width, size.height / bounds.height)
                ctx.translateBy(x: (size.width - bounds.width * k) / 2, y: (size.height - bounds.height * k) / 2)
                ctx.scaleBy(x: k, y: k)
                ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
                for area in areas { ctx.fill(Path(area), with: .color(.gray.opacity(0.16))) }
                for (key, p) in grid.snapshot.positions {
                    let target = plan.targets[key] ?? p
                    guard bounds.contains(target) else { continue }
                    let d = grid.snapshot.icon
                    let rect = CGRect(x: target.x - d / 2, y: target.y - d / 2, width: d, height: d)
                    let color: Color =
                        plan.targets[key] == nil ? .secondary : plan.crowded.contains(key) ? .orange : .accentColor
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 8), with: .color(color))
                    let name = URL(string: key)?.lastPathComponent ?? ""
                    let text = Text(name).font(.system(size: grid.snapshot.text))
                    let label =
                        grid.snapshot.right
                        ? CGRect(x: rect.maxX + 6, y: rect.minY, width: horizontal - 10, height: d)
                        : CGRect(x: rect.minX, y: rect.maxY + 3, width: d + horizontal, height: max(16, vertical))
                    ctx.draw(text, in: label)
                }
            }.frame(width: 600, height: 320).clipped()
            if saved == nil {
                control("横向间距", $horizontal, 32...340)
                control("纵向间距", $vertical, 8...96)
                control("整体边距", $margin, 8...60)
            }
            Text(!allowed ? "有图标放不下或位置重叠，请调整间距。" : (plan.crowded.isEmpty ? "灰色为保留位置的磁盘。仅调整图标位置。" : "橙色为长文件名，显示时可能挤在一起。"))
            Text(note.isEmpty ? "预览不会移动图标。点击「应用」后会先备份原位置，再逐个移动并核验。" : note).font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { owner.finderWindow?.close() }
                Button("应用") {
                    guard !busy else { return }
                    busy = true
                    Task { await commit(plan.targets) }
                }.disabled(!allowed)
            }
        }.padding(20).frame(width: 640).disabled(busy)
            .onAppear { if !grid.snapshot.right { horizontal = 90; vertical = 48 } }
    }
    func control(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title); Slider(value: value, in: range, step: 2); Text("\(Int(value.wrappedValue)) pt").frame(width: 56)
        }
        .onChange(of: value.wrappedValue) {
            note = ""
        }
    }
    func commit(_ changes: [String: CGPoint]) async {
        defer { busy = false }
        guard owner.writable, let current = DesktopDisplay.target(owner.settings.display),
            DesktopDisplay.id(current) == DesktopDisplay.id(screen)
        else { note = "显示器已变化，请重新预览"; return }
        do {
            if saved == nil, try owner.finderAnchors(grid.snapshot, screen: current) != grid.anchors {
                throw DesktopError("布局已变化，请重新预览")
            }
            owner.busy = true
            owner.invalidateRead()
            defer { owner.busy = false; owner.refresh() }
            note = "正在逐个移动并核验图标，请勿更改桌面或切换显示器。"
            let close = owner.finderWindow?.standardWindowButton(.closeButton)
            close?.isEnabled = false
            defer { close?.isEnabled = true }
            try await owner.finder.apply(changes, from: grid.snapshot, action: saved == nil ? .arrange : .restore)
            owner.finderWindow?.close()
            owner.feedback("已核验访达图标位置")
        } catch { note = error.localizedDescription }
    }
}
