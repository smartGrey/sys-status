import SwiftUI
import UniformTypeIdentifiers

private struct PreviewTarget: Equatable {
    let group: String
    let item: DesktopItem
    let tiles: [DesktopItem]
    let count: Int
    var isSelection: Bool { count > 0 }
}

extension DesktopBoard {
    var canPreview: Bool {
        !interacting && search.currentEditor() == nil && !inLiveResize && !isHiddenOrHasHiddenAncestor && window?.isVisible == true
            && controller?.settings.hover.enabled == true && controller?.menuTracking.isActive == false
            && controller?.preview?.isVisible != true && popover?.isShown != true
    }

    func refreshSelectionPreview() {
        controller?.hoverPreview.followSelection(self)
    }

    fileprivate var selectionTarget: PreviewTarget? {
        guard canPreview, !previewDismissed, window?.isKeyWindow == true, window?.firstResponder === self,
            let row = focusedRow else { return nil }
        var tiles: [DesktopItem] = []
        if selection.count > 1 {
            var seen = Set<String>()
            // Visual order is independent of the active group and of click order.
            outer: for section in sections {
                for item in accessible(section) where selection.contains(item.id) && seen.insert(item.id).inserted {
                    tiles.append(item)
                    if tiles.count == 4 { break outer }
                }
            }
        }
        return PreviewTarget(group: row.section.group.id, item: row.item, tiles: tiles, count: selection.count)
    }

    func hoverItem(at point: CGPoint) -> (DesktopSection, DesktopItem)? {
        guard canPreview, resizeHandle(at: point) == nil, let section = section(at: point),
            !section.group.collapsed, let i = section.index(at: point)
        else { return nil }
        if let edge = plusIndex(section, point), section.plus(edge)?.contains(point) == true { return nil }
        return (section, section.entries[i])
    }
}

@MainActor
final class DesktopHoverPreview {
    private final class Cached: NSObject {
        let content: DesktopPreviewContent
        init(_ content: DesktopPreviewContent) { self.content = content }
    }

    private let cache = NSCache<NSString, Cached>()
    private weak var board: DesktopBoard?
    private var target: PreviewTarget?
    private var presented: PreviewTarget?
    private var suppressed: String?
    private var loading: Task<Void, Never>?
    private var leaving: Task<Void, Never>?
    private var generation = 0
    private var panel: HoverPanel?
    private var anchorY: CGFloat?
    var presentedID: String? { presented?.item.id }
    var presentedTiles: [DesktopItem] { presented?.tiles ?? [] }
    var showingHover: Bool { presented?.isSelection == false }

    init() {
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 128
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(spaceChanged(_:)), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
    }

    func consume(_ event: NSEvent) -> Bool {
        if event.type == .keyDown && event.keyCode == 53 {
            if presented != nil || target?.isSelection == true { return escape() }
            cancel()
        } else if [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel].contains(event.type) {
            cancel()
        } else if event.type == .keyDown && target?.isSelection == false {
            followSelectionRemovingHover()
        }
        return false
    }

    func reset() {
        cancel()
        cache.removeAllObjects()
        panel = nil
    }

    func escape() -> Bool {
        guard let source = board, presented != nil || target != nil else { return false }
        let hit = source.hoverItem(at: source.hover)?.1.id
        source.previewDismissed = !source.selection.isEmpty
        cancel()
        board = source
        suppressed = hit
        return true
    }

    func cancel(on sender: DesktopBoard) {
        if board === sender { cancel() }
    }

    @objc private func spaceChanged(_ note: Notification) { cancel() }

    func cancel() {
        guard board != nil || panel?.isVisible == true || loading != nil || leaving != nil else { return }
        clear(animated: false)
    }

    private func clear(animated: Bool) {
        generation += 1
        loading?.cancel()
        leaving?.cancel()
        loading = nil
        leaving = nil
        target = nil
        anchorY = nil
        suppressed = nil
        board = nil
        presented = nil
        panel?.dismiss(animated: animated)
    }

    func revalidate(_ sender: DesktopBoard) {
        if sender === board, let target, !target.isSelection {
            if matches(target, on: sender) { return }
            cancel()
        }
        if sender === board || board == nil { followSelection(sender) }
    }

