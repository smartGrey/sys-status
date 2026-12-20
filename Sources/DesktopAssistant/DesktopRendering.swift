import AppKit
import UniformTypeIdentifiers

extension DesktopBoard {
    func image(for item: DesktopItem) -> NSImage {
        let key = item.thumbnailKey
        if let image = thumbnails[key] { return image }
        if let icon = icons[key] { return icon }
        let icon = NSWorkspace.shared.icon(forFile: item.url.path)
        if icons.count > 512 { icons.removeAll() }
        icons[key] = icon
        if !item.volume, item.stamp?.regular == true, let type = UTType(filenameExtension: item.url.pathExtension),
            type.conforms(to: .image) || type.conforms(to: .movie), requested.insert(key).inserted
        {
            let scale = window?.backingScaleFactor ?? 2
            let root = controller?.root
            let identity = controller?.rootIdentity
            Task { [weak self] in
                defer { self?.requested.remove(key) }
                guard let root else { return }
                let source = await Task.detached(priority: .utility) {
                    DesktopPreviewSource(item, root: root, identity: identity, showHidden: false,
                                         scale: scale, targetSize: CGSize(width: 72, height: 72))
                }.value
                guard let source, let cg = await source.quickThumbnail(),
                    let self, controller?.items[item.id] == item else { return }
                if thumbnails.count > 256 { thumbnails.removeAll() }
                thumbnails[key] = NSImage(cgImage: cg, size: .zero)
                needsDisplay = true
            }
        }
        return icon
    }

    private func backing(_ rect: CGRect, reading: DesktopInk) {
        guard reading.backing > 0.01 else { return }
        // Feather both axes; avoid rectangular badges on a very busy wallpaper.
        let alpha = 1 - pow(1 - reading.backing, 1.0 / 8)
        let color = reading.opposite.withAlphaComponent(alpha)
        for step in 0..<8 {
            let spread = CGFloat(step)
            fill(rect.insetBy(dx: -2 - spread, dy: 1 - spread * 0.72), color, radius: 4 + spread)
        }
    }

