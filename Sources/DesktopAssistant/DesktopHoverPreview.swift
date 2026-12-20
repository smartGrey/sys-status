import SwiftUI
import UniformTypeIdentifiers

private struct PreviewTarget: Equatable {
    let group: String
    let item: DesktopItem
    let tiles: [DesktopItem]
    let count: Int
    let layout: DesktopPreviewLayout
    let showHidden: Bool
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
        return previewTarget(row.section, row.item, tiles: tiles, count: selection.count)
    }

    fileprivate func previewTarget(
        _ section: DesktopSection, _ item: DesktopItem, tiles: [DesktopItem] = [], count: Int = 0
    ) -> PreviewTarget {
        let folder = item.folder && count <= 1
        let box = window?.convertToScreen(convert(section.frame, to: nil)) ?? section.frame
        let layout = DesktopPreviewLayout(preset: controller?.settings.hover.size ?? .roomy, group: box,
            screen: window?.screen?.visibleFrame ?? bounds, scale: window?.backingScaleFactor ?? 2)
        return PreviewTarget(group: section.group.id, item: item, tiles: tiles, count: count,
                             layout: layout, showHidden: folder && controller?.settings.showHidden == true)
    }

    func hoverItem(at point: CGPoint) -> (DesktopSection, DesktopItem)? {
        guard canPreview, resizeHandle(at: point) == nil, let section = section(at: point),
            !section.group.collapsed, let i = section.index(at: point)
        else { return nil }
        if let edge = plusIndex(section, point), section.plus(edge)?.contains(point) == true { return nil }
        if trashHit(at: point) != nil { return nil }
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
            if let (section, item) = sender.hoverItem(at: sender.hover), section.group.id == target.group,
                item == target.item, sender.controller?.items[item.id] == item {
                let updated = sender.previewTarget(section, item)
                if updated != target { request(updated, on: sender, wait: 0) }
                else if presented == target { position(target, on: sender) }
                return
            }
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
        let next = sender.previewTarget(section, item)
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
            if next.count > 1 {
                var images: [String: CGImage] = [:]
                showGrid(next, images: images, on: sender)
                for item in next.tiles {
                    guard !Task.isCancelled, !item.folder, !item.volume,
                        let type = UTType(filenameExtension: item.url.pathExtension),
                        type.conforms(to: .image) || type == .pdf || type.conforms(to: .movie) else { continue }
                    let content = await load(item, on: sender, layout: next.layout, grid: true)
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
            let content = await load(next.item, on: sender, layout: next.layout)
            guard ticket == generation else { return }
            guard let content else { cancel(); return }
            show(next, content: content, on: sender)
        }
    }

    private func load(
        _ item: DesktopItem, on sender: DesktopBoard, layout: DesktopPreviewLayout, grid: Bool = false
    ) async -> DesktopPreviewContent? {
        guard let owner = sender.controller else { return nil }
        let root = owner.root
        let identity = owner.rootIdentity
        let hidden = owner.settings.showHidden
        let source = await Task.detached(priority: .userInitiated) {
            DesktopPreviewSource(item, root: root, identity: identity, showHidden: hidden,
                                 scale: layout.scale, targetSize: grid ? layout.tileSize : layout.imageBounds)
        }.value
        guard !Task.isCancelled else { return nil }
        guard let source else { return .init() }
        if !source.folder, let hit = cache.object(forKey: source.key) { return hit.content }
        let limit = DesktopHoverCard.candidateLimit(height: layout.maxHeight)
        guard let content = await source.load(childLimit: limit), !Task.isCancelled else { return nil }
        if !source.folder { cache.setObject(Cached(content), forKey: source.key, cost: content.cost) }
        return content
    }

    private func matches(_ next: PreviewTarget, on sender: DesktopBoard) -> Bool {
        guard sender.controller?.items[next.item.id] == next.item else { return false }
        if next.isSelection { return sender.selectionTarget == next }
        guard let (s, item) = sender.hoverItem(at: sender.hover) else { return false }
        return sender.previewTarget(s, item) == next
    }

    private func show(_ next: PreviewTarget, content: DesktopPreviewContent, on sender: DesktopBoard) {
        guard matches(next, on: sender) else { cancel(); return }
        let item = next.item
        let icon = sender.thumbnails[item.thumbnailKey] ?? sender.icons[item.thumbnailKey]
        let view = DesktopHoverCard(item: item, content: content, icon: icon, layout: next.layout)
        present(view.fittedHost(maxHeight: next.layout.maxHeight), for: next, on: sender)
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
        let grid = DesktopPreviewGrid(tiles: tiles, count: next.count, tileSize: next.layout.tileSize)
        present(NSHostingView(rootView: grid), for: next, on: sender)
    }

    private func present<Content: View>(_ host: NSHostingView<Content>, for next: PreviewTarget, on sender: DesktopBoard) {
        let p = panel ?? HoverPanel()
        panel = p
        let size = p.prepare(host)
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
        let frame = next.layout.placement(
            size ?? panel.frame.size, group: box, pointer: pointer, anchor: anchorY ?? pointer.y, in: screen.visibleFrame)
        if size != nil || frame != panel.frame { panel.present(frame, parent: window) }
        presented = next
    }
}