    func followSelection(_ sender: DesktopBoard) {
        guard let next = sender.selectionTarget else {
            if sender === board, target?.isSelection == true || !sender.canPreview { cancel() }
            return
        }
        request(next, on: sender, wait: 0)
    }

    private func followSelectionRemovingHover() {
        guard let board else { return }
        if let next = board.selectionTarget {
            request(next, on: board, wait: 0)
        } else {
            clear(animated: true)
        }
    }

    func move(_ sender: DesktopBoard, to point: CGPoint) {
        guard let owner = sender.controller, sender.canPreview else {
            cancel(on: sender)
            return
        }
        guard let (section, item) = sender.hoverItem(at: point) else {
            guard sender === board else { return }
            suppressed = nil
            guard target?.isSelection == false, leaving == nil else { return }
            loading?.cancel()
            generation += 1
            leaving = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                self?.followSelectionRemovingHover()
            }
            return
        }
        if board !== sender { cancel() }
        guard suppressed != item.id else { return }
        suppressed = nil
        if sender.selection.count == 1, sender.anchor == item.id, sender.selectionGroup == section.group.id,
            sender.selectionTarget != nil {
            followSelection(sender)
            return
        }
        let next = PreviewTarget(group: section.group.id, item: item, tiles: [], count: 0)
        let wait = owner.settings.hover.milliseconds(continuing: showingHover)
        request(next, on: sender, wait: wait)
    }

    private func request(_ next: PreviewTarget, on sender: DesktopBoard, wait: Int) {
        if board !== sender { cancel() }
        if target == next && leaving == nil {
            if presented == next, next.isSelection { position(next, on: sender) }
            return
        }
        leaving?.cancel()
        leaving = nil
        suppressed = nil
        if target?.group != next.group || target?.isSelection != next.isSelection { anchorY = nil }
        if !next.isSelection && showingHover && sender.controller?.settings.hover.accelerate == false {
            panel?.dismiss(animated: true)
            presented = nil
        }
        board = sender
        target = next
        generation += 1
        loading?.cancel()
        loading = Task { [weak self, weak sender, ticket = generation] in
            if wait > 0 {
                do { try await Task.sleep(for: .milliseconds(wait)) } catch { return }
            }
            guard let self, let sender, ticket == generation, matches(next, on: sender) else { return }
            let scale = sender.window?.backingScaleFactor ?? 2
            if next.count > 1 {
                var images: [String: CGImage] = [:]
                showGrid(next, images: images, on: sender)
                for item in next.tiles {
                    guard !Task.isCancelled, !item.folder, !item.volume,
                        let type = UTType(filenameExtension: item.url.pathExtension),
                        type.conforms(to: .image) || type == .pdf || type.conforms(to: .movie) else { continue }
                    let content = await load(item, on: sender, scale: scale)
                    guard ticket == generation else { return }
                    if let image = content?.image {
                        images[item.id] = image
                        showGrid(next, images: images, on: sender)
                    }
                }
                return
            }
            // Fast thumbnails replace the previous card without a metadata flash.
            let placeholder = Task { [weak self, weak sender] in
                do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
                guard let self, let sender, ticket == generation else { return }
                show(next, content: .init(), on: sender)
            }
            defer { placeholder.cancel() }
            let content = await load(next.item, on: sender, scale: scale)
            guard ticket == generation else { return }
            guard let content else { cancel(); return }
            show(next, content: content, on: sender)
        }
    }

    private func load(_ item: DesktopItem, on sender: DesktopBoard, scale: CGFloat) async -> DesktopPreviewContent? {
        guard let owner = sender.controller else { return nil }
        let root = owner.root
        let identity = owner.rootIdentity
        let hidden = owner.settings.showHidden
        let source = await Task.detached(priority: .userInitiated) {
            DesktopPreviewSource(item, root: root, identity: identity, showHidden: hidden, scale: scale)
        }.value
        guard !Task.isCancelled else { return nil }
        guard let source else { return .init() }
        if !source.folder, let hit = cache.object(forKey: source.key) { return hit.content }
        guard let content = await source.load(), !Task.isCancelled else { return nil }
        if !source.folder { cache.setObject(Cached(content), forKey: source.key, cost: content.cost) }
        return content
    }

    private func matches(_ next: PreviewTarget, on sender: DesktopBoard) -> Bool {
        guard sender.controller?.items[next.item.id] == next.item else { return false }
        if next.isSelection { return sender.selectionTarget == next }
        guard let (s, item) = sender.hoverItem(at: sender.hover) else { return false }
        return s.group.id == next.group && item == next.item
    }

    private func show(_ next: PreviewTarget, content: DesktopPreviewContent, on sender: DesktopBoard) {
        guard matches(next, on: sender) else { cancel(); return }
        let item = next.item
        let icon = sender.thumbnails[item.thumbnailKey] ?? sender.icons[item.thumbnailKey]
        let view = DesktopHoverCard(item: item, content: content, icon: icon, scale: sender.window?.backingScaleFactor ?? 2)
        present(view, for: next, on: sender)
    }

    private func showGrid(_ next: PreviewTarget, images: [String: CGImage], on sender: DesktopBoard) {
        guard matches(next, on: sender) else { cancel(); return }
        let tiles = next.tiles.map { item in
            let icon = images[item.id].map { NSImage(cgImage: $0, size: .zero) }
                ?? sender.thumbnails[item.thumbnailKey] ?? sender.icons[item.thumbnailKey]
                ?? NSWorkspace.shared.icon(forFile: item.url.path)
            return DesktopPreviewGrid.Tile(item: item, image: icon,
                thumbnail: images[item.id] != nil || sender.thumbnails[item.thumbnailKey] != nil)
        }
        present(DesktopPreviewGrid(tiles: tiles, count: next.count), for: next, on: sender)
    }

    private func present<Content: View>(_ view: Content, for next: PreviewTarget, on sender: DesktopBoard) {
        let p = panel ?? HoverPanel()
        panel = p
        let size = p.prepare(view)
        position(next, on: sender, size: size)
    }

    private func position(_ next: PreviewTarget, on sender: DesktopBoard, size: CGSize? = nil) {
        guard let panel, let window = sender.window, let screen = window.screen,
            let section = sender.sections.first(where: { $0.group.id == next.group }) else { cancel(); return }
        let box = window.convertToScreen(sender.convert(section.frame, to: nil))
        var point = sender.hover
        if next.isSelection, let row = sender.focusedRow {
            point = CGPoint(x: row.rect.midX, y: row.rect.midY)
        }
        let pointer = window.convertPoint(toScreen: sender.convert(point, to: nil))
        if anchorY == nil { anchorY = pointer.y }
        let frame = Self.placement(
            size ?? panel.frame.size, group: box, pointer: pointer, anchor: anchorY ?? pointer.y, in: screen.visibleFrame)
        if size != nil || frame != panel.frame { panel.present(frame, parent: window) }
        presented = next
    }

    static func placement(_ size: CGSize, group: CGRect, pointer: CGPoint, anchor: CGFloat, in screen: CGRect) -> CGRect
    {
        let area = screen.insetBy(dx: 8, dy: 8)
        let w = min(size.width, area.width)
        let h = min(size.height, area.height)
        let right = group.maxX + 12
        let left = group.minX - 12 - w
        var x = right + w <= area.maxX ? right : left
        if x < area.minX {
            x = pointer.x < area.midX ? area.maxX - w : area.minX
        }
        x = max(area.minX, min(x, area.maxX - w))
        var y = anchor - h / 2
        if pointer.x >= x - 6 && pointer.x <= x + w + 6 {
            y = pointer.y < area.midY ? pointer.y + 14 : pointer.y - h - 14
        }
        return CGRect(x: x, y: max(area.minY, min(y, area.maxY - h)), width: w, height: h)
    }
}

