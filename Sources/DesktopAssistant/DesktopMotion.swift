import AppKit

extension DesktopBoard {
    func rowShift(_ s: DesktopSection, _ i: Int) -> CGFloat {
        guard let old = previousRows[s.group.id + "|" + s.entries[i].id] else { return 0 }
        return (old - s.rect(i).minY) * ease
    }
    func animateLayout() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        previousFrames = Dictionary(uniqueKeysWithValues: sections.map { ($0.group.id, $0.frame) })
        previousRows = [:]
        for s in sections {
            for i in s.visible(in: boardBounds) { previousRows[s.group.id + "|" + s.entries[i].id] = s.rect(i).minY }
        }
        animationStart = ProcessInfo.processInfo.systemUptime
        ease = 1
        animation?.invalidate()
        let t = Timer(timeInterval: 1 / 60.0, repeats: true) { [weak self] timer in
            if self == nil { timer.invalidate(); return }
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                // Draw content and material with the same sampled animation progress.
                let remaining = max(0, 1 - (ProcessInfo.processInfo.systemUptime - animationStart) / 0.14)
                ease = remaining * remaining * remaining
                needsDisplay = true
                if ease <= 0 {
                    animation?.invalidate()
                    previousFrames = [:]
                    previousRows = [:]
                    previousInsertion = nil
                }
                syncGlass()
            }
        }
        animation = t
        RunLoop.main.add(t, forMode: .common)
    }
    func startEdgeScroll() {
        guard edgeTimer == nil else { return }
        let rate = marquee != nil && !quick ? 60.0 : 30.0
        let timer = Timer(timeInterval: 1 / rate, repeats: true) { [weak self] t in
            if self == nil { t.invalidate(); return }
            MainActor.assumeIsolated { [weak self] in
                guard let self, lockedDrop == nil, pendingDrop == nil, let p = dragPoint else { return }
                if marquee != nil {
                    guard NSEvent.pressedMouseButtons & 1 != 0 else {
                        resetPointer()
                        return
                    }
                    advanceMarquee(at: ProcessInfo.processInfo.systemUptime)
                    return
                }
                guard boardBounds.contains(p) else { return }
                func step(_ y: CGFloat, _ minY: CGFloat, _ maxY: CGFloat) -> CGFloat {
                    min(0, y - minY - 22) * 0.45 + max(0, 22 - maxY + y) * 0.45
                }
                let box = boardBounds
                if quick {
                    let dy = step(p.y, box.minY, box.maxY)
                    if dy != 0 { panelOffset += dy; reload() }
                } else {
                    let dx = step(p.x, box.minX, box.maxX)
                    if dx != 0 && width > box.width {
                        horizontal += dx
                        reload()
                        if draggingGroup != nil { dragGroup(to: p) }
                    }
                    if draggingGroup == nil, let s = section(at: p), s.body.contains(p) {
                        let dy = step(p.y, s.body.minY, s.body.maxY)
                        if dy != 0 && s.maxOffset > 0 { scrollTo(s, value: s.offset + dy); reload() }
                    }
                }
            }
        }
        edgeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    func showMatches(_ s: DesktopSection) {
        guard let owner = controller else { return }
        let pop = NSPopover()
        let body = NSViewController()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: min(320, CGFloat(s.entries.count) * 34 + 10)))
        scroll.hasVerticalScroller = true
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 2
        for item in s.entries {
            let button = DesktopMatchButton(item: item, owner: owner)
            button.finish = { [weak pop] in pop?.close() }
            stack.addArrangedSubview(button)
            button.widthAnchor.constraint(equalToConstant: 280).isActive = true
            button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        stack.frame.size = stack.fittingSize
        scroll.documentView = stack
        body.view = scroll
        pop.contentViewController = body
        pop.behavior = .transient
        popover = pop
        pop.show(relativeTo: s.title, of: self, preferredEdge: .maxY)
        stack.scrollToBeginningOfDocument(nil)
    }
}

private final class DesktopMatchButton: NSButton {
    var finish: (() -> Void)?
    let item: DesktopItem
    weak var owner: DesktopAssistantController?
    init(item: DesktopItem, owner: DesktopAssistantController) {
        self.item = item
        self.owner = owner
        super.init(frame: .zero)
        title = item.name
        lineBreakMode = .byTruncatingMiddle
        alignment = .left
        target = self
        action = #selector(choose)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func choose() {
        finish?()
        if item.volume || owner?.validated(item) != nil { NSWorkspace.shared.open(item.url) }
    }
}
