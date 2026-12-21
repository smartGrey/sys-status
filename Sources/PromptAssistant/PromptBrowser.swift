import SwiftUI

@MainActor
final class PromptBrowser: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { clear() } } }
    @Published var filters = Set<UUID>()
    @Published var requiringAll = Set<UUID>()
    @Published private(set) var active: UUID?
    @Published private(set) var hover: UUID?
    @Published var single: UUID?
    @Published var temporary: [String: String] = [:]
    var listFocused = false
    var searchFocused = false
    let anchors = NSMapTable<NSUUID, NSView>.strongToWeakObjects()
    private var panel: HoverPanel?
    private var waiting: Task<Void, Never>?
    private(set) var shown: UUID?
    private var hiddenSelection = false

    func rows(_ owner: PromptController) -> [PromptEntry] {
        owner.matches(query, filter: filters, requiringAll: requiringAll)
    }

    func move(_ delta: Int, _ owner: PromptController) {
        let entries = rows(owner)
        guard !entries.isEmpty else { return }
        let current = entries.firstIndex { $0.id == active } ?? (delta == 1 ? -1 : entries.count)
        select(entries[max(0, min(entries.count - 1, current + delta))].id, owner)
    }

    func select(_ id: UUID, _ owner: PromptController) {
        hover = nil
        active = id
        hiddenSelection = false
        schedule(id, owner, delay: 0)
    }

    func hovering(_ id: UUID, over: Bool, owner: PromptController) {
        guard owner.dialog == nil else { return }
        if over {
            guard hover != id else { return }
            hover = id
            let delay = DesktopHoverSettings().milliseconds(continuing: shown != nil && shown != active)
            schedule(id, owner, delay: id == active ? 0 : delay)
        } else if hover == id {
            hover = nil
            schedule(hiddenSelection ? nil : active, owner, delay: 150)
        }
    }

    func reanchor(_ id: UUID, owner: PromptController) {
        guard id == active, !hiddenSelection, hover == nil, owner.dialog == nil else { return }
        schedule(id, owner, delay: 0)
    }

    private func schedule(_ id: UUID?, _ owner: PromptController, delay: Int) {
        waiting?.cancel()
        waiting = Task { [weak self, weak owner] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            else { await Task.yield() }
            guard !Task.isCancelled, let self, let owner else { return }
            guard let id, owner.dialog == nil, let item = owner.library.entries[id],
                  let view = anchors.object(forKey: id as NSUUID), let window = view.window,
                  window.isVisible, !view.visibleRect.isEmpty, let screen = window.screen else {
                hide(animated: true)
                return
            }
            let anchor = window.convertToScreen(view.convert(view.visibleRect, to: nil))
            let area = screen.visibleFrame.insetBy(dx: 10, dy: 10)
            let gap: CGFloat = 12
            let left = window.frame.minX - gap - area.minX
            let right = area.maxX - window.frame.maxX - gap
            let outside = max(left, right) >= 300
            let width = min(404, outside ? max(left, right) : max(260, area.maxX - anchor.maxX - gap))
            let labels = owner.document.tags.filter { item.tags.contains($0.id) }
            let card = PromptPreviewCard(title: item.title, text: owner.summary(item), tags: labels,
                                         width: width, height: area.height * 0.6)
            let panel = panel ?? HoverPanel()
            self.panel = panel
            let size = panel.prepare(NSHostingView(rootView: card))
            let x = outside ? (left >= right ? window.frame.minX - gap - size.width : window.frame.maxX + gap)
                : anchor.maxX + gap
            let origin = NSPoint(x: max(area.minX, min(x, area.maxX-size.width)),
                                 y: max(area.minY, min(anchor.maxY, area.maxY)-size.height))
            panel.present(NSRect(origin: origin, size: size), parent: window)
            shown = id
        }
    }

    private func hide(animated: Bool) {
        shown = nil
        panel?.dismiss(animated: animated)
    }

    func dismiss() {
        waiting?.cancel()
        hover = nil
        hiddenSelection = true
        hide(animated: false)
    }

    func clear() {
        dismiss()
        active = nil
        single = nil
    }

    func escape() -> Bool {
        if shown != nil || hover != nil || active != nil && !hiddenSelection {
            dismiss()
            return true
        }
        if active != nil { clear(); return true }
        return false
    }

    func take(_ item: PromptEntry, _ owner: PromptController) {
        dismiss()
        let blocks = [PromptBlock(text: owner.text(of: item))]
        if PromptField.unique(in: blocks).isEmpty { owner.copy(blocks, values: [:], id: item.id) }
        else { single = item.id; temporary = [:] }
    }

    func insert(_ item: PromptEntry, _ owner: PromptController) {
        dismiss()
        owner.insert(item)
    }
}

struct PromptRowAnchor: NSViewRepresentable {
    let id: UUID
    let browser: PromptBrowser
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ nsView: NSView, context: Context) {
        if browser.anchors.object(forKey: id as NSUUID) !== nsView {
            browser.anchors.setObject(nsView, forKey: id as NSUUID)
        }
    }
}

private struct PromptPreviewCard: View {
    let title: String
    let text: String
    let tags: [PromptTag]
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title).font(.headline).lineLimit(2)
            if !tags.isEmpty {
                HStack(spacing: 5) {
                    ForEach(tags.prefix(3)) { tag in PromptBadge(tag: tag) }
                    if tags.count > 3 { Text("+\(tags.count-3)").foregroundStyle(.secondary) }
                }
            }
            Divider()
            Text(text).lineSpacing(5).lineLimit(max(2, min(18, Int((height - 110) / 22))))
        }.padding(18).frame(width: width, alignment: .leading)
    }
}

extension PromptController {
    func summary(_ item: PromptEntry) -> String {
        let text = document.plainText(text(of: item))
        let blocks = [PromptBlock(text: text)]
        let fields = PromptField.unique(in: blocks)
        if fields.isEmpty { return text }
        return PromptField.render(blocks, values: Dictionary(uniqueKeysWithValues: fields.map { ($0.name, "〔" + $0.name + "〕") }))
    }
}

struct PromptHeader: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var browser: PromptBrowser
    @FocusState private var searchFocus: Bool

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索提示词或标签", text: $browser.query)
                    .textFieldStyle(.plain).focused($searchFocus)
                    .onSubmit {
                        if let entry = selected { browser.take(entry, owner) }
                    }
                    .onChange(of: searchFocus) { browser.searchFocused = searchFocus }
                if !browser.query.isEmpty {
                    Button { browser.query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 8).frame(minWidth: 148, idealWidth: 190, maxWidth: 190).frame(height: 27)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
            Button { owner.present(.editor(.init())) } label: { Label("新建提示词", systemImage: "plus") }.fixedSize()
            Divider().frame(height: 15)
            Button { owner.present(.tags) } label: { Label("管理标签", systemImage: "tag") }.fixedSize()
        }
        .buttonStyle(.borderless)
        .onChange(of: owner.focusSearch) { searchFocus = true }
        .allowsWindowActivationEvents()
    }

    private var selected: PromptEntry? {
        let rows = browser.rows(owner)
        return rows.first { $0.id == browser.active } ?? rows.first
    }
}