@MainActor
private final class HoverPanel: NSPanel {
    private let material = NSVisualEffectView()
    private var revision = 0
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        material.material = .popover
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 18
        material.layer?.cornerCurve = .continuous
        material.layer?.masksToBounds = true
        material.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        material.layer?.borderWidth = 0.7
        contentView = material
    }

    func prepare<Content: View>(_ view: Content) -> CGSize {
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        host.sizingOptions = []
        material.subviews = [host]
        host.frame = material.bounds
        host.autoresizingMask = [.width, .height]
        return size
    }

    func present(_ frame: CGRect, parent: NSWindow) {
        revision += 1
        let appearing = !isVisible
        if self.parent !== parent {
            self.parent?.removeChildWindow(self)
            level = parent.level
            parent.addChildWindow(self, ordered: .above)
        }
        setFrame(frame, display: true)
        if appearing { alphaValue = 0 }
        orderFrontRegardless()
        fade(to: 1, animated: appearing)
    }

    func dismiss(animated: Bool) {
        if !animated {
            revision += 1
            parent?.removeChildWindow(self)
            orderOut(nil)
            material.subviews = []
            return
        }
        guard isVisible else { return }
        revision += 1
        fade(to: 0, animated: animated)
    }

    private func fade(to value: CGFloat, animated: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.12 : 0
            animator().alphaValue = value
        } completionHandler: { [weak self, ticket = revision] in
            Task { @MainActor [weak self] in
                guard let self, ticket == revision, value == 0 else { return }
                parent?.removeChildWindow(self)
                orderOut(nil)
                material.subviews = []
            }
        }
    }
}

