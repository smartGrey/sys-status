import SwiftUI

extension DesktopBoard {
    func hoverItem(at point: CGPoint) -> (DesktopSection, DesktopItem)? {
        guard !interacting, !inLiveResize, !isHiddenOrHasHiddenAncestor,
            controller?.menuTracking.isActive == false, controller?.preview?.isVisible != true,
            popover?.isShown != true, !handles.contains(where: { $0.1.contains(point) }),
            let section = section(at: point), !section.group.collapsed, let i = section.index(at: point)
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
    private var target: DesktopItem?
    private var group: String?
    private var suppressed: String?
    private var loading: Task<Void, Never>?
    private var leaving: Task<Void, Never>?
    private var generation = 0
    private var panel: HoverPanel?
    private var anchorY: CGFloat?
    private(set) var presentedID: String?

    init() {
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 128
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(spaceChanged(_:)), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
    }

    func consume(_ event: NSEvent) -> Bool {
        if event.type == .keyDown && event.keyCode == 53 {
            if presentedID != nil { return escape() }
            cancel()
            return false
        }
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown].contains(event.type) {
            cancel()
        }
        return false
    }

    func reset() {
        cancel()
        cache.removeAllObjects()
        panel = nil
    }

    func escape() -> Bool {
        guard let id = target?.id else { return false }
        let source = board
        cancel()
        board = source
        suppressed = id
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
        group = nil
        anchorY = nil
        suppressed = nil
        board = nil
        presentedID = nil
        panel?.dismiss(animated: animated)
    }

    func revalidate(_ sender: DesktopBoard) {
        guard sender === board, let target else { return }
        let hit = sender.hoverItem(at: sender.hover)
        if hit?.1 != target || hit?.0.group.id != group { cancel() }
    }

    func move(_ sender: DesktopBoard, to point: CGPoint) {
        guard let owner = sender.controller, owner.settings.hover.enabled, sender.window?.isVisible == true else {
            cancel(on: sender)
            return
        }
        guard let (section, item) = sender.hoverItem(at: point) else {
            guard sender === board else { return }
            suppressed = nil
            guard leaving == nil else { return }
            loading?.cancel()
            generation += 1
            target = nil
            leaving = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                self?.clear(animated: true)
            }
            return
        }
        if board !== sender { cancel() }
        guard suppressed != item.id else { return }
        suppressed = nil
        leaving?.cancel()
        leaving = nil
        guard target != item || group != section.group.id else { return }
        if group != section.group.id { anchorY = nil }
        let wait = owner.settings.hover.milliseconds(continuing: presentedID != nil)
        if presentedID != nil && !owner.settings.hover.accelerate {
            panel?.dismiss(animated: true)
            presentedID = nil
        }
        board = sender
        group = section.group.id
        target = item
        generation += 1
        loading?.cancel()
        loading = Task { [weak self, weak sender, ticket = generation] in
            do { try await Task.sleep(for: .milliseconds(wait)) } catch { return }
            guard let self, let sender, let owner = sender.controller, ticket == generation else { return }
            let scale = sender.window?.backingScaleFactor ?? 2
            let root = owner.root
            let identity = owner.rootIdentity
            let hidden = owner.settings.showHidden
            let source = await Task.detached(priority: .userInitiated) {
                DesktopPreviewSource(item, root: root, identity: identity, showHidden: hidden, scale: scale)
            }.value
            guard ticket == generation else { return }
            if let source, !source.folder, let hit = cache.object(forKey: source.key) {
                show(item, content: hit.content, on: sender)
                return
            }
            guard let source else {
                show(item, content: .init(), on: sender)
                return
            }
            // Avoid a metadata flash for fast thumbnails. Slow formats get an immediate fallback.
            let placeholder = Task { [weak self, weak sender] in
                do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
                guard let self, let sender, ticket == generation else { return }
                show(item, content: .init(), on: sender)
            }
            defer { placeholder.cancel() }
            let content = await source.load()
            guard ticket == generation else { return }
            guard let content else {
                cancel()
                return
            }
            if !source.folder { cache.setObject(Cached(content), forKey: source.key, cost: content.cost) }
            show(item, content: content, on: sender)
        }
    }

    private func show(_ item: DesktopItem, content: DesktopPreviewContent, on sender: DesktopBoard) {
        guard let window = sender.window, window.isVisible, let screen = window.screen,
            let (section, current) = sender.hoverItem(at: sender.hover), current == item,
            section.group.id == group, sender.controller?.items[item.id] == item
        else {
            cancel()
            return
        }
        let box = window.convertToScreen(sender.convert(section.frame, to: nil))
        let pointer = window.convertPoint(toScreen: sender.convert(sender.hover, to: nil))
        let icon = sender.thumbnails[item.thumbnailKey] ?? sender.icons[item.thumbnailKey]
        let view = DesktopHoverCard(item: item, content: content, icon: icon, scale: screen.backingScaleFactor)
        let p = panel ?? HoverPanel()
        panel = p
        if anchorY == nil { anchorY = pointer.y }
        let size = p.prepare(view)
        let frame = Self.placement(
            size, group: box, pointer: pointer, anchor: anchorY ?? pointer.y, in: screen.visibleFrame)
        p.present(frame, parent: window)
        presentedID = item.id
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

    func prepare(_ view: DesktopHoverCard) -> CGSize {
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
