import AppKit

@MainActor
class ResultMenuButton: NSPopUpButton {
    override func rightMouseDown(with event: NSEvent) {
        guard isEnabled, let menu else { return }
        let edge = NSPoint(x: bounds.minX, y: isFlipped ? bounds.maxY : bounds.minY)
        menu.popUp(positioning: nil, at: edge, in: self)
    }
}

@MainActor
final class ResultLocationButton: ResultMenuButton {
    var absolutePath = ""
    private var tracking: NSTrackingArea?
    private var pendingHover: Task<Void, Never>?
    private var pathPopover: NSPopover?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInActiveApp, .mouseEnteredAndExited],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        pendingHover?.cancel()
        guard pathPopover?.isShown != true else { return }
        pendingHover = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, let window, window.isKeyWindow,
                  bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) else { return }
            showPath()
        }
    }

    override func mouseExited(with event: NSEvent) { scheduleDismissal() }

    override func mouseDown(with event: NSEvent) {
        dismissPath()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        dismissPath()
        super.rightMouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        dismissPath()
        super.keyDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { dismissPath() }
    }

    private func scheduleDismissal() {
        pendingHover?.cancel()
        pendingHover = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.dismissPath()
        }
    }

    private func dismissPath() {
        pendingHover?.cancel()
        pendingHover = nil
        pathPopover?.close()
        pathPopover = nil
    }

    private func showPath() {
        let path = NSTextField(wrappingLabelWithString: absolutePath)
        path.font = .systemFont(ofSize: 12)
        path.isSelectable = true
        path.lineBreakMode = .byCharWrapping
        path.preferredMaxLayoutWidth = 300
        path.widthAnchor.constraint(equalToConstant: 300).isActive = true
        let copy = NSButton(title: "复制路径", target: self, action: #selector(copyFromPopover(_:)))
        copy.controlSize = .small
        copy.bezelStyle = .rounded
        let row = NSStackView(views: [path, copy])
        row.spacing = 10
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false

        let content = LocationPathContent()
        content.onEnter = { [weak self] in self?.pendingHover?.cancel() }
        content.onExit = { [weak self] in self?.scheduleDismissal() }
        content.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10)
        ])
        let size = row.fittingSize
        content.frame.size = NSSize(width: ceil(size.width) + 24, height: ceil(size.height) + 20)
        let controller = NSViewController()
        controller.view = content
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = controller
        popover.contentSize = content.frame.size
        pathPopover = popover
        popover.show(relativeTo: bounds, of: self, preferredEdge: .minY)
    }

    @discardableResult func copyPath(to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(absolutePath, forType: .string)
    }

    @objc private func copyFromPopover(_ sender: NSButton) {
        if copyPath() { sender.title = "已复制" }
    }
}

@MainActor
private final class LocationPathContent: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInActiveApp, .mouseEnteredAndExited],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}
