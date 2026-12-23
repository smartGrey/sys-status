import SwiftUI

struct PromptRelationPanel: View {
    let owner: PromptController
    @ObservedObject var browser: PromptBrowser
    let index: PromptRelations
    let matches: Set<UUID>?
    let focusList: () -> Void
    @State private var expanded = false

    private enum Section { case independent, top }

    var body: some View {
        VStack(spacing: 0) {
            statistics
            Divider()
            if owner.library.entries.isEmpty {
                VStack(spacing: 12) {
                    Text("暂无提示词").foregroundStyle(.secondary)
                    Button { owner.present(.editor(.init())) } label: { Label("新建提示词", systemImage: "plus") }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geo in content(size: geo.size) }
            }
        }
        .background(.background.opacity(0.86))
    }

    private func content(size: CGSize) -> some View {
        let width = max(1, size.width - 40)
        let path = (browser.hover ?? browser.active).map(index.trace)
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id(Section.top)
                    ForEach(index.groups) { group in
                        component(group, width: width, path: path)
                        if group.id != index.groups.last?.id || !index.independent.isEmpty {
                            Divider().frame(width: width).opacity(0.55)
                        }
                    }
                    if !index.independent.isEmpty {
                        independent(width: width, path: path)
                            .padding(.vertical, 16).id(Section.independent)
                    }
                }
                .padding(.horizontal, 20)
                .frame(minWidth: size.width, minHeight: size.height, alignment: .topLeading)
                .background {
                    Color.clear.contentShape(Rectangle()).onTapGesture { browser.clear() }
                }
            }
            .onChange(of: browser.statistic) {
                if browser.statistic == .independent {
                    expanded = true
                    proxy.scrollTo(Section.independent, anchor: .topLeading)
                } else if browser.statistic == .linked {
                    proxy.scrollTo(Section.top, anchor: .topLeading)
                }
            }
            .onChange(of: browser.reveal, initial: true) {
                if !expanded, let active = browser.active, index.members[.independent]?.contains(active) == true,
                   chipRows(width: width).dropFirst(2).joined().contains(where: { $0.item.id == active }) {
                    expanded = true
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in
                if let active = browser.active { browser.reanchor(active, owner: owner) }
            }
        }
    }

    @ViewBuilder private func component(_ group: PromptRelationGroup, width: CGFloat, path: PromptRelations.Trace?) -> some View {
        let layout = group.layout(width: width)
        if layout.size.width > width {
            ScrollView(.horizontal) {
                diagram(group, layout: layout, path: path).padding(.vertical, 12)
            }
            .frame(width: width)
            .padding(.vertical, 12)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, _ in
                if let active = browser.active { browser.reanchor(active, owner: owner) }
            }
        } else {
            diagram(group, layout: layout, path: path).padding(.vertical, 24)
        }
    }

    private var statistics: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("共 \(owner.library.entries.count) 条").font(.headline).monospacedDigit()
                    .padding(.leading, 7).padding(.trailing, 6)
                statistic(.linked)
                statistic(.independent)
                Spacer()
                Button { browser.toggleRelations(owner) } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.buttonStyle(.borderless).help("关闭引用关系").accessibilityLabel("关闭引用关系")
            }
            HStack(spacing: 8) {
                statistic(.automatic)
                statistic(.manual)
                Divider().frame(height: 12)
                statistic(.untagged)
            }
        }.padding(.horizontal, 13).padding(.vertical, 10)
    }

    private func statistic(_ filter: PromptRelations.Filter) -> some View {
        Button {
            browser.filter(filter)
            focusList()
        } label: {
            HStack(spacing: 5) {
                Text(filter.rawValue)
                Text("\(index.members[filter]?.count ?? 0)").fontWeight(.semibold).monospacedDigit()
            }.fixedSize()
        }
        .buttonStyle(StatisticStyle(selected: browser.statistic == filter))
        .accessibilityAddTraits(browser.statistic == filter ? .isSelected : [])
    }

    private func diagram(_ group: PromptRelationGroup, layout: PromptRelationGroup.Layout,
                         path: PromptRelations.Trace?) -> some View {
        HStack(spacing: layout.gap) {
            ForEach(group.columns.indices, id: \.self) { level in
                VStack(spacing: layout.spacing) {
                    ForEach(group.columns[level], id: \.self) { slot in
                        if case .node(let id) = slot, let item = owner.library.entries[id] {
                            node(item, size: layout.nodeSize, chip: false, path: path)
                        } else {
                            Color.clear.frame(width: layout.nodeSize.width, height: layout.nodeSize.height)
                        }
                    }
                }
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .background {
            Canvas { context, _ in
                for link in group.links where path?.contains(link) != true {
                    draw(link, in: &context, layout: layout, highlighted: false, faded: path != nil)
                }
                if let path {
                    for link in group.links where path.contains(link) {
                        draw(link, in: &context, layout: layout, highlighted: true, faded: false)
                    }
                }
            }.allowsHitTesting(false)
        }
    }

    // A long link passes through empty lanes. Each segment keeps a horizontal
    // tangent at its endpoints, including at the arrow head.
    private func draw(_ link: PromptRelations.Link, in context: inout GraphicsContext,
                      layout: PromptRelationGroup.Layout, highlighted: Bool, faded: Bool) {
        guard let start = layout.nodes[link.from], let end = layout.nodes[link.to] else { return }
        let color = highlighted ? Color.accentColor : Color.secondary.opacity(faded ? 0.22 : 0.62)
        let stroke = StrokeStyle(lineWidth: highlighted ? 1.8 : 1.2, lineCap: .round, lineJoin: .round)
        let lanes = layout.lanes[link] ?? []
        var point = CGPoint(x: start.maxX + 1, y: start.midY)
        var path = Path()
        path.move(to: point)
        for box in lanes + [end] {
            let next = CGPoint(x: box.minX - 2, y: box.midY)
            let mid = (point.x + next.x) / 2
            path.addCurve(to: next, control1: CGPoint(x: mid, y: point.y), control2: CGPoint(x: mid, y: next.y))
            if box != end {
                point = CGPoint(x: box.maxX, y: box.midY)
                path.addLine(to: point)
            }
        }
        path.move(to: CGPoint(x: end.minX - 7, y: end.midY - 4))
        path.addLine(to: CGPoint(x: end.minX - 2, y: end.midY))
        path.addLine(to: CGPoint(x: end.minX - 7, y: end.midY + 4))
        context.stroke(path, with: .color(color), style: stroke)
        if let count = index.counts[link], count > 1 {
            let first = lanes.first ?? end
            let center = CGPoint(x: (start.maxX + first.minX) / 2, y: (start.midY + first.midY) / 2)
            let text = Text("×\(count)").font(.system(size: 11, weight: .medium)).foregroundColor(highlighted ? .accentColor : .secondary)
            let size = context.resolve(text).measure(in: CGSize(width: 90, height: 18))
            let rect = CGRect(x: center.x - size.width / 2 - 3, y: center.y - 8, width: size.width + 6, height: 16)
            context.fill(Path(roundedRect: rect, cornerRadius: 5), with: .color(Color(nsColor: .textBackgroundColor)))
            context.draw(text, at: center)
        }
    }

    // Plan the rows before laying them out, so collapsed chips cannot receive
    // pointer events or leave an invisible anchor for the floating preview.
    private func independent(width: CGFloat, path: PromptRelations.Trace?) -> some View {
        let rows = chipRows(width: width)
        let collapsible = !index.groups.isEmpty && rows.count > 2 && browser.statistic != .independent
        let visible = collapsible && !expanded ? 2 : rows.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("独立提示词").font(.subheadline.weight(.medium))
                Text("\(index.independent.count)").foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if collapsible {
                    Button {
                        if expanded, let active = browser.active,
                           rows.dropFirst(2).joined().contains(where: { $0.item.id == active }) { browser.clear() }
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text(expanded ? "收起" : "展开全部")
                            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                        }
                    }.buttonStyle(.borderless).font(.caption)
                }
            }
            ForEach(0..<visible, id: \.self) { row in
                HStack(spacing: 8) {
                    ForEach(rows[row], id: \.item.id) { chip in
                        node(chip.item, size: CGSize(width: chip.width, height: 28), chip: true, path: path)
                    }
                }
            }
        }.frame(width: width, alignment: .leading)
    }

    private func chipRows(width: CGFloat) -> [[(item: PromptEntry, width: CGFloat)]] {
        var rows: [[(PromptEntry, CGFloat)]] = [[]]
        var x: CGFloat = 0
        for id in index.independent {
            guard let item = owner.library.entries[id] else { continue }
            let label = (item.title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
            let w = min(width, 208, ceil(label) + (item.allowsAIReference ? 24 : 43))
            if x > 0 && x + w > width {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append((item, w))
            x += w + 8
        }
        return rows
    }

    private func node(_ item: PromptEntry, size: CGSize, chip: Bool, path: PromptRelations.Trace?) -> some View {
        let current = path?.focus == item.id
        let related = path?.contains(item.id) == true
        let hit = matches?.contains(item.id) == true
        let muted = path != nil ? !related : (matches != nil && !hit)
        let accent = Color.accentColor
        let shape = RoundedRectangle(cornerRadius: chip ? 7 : 10, style: .continuous)
        let fill = current ? accent.opacity(0.19) : related || hit ? accent.opacity(0.09) : Color.secondary.opacity(0.065)
        let border = current ? accent : related || hit ? accent.opacity(0.5) : Color.secondary.opacity(0.24)
        return HStack(spacing: 5) {
            Text(verbatim: item.title)
                .font(chip ? .system(size: 12) : .system(size: 13, weight: .medium))
                .lineLimit(chip ? 1 : 2).multilineTextAlignment(.center)
            if !item.allowsAIReference { PromptManualBadge() }
        }
        .padding(.horizontal, 9)
        .frame(width: size.width, height: size.height)
        .background(fill, in: shape)
        .overlay(shape.strokeBorder(border, lineWidth: current ? 1.6 : 0.8))
        .opacity(muted ? 0.52 : 1)
        .background(PromptRowAnchor(id: item.id, browser: browser, origin: .graph,
                                    reveal: browser.active == item.id ? browser.reveal : nil))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { owner.present(.editor(item)) }
        .simultaneousGesture(TapGesture().onEnded {
            focusList()
            browser.select(item.id, owner, from: .graph)
        })
        .onHover { browser.hovering(item.id, over: $0, owner: owner, from: .graph) }
        .onAppear { browser.reanchor(item.id, owner: owner) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(browser.active == item.id ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            focusList()
            browser.select(item.id, owner, from: .graph)
        }
        .id(item.id)
    }
}

private struct StatisticStyle: ButtonStyle {
    let selected: Bool
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(hover ? 1 : 0.78))
            .padding(.horizontal, 7).frame(height: 24)
            .background(selected ? Color.accentColor.opacity(0.14) :
                        Color.secondary.opacity(configuration.isPressed ? 0.18 : hover ? 0.1 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}
