import SwiftUI

struct PromptPanel: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var browser: PromptBrowser
    @State private var tags = false
    @State private var deleting: UUID?
    @FocusState private var listFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if let issue = owner.issue {
                HStack {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    Text(issue).lineLimit(3)
                    Spacer()
                    Button("知道了") { owner.issue = nil }
                }.padding(9)
            }
            GeometryReader { geo in
                HStack(spacing: 0) {
                    let width = max(205, min(280, geo.size.width * 0.24))
                    library(width: width).frame(width: width)
                    Divider()
                    PromptInspector(owner: owner)
                        .frame(width: max(142, min(178, geo.size.width * 0.16)))
                        .background(.background.opacity(0.32))
                    Divider()
                    PromptDraft(owner: owner)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background.opacity(0.86))
                }
            }
        }
        .onChange(of: owner.document.tags) { browser.filters.formIntersection(owner.document.tags.map(\.id)) }
        .onChange(of: browser.filters) {
            browser.requiringAll = browser.requiringAll.filter { id in
                owner.document.tags.filter { $0.group == id && browser.filters.contains($0.id) }.count > 1
            }
            browser.clear()
        }
        .onChange(of: listFocused) { browser.listFocused = listFocused }
        .onChange(of: tags) { if tags { browser.dismiss() } }
        .onChange(of: owner.document.entries) {
            if let active = browser.active, !browser.rows(owner).contains(where: { $0.id == active }) { browser.clear() }
            else { browser.dismiss() }
        }
        .sheet(item: $owner.dialog) { dialog in
            PromptDialog(owner: owner, dialog: dialog)
        }
        .allowsWindowActivationEvents()
    }

    private func library(width: CGFloat) -> some View {
        let rows = browser.rows(owner)
        return VStack(spacing: 7) {
            HStack {
                Button { tags.toggle() } label: {
                    Label("标签筛选", systemImage: "tag")
                }.buttonStyle(.borderless).popover(isPresented: $tags, arrowEdge: .bottom) {
                    VStack {
                        ScrollView {
                            PromptTagPicker(document: owner.document, selected: $browser.filters, requiringAll: $browser.requiringAll)
                        }.frame(maxHeight: 320)
                    }.frame(width: 296).padding(14)
                }
                Spacer()
                Picker("排序", selection: $owner.document.sort) {
                    ForEach(PromptSort.allCases, id: \.self) { sort in Text(sort.rawValue).tag(sort) }
                }.labelsHidden().fixedSize()
            }.controlSize(.small).padding(.horizontal, 9)
            if !browser.filters.isEmpty {
                PromptWrap {
                    ForEach(owner.document.tags.filter { browser.filters.contains($0.id) }) { tag in
                        Button { browser.filters.remove(tag.id) } label: { PromptBadge(tag: tag, removable: true) }.buttonStyle(.plain)
                    }
                    Button("清空") { browser.filters.removeAll() }.buttonStyle(.link)
                }.controlSize(.small).padding(.horizontal, 9)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if rows.isEmpty {
                            Text(browser.filters.isEmpty && browser.query.isEmpty ? "暂无提示词" : "没有匹配项")
                                .foregroundStyle(.secondary).padding(.top, 10).padding(.horizontal, 9)
                        }
                        ForEach(rows) { entry in
                            VStack(alignment: .leading, spacing: 0) {
                                row(entry, width: width)
                                if entry.id != rows.last?.id { PromptRowDivider() }
                            }.id(entry.id)
                        }
                    }
                }
                .onChange(of: browser.active) {
                    if let active = browser.active { proxy.scrollTo(active) }
                }
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in
                    if let active = browser.active { browser.reanchor(active, owner: owner) }
                }
                .focusable().focusEffectDisabled().focused($listFocused)
                .onKeyPress(.return) {
                    guard let item = rows.first(where: { $0.id == browser.active }) else { return .ignored }
                    owner.present(.editor(item))
                    return .handled
                }
            }
        }.padding(.top, 10)
    }

    @ViewBuilder private func row(_ item: PromptEntry, width: CGFloat) -> some View {
        let preview = owner.summary(item).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let labels = owner.document.tags.filter { item.tags.contains($0.id) }
        let selected = browser.active == item.id
        let hovering = browser.hover == item.id
        let buttonSize: CGFloat = 24
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(owner.copied == item.id ? "已复制 ✓" : item.title).fontWeight(.semibold).lineLimit(1)
                if !item.sources.isEmpty { Image(systemName: "link").font(.caption2).foregroundStyle(.secondary) }
            }
            .frame(height: 18)
            .padding(.trailing, hovering ? 3 * buttonSize + 2 : 0)
            if !preview.isEmpty {
                PromptSummaryText(text: preview, width: width - 18).equatable()
            }
            if !labels.isEmpty {
                HStack(spacing: 5) {
                    ForEach(labels.prefix(3)) { tag in PromptBadge(tag: tag) }
                    if labels.count > 3 { Text("+\(labels.count - 3)").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 6)
        .background(selected ? Color.accentColor.opacity(0.16) : hovering ? Color.secondary.opacity(0.10) : .clear)
        .background(PromptRowAnchor(id: item.id, browser: browser))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { owner.present(.editor(item)) }
        .simultaneousGesture(TapGesture().onEnded {
            listFocused = true
            browser.select(item.id, owner)
        })
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { browser.select(item.id, owner) }
        .overlay(alignment: .topTrailing) {
            if hovering {
                HStack(spacing: 0) {
                    Menu { actions(item) } label: { Image(systemName: "ellipsis").frame(width: buttonSize, height: buttonSize) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("更多")
                    Button { browser.take(item, owner) } label: {
                        Image(systemName: "doc.on.doc").frame(width: buttonSize, height: buttonSize).contentShape(Rectangle())
                    }.help("复制")
                    Button { browser.insert(item, owner) } label: {
                        Image(systemName: "plus").frame(width: buttonSize, height: buttonSize).contentShape(Rectangle())
                    }.help("加入草稿")
                }.buttonStyle(.borderless).padding(.top, 3).padding(.trailing, 7)
            }
        }
        .onHover { browser.hovering(item.id, over: $0, owner: owner) }
        .onAppear { browser.reanchor(item.id, owner: owner) }
        .contextMenu { actions(item) }
        if deleting == item.id {
            let links = owner.document.references(item.id).map(\.title)
            VStack(alignment: .leading, spacing: 6) {
                Text(links.isEmpty ? "删除「\(item.title)」？" : "删除后，以下提示词中的引用将转换为普通正文。\n" + links.joined(separator: "、"))
                HStack {
                    Button("取消") { deleting = nil }
                    Button("确认删除", role: .destructive) { owner.document.remove(item); deleting = nil }
                }
            }.padding(9)
        }
        if browser.single == item.id {
            let blocks = [PromptBlock(text: owner.text(of: item))]
            let fields = PromptField.unique(in: blocks)
            VStack(alignment: .leading) {
                ForEach(fields) { f in
                    Text(f.name).font(.caption)
                    PromptInput(field: f, values: $browser.temporary)
                }
                HStack {
                    Button("取消") { browser.single = nil }
                    Button("复制") { owner.copy(blocks, values: browser.temporary, id: item.id); browser.single = nil }
                        .disabled(fields.contains { (browser.temporary[$0.name] ?? $0.fallback).promptTrimmed.isEmpty })
                }
            }.padding(9)
        }
    }

    @ViewBuilder private func actions(_ item: PromptEntry) -> some View {
        Button("编辑") { owner.present(.editor(item)) }
        Button("复制为副本") {
            var other = item
            other.id = UUID(); other.title += " · 副本"
            owner.document.save(other)
        }
        Button("删除", role: .destructive) { browser.dismiss(); deleting = item.id }
    }

}

extension PromptController {
    func details(_ item: PromptEntry) -> String {
        "创建于　" + item.created.formatted() + "\n更新于　" + (library.dates[item.id] ?? item.updated).formatted()
    }
}

struct PromptDialog: View {
    @ObservedObject var owner: PromptController
    let dialog: PromptController.Dialog

    var body: some View {
        VStack(spacing: 0) {
            switch dialog {
            case .settings: PromptSettings(owner: owner)
            case .usage: PromptUsagePanel(owner: owner, store: owner.usage)
            case .memory: PromptMemoryPanel(owner: owner, agent: owner.agent)
            case .editor(let entry):
                PromptEditor(owner: owner, entry: entry)
                    .frame(width: 560, height: 500)
            case .tags:
                VStack {
                    HStack {
                        Text("管理标签").font(.headline)
                        Spacer()
                        Button("完成") { owner.dialog = nil }.keyboardShortcut(.defaultAction)
                    }
                    Divider()
                    PromptTagManager(owner: owner)
                }.padding(18).frame(width: 550, height: 405)
            }
        }
    }
}