    private func text(
        _ value: String, _ rect: NSRect, size: CGFloat = 15, bold: Bool = false,
        color: NSColor? = nil, lines: Bool = false, center: Bool = false, reading: DesktopInk = .panel
    ) {
        let style = NSMutableParagraphStyle()
        if center { style.alignment = .center }
        style.lineBreakMode = lines ? .byTruncatingMiddle : .byTruncatingTail
        let font = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color ?? reading.color, .paragraphStyle: style]
        if reading.backing > 0.01 {
            let width = lines ? rect.width : min(rect.width, ceil((value as NSString).size(withAttributes: [.font: font]).width))
            backing(CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height), reading: reading)
        }
        if reading.shadow > 0 {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 1.5
            shadow.shadowOffset = .zero
            shadow.shadowColor = reading.opposite.withAlphaComponent(reading.shadow)
            attrs[.shadow] = shadow
        }
        if lines {
            let parts = Self.filenameLines(value, width: rect.width, font: font)
            let first = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: 20)
            (parts.0 as NSString).draw(in: first, withAttributes: attrs)
            (parts.1 as NSString).draw(in: first.offsetBy(dx: 0, dy: 18), withAttributes: attrs)
        } else {
            (value as NSString).draw(in: rect, withAttributes: attrs)
        }
    }

    static func filenameLines(_ name: String, width: CGFloat, font: NSFont) -> (String, String) {
        // Split on grapheme boundaries. Keep the extension together on the second line.
        let ext = String((name as NSString).pathExtension.suffix(12))
        var low = 0
        var high = max(0, name.count - max(1, ext.count + 1))
        while low < high {
            let mid = (low + high + 1) / 2
            let text = String(name.prefix(mid)) as NSString
            if text.size(withAttributes: [.font: font]).width <= width - 1 { low = mid } else { high = mid - 1 }
        }
        return (String(name.prefix(low)), String(name.dropFirst(low)))
    }

    private func fill(_ rect: NSRect, _ color: NSColor, radius: CGFloat = 9) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    private func tagBackground(_ rect: CGRect, tint: NSColor, drawingDark: Bool) {
        // Cast one short shadow from the base only. Keep the tint, dot and lettering crisp.
        let shadow = NSShadow()
        shadow.shadowOffset = CGSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2
        shadow.shadowColor = tint.blended(withFraction: drawingDark ? 0.43 : 0.60, of: .black)?.withAlphaComponent(0.46)
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        fill(rect, drawingDark ? .white.withAlphaComponent(0.70) : DesktopPalette.color(0x101720, 0.62), radius: 4)
        NSGraphicsContext.restoreGraphicsState()
        fill(rect, tint.withAlphaComponent(0.23), radius: 4)
    }

    private func symbol(_ name: String, x: CGFloat, y: CGFloat, reading: DesktopInk, tint: NSColor? = nil) {
        backing(CGRect(x: x - 7, y: y - 8, width: 14, height: 16), reading: reading)
        guard
            let icon = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [tint ?? reading.secondary(0.90)]))
        else { return }
        let w: CGFloat = name == "ellipsis" || name == "trash" ? 15 : 13
        let scale = w / max(icon.size.width, icon.size.height)
        let width = icon.size.width * scale
        let height = icon.size.height * scale
        icon.draw(
            in: NSRect(x: x - width / 2, y: y - height / 2, width: width, height: height), from: .zero,
            operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func drawTrashButton(_ frame: CGRect, reading: DesktopInk) {
        var color = reading.secondary(0.72)
        if frame.contains(hover) {
            color = DesktopPalette.color(reading.dark ? 0xBB2328 : 0xFF9289)
            fill(frame, DesktopPalette.color(0xFF5349, trashPress == nil ? 0.15 : 0.28), radius: frame.width / 2)
        }
        symbol("trash", x: frame.midX, y: frame.midY, reading: reading, tint: color)
    }

    private static let trashFade = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceGray(), colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1)] as CFArray,
        locations: nil)!

    private func drawRow(_ section: DesktopSection, index: Int, owner: DesktopAssistantController) {
        let row = section.rect(index)
        let item = section.entries[index]
        let group = section.group.id
        let box = section.icon(index)
        let tags = owner.organization.tagsForDisplay(item.id)
        let x = box.maxX + 9
        let w = row.maxX - x - 7
        let name = item.name.replacingOccurrences(of: "\n", with: " ")
        let width = (name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 15)]).width
        let two = width > w
        let h: CGFloat = two ? 36 : 18
        let y = row.midY - (h + (tags.isEmpty ? 0 : 16)) / 2
        let label = CGRect(x: x, y: y, width: min(w, ceil(width)), height: h + 1)
        let base = localInk(group, .file(item.id), in: label)
        let wash: NSColor?
        if selection.contains(item.id) {
            let selectionRect = row.insetBy(dx: 0, dy: 1.5)
            let selected = base.dark ? DesktopPalette.color(0x457EAC, 0.24) : DesktopPalette.selection
            wash = selected
            fill(selectionRect, selected)
            let active = selection.count > 1 && group == selectionGroup && item.id == anchor
            let edge = base.dark ? DesktopPalette.color(0x124E74, 0.45) : DesktopPalette.edge
            (active ? edge.withAlphaComponent(0.88) : edge).setStroke()
            let border = NSBezierPath(roundedRect: selectionRect.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
            border.lineWidth = active ? 2 : 1
            border.stroke()
        } else {
            let flashing = highlighted.contains(item.id) && ProcessInfo.processInfo.systemUptime < highlightEnd
            wash = flashing ? .systemMint.withAlphaComponent(0.22) : row.contains(hover) ? base.color.withAlphaComponent(0.12) : nil
            if let wash { fill(row, wash) }
        }
        let reading = ink(base, over: wash)
        let image = image(for: item)
        let scale = 40 / max(1, max(image.size.width, image.size.height))
        let icon = box.insetBy(dx: (40 - image.size.width * scale) / 2, dy: (40 - image.size.height * scale) / 2)
        let thumbnail = !quick && thumbnails[item.thumbnailKey] != nil
        if thumbnail {
            NSGraphicsContext.saveGraphicsState()
            let shade = NSShadow()
            shade.shadowOffset = CGSize(width: 0, height: -1)
            shade.shadowBlurRadius = 2
            shade.shadowColor = DesktopPalette.color(0x101C28, 0.16)
            shade.set()
        }
        image.draw(
            in: icon, from: .zero, operation: .sourceOver, fraction: item.hidden ? 0.6 : 1, respectFlipped: true, hints: nil)
        if thumbnail {
            NSGraphicsContext.restoreGraphicsState()
            reading.color.withAlphaComponent(0.16).setStroke()
            let outline = NSBezierPath(rect: icon.insetBy(dx: 0.25, dy: 0.25))
            outline.lineWidth = 0.5
            outline.stroke()
        }
        // Keep the full layout. Fade only the labels and their backing, never the wallpaper or selection.
        let button = hoveredTrashButton(section, index)
        let context = NSGraphicsContext.current?.cgContext
        if button != nil { context?.beginTransparencyLayer(in: row.insetBy(dx: -12, dy: -12), auxiliaryInfo: nil) }
        text(name, NSRect(x: x, y: y, width: w, height: h + 1), lines: two, reading: reading)
        let tagInk = reading.dark ? DesktopPalette.color(0x101C28) : NSColor.white
        var next = x
        let style = owner.settings.tagStyle
        let inset: CGFloat = style.showsDots ? 10 : 0
        for tag in tags.prefix(w < 202 ? 1 : 2) {
            let tint = style.tint(tag.color)
            let width = min(
                81, ceil((tag.name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width) + 12 + inset)
            let rect = NSRect(x: next, y: y + h + 1, width: width, height: 15)
            tagBackground(rect, tint: tint, drawingDark: reading.dark)
            if style.showsDots {
                fill(CGRect(x: next + 5, y: rect.midY - 3, width: 6, height: 6), tint, radius: 3)
            }
            text(
                tag.name, rect.insetBy(dx: 5, dy: 0).divided(atDistance: inset, from: .minXEdge).remainder, size: 12,
                color: tint.blended(withFraction: 0.7, of: tagInk) ?? tagInk)
            next += width + 4
        }
        let shown = w < 202 ? 1 : 2
        if tags.count > shown {
            let rect = CGRect(x: next, y: y + h, width: 40, height: 16)
            text("+\(tags.count - shown)", rect, size: 12, reading: ink(localInk(group, .overflow(item.id), in: rect), over: wash))
        }
        if let button, let context {
            let end = button.minX - 4
            context.saveGState()
            context.setBlendMode(.destinationOut)
            context.drawLinearGradient(
                Self.trashFade, start: CGPoint(x: end - 16, y: row.midY), end: CGPoint(x: end, y: row.midY),
                options: .drawsAfterEndLocation)
            context.restoreGState()
            context.endTransparencyLayer()
            drawTrashButton(button, reading: ink(localInk(group, .trash, in: button), over: wash))
        }
    }

    func updateHover(_ point: NSPoint) {
        let old = hover
        hover = point
        if old != point { controller?.hoverPreview.move(self, to: point) }
        for s in sections where s.frame.contains(old) || s.frame.contains(point) {
            setNeedsDisplay(s.frame)
        }
        if resizeHandle(at: point)?.index != resizeHandle(at: old)?.index { needsDisplay = true }
    }
    func cardPath(_ frame: CGRect, style: DesktopStyle, floating: Bool) -> NSBezierPath {
        let radius = min(style.radius, frame.height / 2, frame.width / 2)
        guard !floating && style.gap == 0 else {
            return NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        }
        let path = NSBezierPath()
        let corners = [
            CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.maxY),
            CGPoint(x: frame.minX, y: frame.maxY),
        ]
        path.move(to: CGPoint(x: frame.minX, y: frame.midY))
        for i in corners.indices {
            let pt = corners[i]
            let joined = sections.contains { $0.frame != frame && $0.frame.insetBy(dx: -0.25, dy: -0.25).contains(pt) }
            if joined || radius == 0 {
                path.line(to: pt)
            } else {
                path.appendArc(from: pt, to: corners[(i + 1) % 4], radius: radius)
            }
        }
        path.close()
        return path
    }
    // A single silhouette keeps shared edges clean. Clip the caster itself out
    // so a fully transparent card leaves its wallpaper untouched.
    private func castShadow(_ path: NSBezierPath, lifted: Bool) {
        guard !path.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let exterior = NSBezierPath(rect: path.bounds.insetBy(dx: -32, dy: -32))
        exterior.append(path)
        exterior.windingRule = .evenOdd
        exterior.addClip()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = lifted ? 14 : 6
        shadow.shadowOffset = CGSize(width: 0, height: lifted ? -4 : -2)
        shadow.shadowColor = DesktopPalette.color(0x0D1B2B, lifted ? 0.22 : 0.12)
        shadow.set()
        NSColor.black.setFill()
        path.fill()
    }

    private func shell(_ frame: CGRect, style: DesktopStyle, floating: Bool, reading: DesktopInk) {
        let path = cardPath(frame, style: style, floating: floating)
        NSGraphicsContext.saveGraphicsState()
        if floating && !usesNativeGlass { castShadow(path, lifted: true) }
        path.addClip()
        if !usesNativeGlass {
            let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            if !reduce {
                blurredWallpaper?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                style.toneColor.setFill()
                path.fill()
            }
            DesktopPalette.color(0x12161D, reduce ? 1 : style.density / 100).setFill()
            path.fill()
        }
        if style.enhancedEdges || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            // Shared edges are drawn once by the card on the right or below.
            if style.gap == 0 && !floating {
                for neighbor in sections where neighbor.frame != frame {
                    let r = neighbor.frame
                    if abs(r.minX - frame.maxX) < 0.25 || abs(r.minY - frame.maxY) < 0.25 {
                        let clip = NSBezierPath(rect: frame)
                        clip.appendRect(r.insetBy(dx: -1.5, dy: -1.5))
                        clip.windingRule = .evenOdd
                        clip.addClip()
                    }
                }
            }
            let outline = NSBezierPath(cgPath: path.cgPath.copy(strokingWithWidth: 2.4, lineCap: .round, lineJoin: .round, miterLimit: 1))
            outline.addClip()
            let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let colors: [NSColor] = contrast ? [reading.color, reading.color] : [
                .white.withAlphaComponent(0.44), .white.withAlphaComponent(0.08),
                .black.withAlphaComponent(0.12), .white.withAlphaComponent(0.30)]
            NSGradient(colors: colors)?.draw(in: frame, angle: 68)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func heading(_ s: DesktopSection, style: DesktopStyle, floating: Bool) {
        let title = s.title
        let g = s.group
        let y = title.midY
        if g.id == DesktopGroup.search {
            if draggingGroup == g.id {
                text("搜索", title.insetBy(dx: 15, dy: 11), reading: localInk(g.id, .header, in: title))
            }
            return
        }
        let count = s.entries.count + s.rows.dividers.filter { $0.part.folded }.reduce(0) { $0 + $1.count }
        let ids = unread(g)
        let new = !filtering && !ids.isEmpty
        let rx = quick ? title.maxX - 36 : s.arrow.minX
        let badge = s.badge(ids.count, quick: quick)
        let (name, textBox) = s.headingName(unread: new ? ids.count : 0, quick: quick)
        let labelWidth = textBox.width + (new ? 0 : 9 + 8 * CGFloat(String(count).count))
        let label = CGRect(x: name.minX, y: y - 8, width: labelWidth, height: 16)
        let header = localInk(g.id, .header, in: label)
        let a = quick ? CGRect(x: rx, y: y - 16, width: 30, height: 32) : s.arrow
        let arrow = localInk(g.id, .arrow, in: a.insetBy(dx: 8, dy: 8))
        // A horizontal boundary crossing the whole header needs one soft transition
        // instead of separate patches behind every control.
        let band = header.backing > 0.14 && arrow.backing > 0.14 && header.dark == arrow.dark
        if band {
            NSGraphicsContext.saveGraphicsState()
            cardPath(s.frame, style: style, floating: floating).addClip()
            let shade = header.opposite.withAlphaComponent(max(header.backing, arrow.backing))
            let edge = shade.withAlphaComponent(0)
            NSGradient(colors: [edge, shade, shade, edge], atLocations: [0, 0.29, 0.71, 1], colorSpace: .sRGB)?
                .draw(in: title, angle: 90)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            backing(label, reading: header)
        }
        func control(_ ink: DesktopInk) -> DesktopInk {
            guard band else { return ink }
            return header.withoutBacking
        }
        let reading = header.withoutBacking
        text(
            g.name, name, size: 15, bold: true,
            color: filtering && count == 0 ? reading.secondary(0.76) : reading.title(g.id), reading: reading)
        if new {
            let above = s.entries.lastIndex(where: { ids.contains($0.id) }).map { s.rect($0).minY < s.body.minY } ?? false
            fill(badge, DesktopPalette.mint, radius: 12)
            text(
                "\(above ? "↑":"↓") 新增 \(ids.count)", badge.insetBy(dx: 0, dy: 4), size: 12, bold: true,
                color: DesktopPalette.ink, center: true)
        } else {
            // Optical alignment of the smaller SF digits with the 15 pt group title.
            let countCenter = y - 0.25
            let rect = CGRect(x: min(name.maxX, textBox.maxX + 8), y: countCenter - 8.5, width: 34, height: 17)
            text("\(count)", rect, size: 13, color: reading.secondary(quick ? 0.72 : 0.84), reading: reading)
        }
        if g.id == DesktopGroup.recent && !g.collapsed && count > 3 && title.width >= 248 {
            let rect = CGRect(x: rx - 54, y: y - 8, width: 54, height: 17)
            let action = control(localInk(g.id, .recent, in: rect))
            text(recentExpanded ? "收起" : "查看全部", rect, size: 12, color: action.secondary(quick ? 0.76 : 0.86), reading: action)
        }
        if !filtering && (quick || g.id != DesktopGroup.recent || count > 3) {
            let closed = g.id == DesktopGroup.recent ? g.collapsed || !recentExpanded : g.collapsed
            let chevron = control(arrow)
            if a.contains(hover) { fill(a.insetBy(dx: 2, dy: 3), chevron.color.withAlphaComponent(0.10)) }
            symbol(closed ? "chevron.right" : "chevron.down", x: a.midX, y: y, reading: chevron)
        }
        if !quick && g.ordinary {
            let more = control(localInk(g.id, .more, in: s.more.insetBy(dx: 8, dy: 8)))
            if s.more.contains(hover) { fill(s.more.insetBy(dx: 2, dy: 3), more.color.withAlphaComponent(0.10)) }
            symbol("ellipsis", x: s.more.midX, y: y, reading: more)
        }
    }

    func paintSection(_ s: DesktopSection, owner: DesktopAssistantController, floating: Bool) {
        let group = s.group.id
        if quick {
            let ink = NSColor.white
            let expanded = !s.group.collapsed && !s.entries.isEmpty
            if expanded || s.title.contains(hover) {
                fill(
                    s.frame.insetBy(dx: 5, dy: 2), ink.withAlphaComponent(s.title.contains(hover) ? 0.09 : 0.045), radius: 11
                )
            } else {
                fill(
                    .init(x: s.frame.minX + 15, y: s.frame.maxY - 0.5, width: s.frame.width - 30, height: 0.5),
                    ink.withAlphaComponent(0.12), radius: 0)
            }
        } else {
            let reading = group == DesktopGroup.search
                ? localInk(group, .header, in: search.frame)
                : DesktopInk.solid(dark: darkLabels[group] == true)
            shell(s.frame, style: owner.displayStyle, floating: floating, reading: reading)
            if !floating && group == DesktopGroup.search {
                if reading.backing > 0 {
                    NSGraphicsContext.saveGraphicsState()
                    cardPath(s.frame, style: owner.displayStyle, floating: false).addClip()
                    backing(search.frame, reading: reading)
                    NSGraphicsContext.restoreGraphicsState()
                }
                if search.currentEditor() != nil {
                    reading.title(DesktopGroup.inbox).setStroke()
                    cardPath(s.frame, style: owner.displayStyle, floating: false).stroke()
                }
            }
        }
        heading(s, style: owner.displayStyle, floating: floating)
        guard !s.body.isEmpty, !s.group.collapsed, s.group.id != DesktopGroup.search else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: s.body).addClip()
        if s.rows.height == 0 {
            let rect = s.body.insetBy(dx: 12, dy: 16)
            let empty = localInk(group, .empty, in: rect.divided(atDistance: 68, from: .minXEdge).slice)
            text(filtering ? "无匹配项目" : "暂无项目", rect, size: 13, color: empty.secondary(0.76), reading: empty)
        }
        for d in s.rows.dividers {
            let line = s.line(d.top)
            guard line.intersects(s.body) else { continue }
            let hovering = line.contains(hover) && !quick && !filtering
            let a = s.partArrow(d.top)
            let arrow = localInk(group, .fold(d.part.id), in: a.insetBy(dx: 5, dy: 5))
            if !filtering { symbol(d.part.folded ? "chevron.right" : "chevron.down", x: a.midX, y: a.midY, reading: arrow) }
            let label = d.part.title.isEmpty && hovering ? "添加标题" : d.part.title
            var x = a.maxX + 2
            if !label.isEmpty {
                let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
                let titleWidth = ceil((label as NSString).size(withAttributes: [.font: font]).width) + 2
                let width = min(max(0, s.minus(d.top).minX - x - 24), titleWidth)
                let rect = CGRect(x: x, y: line.midY - 8, width: width, height: 17)
                let divider = localInk(group, .divider(d.part.id), in: rect)
                text(label, rect, size: 12, bold: true, color: divider.secondary(quick ? 0.82 : 0.91), reading: divider)
                x += width + 8
            }
            let end = hovering ? s.minus(d.top).minX - 5 : line.maxX - 8
            fill(
                CGRect(x: x, y: line.midY - 0.5, width: max(0, end - x), height: 1), arrow.color.withAlphaComponent(0.23), radius: 0)
            if hovering {
                let b = s.minus(d.top)
                dividerButton("minus", frame: b, reading: localInk(group, .remove, in: b))
            }
        }
        for i in s.visible(in: boardBounds) {
            var dy = rowShift(s, i)
            if s.group.ordinary {
                func shift(_ marker: CGRect?) -> CGFloat {
                    guard let marker, marker.intersects(s.frame) else { return 0 }
                    let rect = s.rect(i)
                    if abs(rect.minY - marker.midY) < 3 { return 6 }
                    if abs(rect.maxY - marker.midY) < 3 { return -6 }
                    return 0
                }
                dy += shift(previousInsertion) * ease + shift(insertion) * (1 - ease)
            }
            NSGraphicsContext.saveGraphicsState()
            if dy != 0 { NSGraphicsContext.current?.cgContext.translateBy(x: 0, y: dy) }
            drawRow(s, index: i, owner: owner)
            NSGraphicsContext.restoreGraphicsState()
        }
        if !quick, let i = plusIndex(s, hover), let button = s.plus(i) {
            dividerButton("plus", frame: button, reading: localInk(group, .add, in: button))
        }
        NSGraphicsContext.restoreGraphicsState()
        if !quick, group != DesktopGroup.recent || recentExpanded,
            let thumb = s.scrollThumb(cornerRadius: owner.displayStyle.radius) {
            let ink = localInk(group, .scroll, in: thumb)
            fill(thumb, ink.color.withAlphaComponent(s.frame.contains(hover) || scrolling ? 0.55 : 0.19), radius: thumb.width / 2)
            func fade(_ edge: CGRectEdge) {
                let top = edge == .minYEdge
                let rect = s.body.divided(atDistance: 8, from: edge).slice
                let reading = localInk(group, top ? .top : .bottom, in: rect)
                let shade = DesktopPalette.color(0x0D1B2B, reading.dark ? 0.10 : 0.16)
                NSGradient(starting: shade, ending: shade.withAlphaComponent(0))?.draw(in: rect, angle: top ? 90 : -90)
            }
            if s.offset > 1 { fade(.minYEdge) }
            if !s.atBottom { fade(.maxYEdge) }
        }
    }

    private func dividerButton(_ symbolName: String, frame: CGRect, reading: DesktopInk) {
        let button = DesktopInk.solid(dark: reading.dark)
        fill(frame, button.dark ? .white : DesktopPalette.color(0x202831), radius: 11)
        fill(frame, button.color.withAlphaComponent(frame.contains(hover) ? 0.23 : 0.1), radius: 11)
        symbol(symbolName, x: frame.midX, y: frame.midY, reading: button)
    }

    func paint(_ dirtyRect: CGRect) {
        guard let owner = controller else { return }
        if !quick && owner.groupsHidden { return }
        let box = boardBounds
        if !quick && !usesNativeGlass {
            let silhouette = NSBezierPath()
            for s in sections where s.group.id != draggingGroup {
                let frame = presentedFrame(s)
                guard frame.intersects(box), frame.insetBy(dx: -20, dy: -20).intersects(dirtyRect) else { continue }
                let card = cardPath(frame, style: owner.displayStyle, floating: false)
                let shape = box.contains(frame) ? card.cgPath : card.cgPath.intersection(CGPath(rect: box, transform: nil))
                guard !shape.isEmpty else { continue }
                // AppKit raises an exception if bounds is read before the first path is appended.
                if ease > 0 && !silhouette.isEmpty && silhouette.bounds.intersects(frame) {
                    let union = silhouette.cgPath.union(shape)
                    silhouette.removeAllPoints()
                    silhouette.append(NSBezierPath(cgPath: union))
                } else {
                    silhouette.append(NSBezierPath(cgPath: shape))
                }
            }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: viewport).addClip()
            castShadow(silhouette, lifted: false)
            NSGraphicsContext.restoreGraphicsState()
        }
        if quick {
            let r = panelSearchFrame
            fill(r, DesktopPalette.color(0x0e1014, 0.65), radius: 14)
            (search.currentEditor() == nil ? NSColor.white.withAlphaComponent(0.22) : DesktopPalette.title(DesktopGroup.inbox))
                .setStroke()
            NSBezierPath(roundedRect: r, xRadius: 14, yRadius: 14).stroke()
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: box).addClip()
        if draggingGroup != nil {
            for col in columns where col.ids.isEmpty {
                fill(col.frame.offsetBy(dx: -horizontal, dy: 0), .white.withAlphaComponent(0.09), radius: 18)
            }
        }
        for var s in sections {
            if s.group.id == draggingGroup {
                fill(s.frame, .white.withAlphaComponent(0.12), radius: owner.settings.style.radius)
                continue
            }
            s.frame = presentedFrame(s)
            if s.frame.intersects(dirtyRect) { paintSection(s, owner: owner, floating: false) }
        }
        if glassLift == nil, let liftFrame, let id = draggingGroup, var s = sections.first(where: { $0.group.id == id }) {
            s.frame = liftFrame
            paintSection(s, owner: owner, floating: true)
        }
        if let rect = resizeGuide {
            let dark = (backdrop?.tones?.average(rect, in: bounds) ?? 0.2) > 0.5
            fill(
                .init(x: rect.midX - 1, y: rect.minY + 4, width: 2, height: rect.height - 8),
                DesktopInk.solid(dark: dark).color.withAlphaComponent(0.44), radius: 1)
        }
        if quick && sections.isEmpty { text("没有匹配项目", box.insetBy(dx: 20, dy: 16), size: 14) }
        if !quick && width > box.width {
            let scale = box.width / width
            fill(
                .init(x: box.minX + horizontal * scale, y: box.maxY - 4, width: box.width * scale, height: 4),
                .white.withAlphaComponent(0.48), radius: 2)
        } else if quick && panelHeight > box.height {
            let scale = box.height / panelHeight
            fill(
                .init(x: box.maxX - 3, y: box.minY + panelOffset * scale, width: 3, height: box.height * scale),
                .white.withAlphaComponent(0.42), radius: 2)
        }
        if let marquee, !marquee.isEmpty {
            fill(marquee, DesktopPalette.selection, radius: 3)
            DesktopPalette.edge.setStroke()
            NSBezierPath(rect: marquee).stroke()
        }
        if let insertion { fill(insertion, .systemMint, radius: 2) }
        if let folderTarget {
            NSColor.systemOrange.setStroke()
            let path = NSBezierPath(roundedRect: folderTarget, xRadius: 7, yRadius: 7)
            path.lineWidth = 3
            path.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        if let targetText {
            let rect = CGRect(x: box.midX - 160, y: box.maxY - 46, width: 320, height: 36)
            fill(rect, .black.withAlphaComponent(0.86), radius: 14)
            text(targetText, rect.insetBy(dx: 14, dy: 9), size: 14)
        }
    }
}

@MainActor
enum DesktopPalette {
    static func color(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255,
            alpha: alpha)
    }
    static let mint = color(0x8EE6CC)
    static let ink = color(0x073F38)
    static let selection = color(0x658BA9, 0.43)
    static let edge = color(0xBEDCFF, 0.4)
    static func title(_ id: String, dark: Bool = false) -> NSColor {
        if dark {
            return switch id {
            case DesktopGroup.inbox: color(0x08476C)
            case DesktopGroup.disks: color(0x753900)
            case DesktopGroup.recent: color(0x005343)
            default: color(0x4D3275)
            }
        }
        return switch id {
        case DesktopGroup.inbox: color(0xA6D6FF)
        case DesktopGroup.disks: color(0xFFD095)
        case DesktopGroup.recent: mint
        default: color(0xD5BFFF)
        }
    }
}