private struct DesktopHoverCard: View {
    let item: DesktopItem
    let content: DesktopPreviewContent
    let icon: NSImage?
    let scale: CGFloat

    private var details: String {
        var values = content.details
        if values.isEmpty { values = [item.volume ? "挂载盘" : item.folder ? "文件夹" : item.url.pathExtension.uppercased()] }
        if !item.volume && content.image == nil && item.modified != .distantPast {
            values.append(item.modified.formatted(date: .numeric, time: .shortened))
        }
        return values.filter { !$0.isEmpty }.joined(separator: "  ·  ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let image = content.image {
                let ratio = CGFloat(image.height) / CGFloat(image.width)
                Image(decorative: image, scale: scale).resizable().scaledToFit()
                    .frame(width: 324, height: max(118, min(320, 324 * ratio)))
                    .background(.black.opacity(0.14), in: RoundedRectangle(cornerRadius: 11))
                    .clipShape(RoundedRectangle(cornerRadius: 11))
            } else if let text = content.text, !text.isEmpty {
                Text(verbatim: text).font(.system(size: 13, design: .monospaced)).lineSpacing(3).lineLimit(12)
                    .frame(width: 300, alignment: .topLeading).padding(12)
                    .background(.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
            } else if let children = content.children {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(children.prefix(5)), id: \.name) { child in
                        Label(child.name, systemImage: child.folder ? "folder.fill" : "doc").lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if children.isEmpty { Text("空文件夹").foregroundStyle(.secondary) }
                    if children.count > 5 { Text("还有其他项目").foregroundStyle(.secondary) }
                }.padding(6)
            }
            HStack(spacing: 10) {
                if content.image == nil && content.text == nil {
                    if let icon {
                        Image(nsImage: icon).resizable().scaledToFit().frame(width: 50, height: 50)
                    } else {
                        Image(systemName: item.volume ? "externaldrive" : item.folder ? "folder.fill" : "doc.fill")
                            .font(.title).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.name).font(.headline).lineLimit(2).truncationMode(.middle)
                    Text(verbatim: details).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
            }.padding(.horizontal, 6).padding(.bottom, 3)
        }
        .frame(width: content.image != nil || content.text != nil ? 324 : 264, alignment: .leading)
        .padding(10).fixedSize()
    }
}

private struct DesktopPreviewGrid: View {
    struct Tile: Identifiable {
        let item: DesktopItem
        let image: NSImage
        let thumbnail: Bool
        var id: String { item.id }
    }

    let tiles: [Tile]
    let count: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("已选 \(count) 项").font(.headline)
            LazyVGrid(columns: [GridItem(.fixed(156)), GridItem(.fixed(156))], spacing: 10) {
                ForEach(tiles) { tile in
                    VStack(spacing: 5) {
                        Image(nsImage: tile.image).resizable().scaledToFit()
                            .frame(width: tile.thumbnail ? 156 : 54, height: tile.thumbnail ? 104 : 54)
                            .frame(width: 156, height: 104)
                            .background(.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                        Text(verbatim: tile.item.name).font(.callout).lineLimit(1).truncationMode(.middle)
                    }
                }
            }.frame(width: 324)
            if count > tiles.count {
                Text("还有 \(count - tiles.count) 项").foregroundStyle(.secondary)
            }
        }.padding(12).fixedSize()
    }
}
