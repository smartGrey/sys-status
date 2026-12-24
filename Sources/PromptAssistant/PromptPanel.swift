import SwiftUI

struct PromptManualBadge: View {
    var label = "仅手动使用"
    var body: some View {
        Image(systemName: "eye.slash")
            .font(.caption2).foregroundStyle(.secondary).fixedSize()
            .help(label).accessibilityLabel(label)
    }
}

struct PromptReferenceWarning: View {
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
        }.font(.callout)
    }
}

struct PromptPanel: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var browser: PromptBrowser
    @State private var tags = false
    @StateObject private var dragScroll = BoardScroll()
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
                    let results = browser.results(owner)
                    library(width: width, results: results).frame(width: width)
                    Divider()
                    // Keep the native editors and scroll views mounted at their original sizes.
                    HStack(spacing: 0) {
                        PromptInspector(owner: owner)
                            .frame(width: max(142, min(178, geo.size.width * 0.16)))
                            .background(.background.opacity(0.32))
                        Divider()
                        PromptDraft(owner: owner)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.background.opacity(0.86))
                    }
                    .opacity(browser.showsRelations ? 0 : 1)
                    .disabled(browser.showsRelations)
                    .allowsHitTesting(!browser.showsRelations)
                    .accessibilityHidden(browser.showsRelations)
                    .overlay {
                        if browser.showsRelations {
                            PromptRelationPanel(owner: owner, browser: browser, index: owner.relations,
                                                matches: results.count == owner.library.entries.count ? nil : Set(results.map(\.id))) {
                                listFocused = true
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: owner.document.foldedFolders) {
            if let id = browser.active, !browser.rows(owner).contains(where: { $0.id == id }) { browser.clear() }
        }
        .onChange(of: owner.document.tags) { browser.filters.formIntersection(owner.document.tags.map(\.id)) }
        .onChange(of: browser.filters) {
            browser.requiringAll = browser.requiringAll.filter { id in
                owner.document.tags.filter { $0.group == id && browser.filters.contains($0.id) }.count > 1
            }
            browser.clear()
        }
        .onChange(of: listFocused) { browser.listFocused = listFocused }
        .onChange(of: browser.showsRelations) {
            if browser.showsRelations { listFocused = true }
        }
        .onChange(of: tags) { if tags { browser.dismiss() } }
        .onChange(of: owner.document.entries) {
            if let active = browser.active, !browser.rows(owner).contains(where: { $0.id == active }) { browser.clear() }
            else { browser.dismiss() }
        }
        .sheet(item: $owner.dialog, onDismiss: owner.dialogDismissed) { dialog in
            PromptDialog(owner: owner, dialog: dialog)
        }
        .allowsWindowActivationEvents()
    }

    private func library(width: CGFloat, results: [PromptEntry]) -> some View {
        let projection = browser.projection(owner, results: results)
        let rows = projection.compactMap(\.entry)
        return VStack(spacing: 7) {
            HStack {
                Button { tags.toggle() } label: {
                    Label(width < 240 ? "标签" : "标签筛选", systemImage: "tag")
                }.buttonStyle(.borderless).popover(isPresented: $tags, arrowEdge: .bottom) {
                    VStack {
                        ScrollView {
                            PromptTagPicker(document: owner.document, selected: $browser.filters, requiringAll: $browser.requiringAll)
                        }.frame(maxHeight: 320)
                    }.frame(width: 296).padding(14)
                }
                Button { owner.present(.folder(.init(), remove: false)) } label: {
                    Image(systemName: "folder.badge.plus").frame(width: 22, height: 22).contentShape(Rectangle())
                }.buttonStyle(.borderless).help("新建提示词分组").accessibilityLabel("新建提示词分组")
                Spacer(minLength: 2)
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
                        if projection.isEmpty {
                            Text(browser.filters.isEmpty && browser.query.isEmpty && browser.statistic == nil ? "暂无提示词" : "没有匹配项")
                                .foregroundStyle(.secondary).padding(.top, 10).padding(.horizontal, 9)
                        }
                        ForEach(projection) { part in
                            switch part {
                            case .heading(let folder, let count, let folded):
                                PromptFolderHeading(owner: owner, folder: folder, count: count, folded: folded)
                                    .modifier(PromptListMove(owner: owner, part: part))
                            case .item(let entry, let outside):
                                VStack(alignment: .leading, spacing: 0) {
                                    if outside {
                                        Text("筛选外").font(.caption).foregroundStyle(.secondary)
                                            .padding(.horizontal, 9).padding(.vertical, 3)
                                    }
                                    row(entry, width: width)
                                    if entry.id != rows.last?.id { PromptRowDivider() }
                                }.modifier(PromptListMove(owner: owner, part: part)).id(entry.id)
                            }
                        }
                    }
                    .background(BoardSurface(scroll: dragScroll))
                }
                .onChange(of: browser.dragging) {
                    if browser.dragging == nil { dragScroll.stop() }
                    else { dragScroll.start { _ in } }
                }
                .onDisappear { dragScroll.stop() }
                .onChange(of: browser.reveal) {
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
        let showsActions = browser.previewTarget == item.id
        let buttonSize: CGFloat = 24
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(owner.copied == item.id ? "已复制 ✓" : item.title).fontWeight(.semibold).lineLimit(1)
                if !item.allowsAIReference { PromptManualBadge() }
                if !item.sources.isEmpty { Image(systemName: "link").font(.caption2).foregroundStyle(.secondary) }
            }
            .frame(height: 18)
            .padding(.trailing, showsActions ? 2 * buttonSize + 2 : 0)
            if !preview.isEmpty {
                PromptSummaryText(text: preview, width: width - 18).equatable()
            }
            if !browser.browsingFolders, owner.document.folders?.isEmpty == false,
               let folder = owner.document.sections.first(where: { $0.assignment == item.folderID }) {
                Label(folder.name, systemImage: "folder").font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
        .background(PromptRowAnchor(id: item.id, table: browser.anchors))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { owner.present(.editor(item)) }
        .simultaneousGesture(TapGesture().onEnded {
            listFocused = true
            browser.select(item.id, owner)
        })
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { browser.select(item.id, owner) }
        .overlay(alignment: .topTrailing) {
            if showsActions {
                HStack(spacing: 0) {
                    Button { browser.take(item, owner) } label: {
                        Image(systemName: "doc.on.doc").frame(width: buttonSize, height: buttonSize).contentShape(Rectangle())
                    }.help("复制")
                    Menu { actions(item) } label: {
                        Image(systemName: "ellipsis").frame(width: buttonSize, height: buttonSize)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("更多")
                }.buttonStyle(.borderless).padding(.top, 3).padding(.trailing, 7)
            }
        }
        .onHover { browser.hovering(item.id, over: $0, owner: owner) }
        .onAppear { browser.reanchor(item.id, owner: owner) }
        .contextMenu { actions(item) }
    }

    @ViewBuilder private func actions(_ item: PromptEntry) -> some View {
        Button("编辑") { owner.present(.editor(item)) }
        if owner.document.folders?.isEmpty == false {
            Menu("移动到分组") {
                ForEach(owner.document.sections) { folder in
                    Button(folder.name) { owner.document.moveEntry(item.id, to: folder) }
                        .disabled(item.folderID == folder.assignment)
                }
            }
        }
        Button("复制为副本") {
            var other = item
            other.id = UUID(); other.title += " · 副本"
            owner.document.save(other)
        }
        Button("删除…", role: .destructive) { owner.requestRemoval(item.id) }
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
            case .folder(let folder, let remove): PromptFolderDialog(owner: owner, folder: folder, remove: remove)
            case .usage: PromptUsagePanel(owner: owner, store: owner.usage)
            case .memory: PromptMemoryPanel(owner: owner, agent: owner.agent)
            case .editor(let entry):
                PromptEditor(owner: owner, entry: entry)
                    .frame(width: 560, height: 500)
            case .reviewRemoval(let plan):
                PromptRemovalDialog(owner: owner, plan: plan, review: true)
            case .confirmRemoval(let plan):
                PromptRemovalDialog(owner: owner, plan: plan, review: false)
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
