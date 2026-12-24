import SwiftUI

/// The quick panel owns its preview independently of the main library selection.
@MainActor
final class PromptQuickPreview {
    private weak var owner: PromptController?
    private var panel: HoverPanel?
    private var waiting: Task<Void, Never>?
    private(set) var shown: UUID?

    init(owner: PromptController) {
        self.owner = owner
    }

    func update(in parent: PromptQuickPanel, afterSearch: Bool = false) {
        guard let id = parent.search.current else { dismiss(); return }
        cancelPending()
        guard shown != id else { return }
        // During the search delay the old result may no longer even be in the list.
        if afterSearch, shown != nil { dismiss() }
        waiting = Task { [weak self, weak parent] in
            if afterSearch { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled, let owner = self?.owner, let item = owner.library.entries[id] else { return }
            let body = await PromptPreviewBody.load(item, library: owner.library)
            guard !Task.isCancelled, let self, let parent, parent.isVisible, parent.search.current == id else { return }
            guard let screen = parent.screen,
                  let bounds = Self.bounds(beside: parent.frame, visible: screen.visibleFrame) else { dismiss(); return }
            let card = PromptPreviewCard(item: item, content: body, document: owner.document,
                                         width: bounds.width, height: bounds.height)
            let panel = panel ?? HoverPanel()
            self.panel = panel
            let size = panel.prepare(NSHostingView(rootView: card))
            guard size.height <= bounds.height, size.width <= bounds.width else { dismiss(); return }
            let y = bounds.minY >= parent.frame.maxY ? bounds.minY : bounds.maxY - size.height
            panel.present(CGRect(origin: CGPoint(x: bounds.minX, y: y), size: size), parent: parent)
            shown = id
        }
    }

    func cancelPending() {
        waiting?.cancel()
        waiting = nil
    }

    func dismiss() {
        cancelPending()
        shown = nil
        panel?.dismiss(animated: false)
    }

    /// Keep the reading edge fixed while the content height changes.
    static func bounds(beside parent: CGRect, visible: CGRect) -> CGRect? {
        let area = visible.insetBy(dx: 10, dy: 10)
        let gap: CGFloat = 12
        let minWidth: CGFloat = 248
        let maxHeight = floor(area.height * 0.6)
        let right = area.maxX - parent.maxX - gap
        let left = parent.minX - gap - area.minX
        if max(left, right) >= minWidth {
            let width = min(404, right >= minWidth ? right : left)
            let x = right >= minWidth ? parent.maxX + gap : parent.minX - gap - width
            let top = min(area.maxY, parent.maxY)
            let height = min(maxHeight, top - area.minY)
            return CGRect(x: x, y: top - height, width: width, height: height)
        }
        let below = parent.minY - gap - area.minY
        let above = area.maxY - parent.maxY - gap
        let height = min(maxHeight, max(below, above))
        guard area.width >= minWidth, height >= 150 else { return nil }
        let width = min(404, area.width)
        let x = max(area.minX, min(parent.midX - width / 2, area.maxX - width))
        let y = below >= above ? parent.minY - gap - height : parent.maxY + gap
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
