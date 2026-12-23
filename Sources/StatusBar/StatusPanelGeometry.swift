import Foundation

enum StatusPanelGeometry {
    static func menuAnchor(at point: CGPoint, replica: CGRect?, visibleFrame: CGRect) -> CGRect {
        if let replica, replica.contains(point) { return replica }
        return CGRect(x: point.x, y: visibleFrame.maxY, width: 0, height: 0)
    }

    static func top(under anchor: CGRect, within screen: CGRect) -> CGFloat {
        min(anchor.minY, screen.maxY) - 4
    }

    static func frame(size: CGSize, under anchor: CGRect, within screen: CGRect, trailing: Bool = false) -> CGRect {
        let top = top(under: anchor, within: screen)
        let width = min(size.width, screen.width)
        let height = min(size.height, max(0, top - screen.minY))
        let origin = trailing ? anchor.maxX - width : anchor.midX - width / 2
        return CGRect(x: min(max(origin, screen.minX), screen.maxX - width),
                      y: top - height, width: width, height: height)
    }

    static func submenuFrame(size: CGSize, beside row: CGRect, parent: CGRect, within screen: CGRect) -> CGRect {
        let right = parent.maxX - 2
        let left = parent.minX + 2
        let rightSpace = max(0, screen.maxX - right)
        let leftSpace = max(0, left - screen.minX)
        let openRight = size.width <= rightSpace || (size.width > leftSpace && rightSpace >= leftSpace)
        let sideSpace = openRight ? rightSpace : leftSpace
        let width = min(size.width, screen.width, max(160, sideSpace))
        let x = openRight ? right : left - width
        let height = min(size.height, screen.height)
        return CGRect(x: min(max(x, screen.minX), screen.maxX - width),
                      y: min(max(row.maxY + 5 - height, screen.minY), screen.maxY - height),
                      width: width, height: height)
    }

    static func isHeadingIntoSubmenu(from previous: CGPoint, to point: CGPoint,
                                     parent: CGRect, submenu: CGRect) -> Bool {
        let opensRight = submenu.midX > parent.midX
        let direction: CGFloat = opensRight ? 1 : -1
        let edge = opensRight ? submenu.minX : submenu.maxX
        let distance = (edge - previous.x) * direction
        let progress = (point.x - previous.x) * direction
        guard progress > 0, progress <= distance else { return false }
        let fraction = progress / distance
        let bottom = previous.y + (submenu.minY - 8 - previous.y) * fraction
        let top = previous.y + (submenu.maxY + 8 - previous.y) * fraction
        return point.y >= bottom && point.y <= top
    }

    static func draggedFrame(size: CGSize, filled: CGRect, from start: CGPoint, to point: CGPoint) -> CGRect {
        // Keep the grab at the same fraction across the title and the same distance from its top.
        let fraction = min(1, max(0, (start.x - filled.minX) / max(1, filled.width)))
        return CGRect(x: (point.x - size.width * fraction).rounded(),
                      y: (point.y + filled.maxY - start.y - size.height).rounded(),
                      width: size.width, height: size.height)
    }

    static func pinnedFrame(size: CGSize, previous: CGRect, within screen: CGRect) -> CGRect {
        let width = min(size.width, screen.width)
        let height = min(size.height, screen.height)
        return CGRect(x: min(max(previous.minX, screen.minX), screen.maxX - width),
                      y: min(max(previous.maxY - height, screen.minY), screen.maxY - height),
                      width: width, height: height)
    }
}