@MainActor
final class HoverPanel: NSPanel {
    private static let radius: CGFloat = 18
    // The behind-window blur is composited separately from the layer's clipped contents.
    // Keep the entire continuous curve in the fixed caps; only stretch the straight edges.
    private static let materialMask: NSImage = {
        let cap = ceil(radius * 1.6)
        let side = cap * 2 + 2
        let size = CGSize(width: side, height: side)
        let path = RoundedRectangle(cornerRadius: radius, style: .continuous)
            .path(in: CGRect(origin: .zero, size: size)).cgPath
        let mask = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setFill()
            NSBezierPath(cgPath: path).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: cap, left: cap, bottom: cap, right: cap)
        mask.resizingMode = .stretch
        return mask
    }()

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
        material.layer?.cornerRadius = Self.radius
        material.layer?.cornerCurve = .continuous
        material.layer?.masksToBounds = true
        material.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        material.layer?.borderWidth = 0.7
        contentView = material
        material.maskImage = Self.materialMask
    }

    func prepare<Content: View>(_ host: NSHostingView<Content>) -> CGSize {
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
        let resized = self.frame.size != frame.size
        setFrame(frame, display: true)
        if resized { invalidateShadow() }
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

struct DesktopHoverCard: View {
    let item: DesktopItem
    let content: DesktopPreviewContent
    let icon: NSImage?
    let layout: DesktopPreviewLayout
    private(set) var rowLimit: Int?
    private(set) var imageHeight: CGFloat?
    var visibleCount: Int { rowLimit ?? content.listing?.children.count ?? 0 }
    var remainingCount: Int { (content.listing?.count ?? 0) - visibleCount }

    private static let childHeight: CGFloat = 16
    private static let childSpacing: CGFloat = 7

    private var metrics: DesktopPreviewSize.Metrics { layout.preset.metrics }

    private var innerWidth: CGFloat {
        if let image = content.image {
            let bounds = layout.imageBounds
            let fitted = bounds.height * CGFloat(image.width) / CGFloat(image.height)
            return min(bounds.width, max(324, ceil(fitted)))
        }
        let width = content.text?.isEmpty == false ? metrics.textWidth : (item.folder ? metrics.folderWidth : metrics.infoWidth)
        return max(1, min(layout.maxWidth, width) - 20)
    }

    private func mediaHeight(_ image: CGImage) -> CGFloat {
        let fitted = innerWidth * CGFloat(image.height) / CGFloat(image.width)
        return imageHeight ?? min(layout.imageBounds.height, max(118, ceil(fitted)))
    }

    static func candidateLimit(height: CGFloat) -> Int {
        // This upper bound deliberately ignores the icon, footer and insets.
        Int(ceil(height / (childHeight + childSpacing)))
    }

    func fittedHost(maxHeight: CGFloat) -> NSHostingView<Self> {
        var card = self
        let host = NSHostingView(rootView: card)
        // Measure with the actual footer, including wrapped names and details.
        let overflow = ceil(host.fittingSize.height - maxHeight)
        guard overflow > 0 else { return host }
        if let image = content.image {
            card.imageHeight = max(1, mediaHeight(image) - overflow)
            host.rootView = card
            return host
        }
        let text = content.text?.isEmpty == false
        guard text || visibleCount > 0 else { return host }
        var low = text ? 1 : 0, high = (text ? metrics.lines : visibleCount) - 1
        while low < high {
            let mid = (low + high + 1) / 2
            card.rowLimit = mid
            host.rootView = card
            if host.fittingSize.height <= maxHeight { low = mid } else { high = mid - 1 }
        }
        card.rowLimit = low
        host.rootView = card
        return host
    }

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
                Image(decorative: image, scale: layout.scale).resizable().scaledToFit()
                    .frame(width: innerWidth, height: mediaHeight(image))
                    .background(.black.opacity(0.14), in: RoundedRectangle(cornerRadius: 11))
                    .clipShape(RoundedRectangle(cornerRadius: 11))
            } else if let text = content.text, !text.isEmpty {
                Text(verbatim: text).font(.system(size: metrics.font, design: .monospaced))
                    .lineSpacing(3).lineLimit(rowLimit ?? metrics.lines)
                    .frame(width: max(1, innerWidth - 24), alignment: .topLeading).padding(12)
                    .background(.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
            } else if let listing = content.listing {
                let visible = listing.children.prefix(visibleCount)
                VStack(alignment: .leading, spacing: Self.childSpacing) {
                    ForEach(visible, id: \.name) { child in
                        Label(child.name, systemImage: child.folder ? "folder.fill" : "doc").lineLimit(1)
                            .truncationMode(.middle)
                            .frame(minHeight: Self.childHeight)
                    }
                    if listing.count == 0 { Text("空文件夹").foregroundStyle(.secondary) }
                    if remainingCount > 0 {
                        Text("还有 \(remainingCount) 项").foregroundStyle(.secondary).lineLimit(1)
                    }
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
        .frame(width: innerWidth, alignment: .leading)
        .padding(10).fixedSize()
    }
}

struct DesktopPreviewGrid: View {
    struct Tile: Identifiable {
        let item: DesktopItem
        let image: NSImage
        let thumbnail: Bool
        var id: String { item.id }
    }

    let tiles: [Tile]
    let count: Int
    let tileSize: CGSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("已选 \(count) 项").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(tileSize.width), spacing: 12), count: 2), spacing: 10) {
                ForEach(tiles) { tile in
                    VStack(spacing: 5) {
                        Image(nsImage: tile.image).resizable().scaledToFit()
                            .frame(width: tile.thumbnail ? tileSize.width : min(54, tileSize.height),
                                   height: tile.thumbnail ? tileSize.height : min(54, tileSize.height))
                            .frame(width: tileSize.width, height: tileSize.height)
                            .background(.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                        Text(verbatim: tile.item.name).font(.callout).lineLimit(1).truncationMode(.middle)
                            .frame(width: tileSize.width)
                    }
                }
            }.frame(width: tileSize.width * 2 + 12)
            if count > tiles.count {
                Text("还有 \(count - tiles.count) 项").foregroundStyle(.secondary)
            }
        }.padding(12).fixedSize()
    }
}
