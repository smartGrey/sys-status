import SwiftUI
import UniformTypeIdentifiers

// Prompt folders and tag groups have different membership rules.
struct PromptFolder: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name = ""
    static let unfiled = Self(id: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!, name: "未分组")
    var assignment: UUID? { id == Self.unfiled.id ? nil : id }
}

extension PromptDocument {
    var sections: [PromptFolder] { (folders ?? []) + [.unfiled] }

    var validFolders: Bool {
        let ids = Set(sections.map(\.id))
        let order = manualOrder ?? []
        return ids.count == sections.count && folderNamesValid &&
            entries.allSatisfy { entry in entry.folderID.map { ids.contains($0) && $0 != PromptFolder.unfiled.id } ?? true } &&
            Set(order).count == order.count && Set(order).isSubset(of: Set(entries.map(\.id)))
    }

    private var folderNamesValid: Bool {
        let names = sections.map { PromptIndex.normalize($0.name.promptTrimmed) }
        return !names.contains("") && names.count == Set(names).count
    }

    var orderedIDs: [UUID] {
        let order = manualOrder ?? []
        let seen = Set(order)
        return order + entries.lazy.map(\.id).filter { !seen.contains($0) }
    }

    var manualPositions: [UUID: Int] {
        Dictionary(uniqueKeysWithValues: orderedIDs.enumerated().map { ($1, $0) })
    }

    mutating func setFolded(_ folded: Bool, _ id: UUID) {
        var set = foldedFolders ?? []
        if folded { set.insert(id) } else { set.remove(id) }
        foldedFolders = set
    }

    mutating func saveFolder(_ folder: PromptFolder) -> Bool {
        let name = folder.name.promptTrimmed
        guard folder.assignment != nil, !name.isEmpty, !sections.contains(where: {
            $0.id != folder.id && PromptIndex.normalize($0.name) == PromptIndex.normalize(name)
        }) else { return false }
        var list = folders ?? []
        if let index = list.firstIndex(where: { $0.id == folder.id }) { list[index].name = name }
        else { list.append(PromptFolder(id: folder.id, name: name)) }
        folders = list
        return true
    }

    mutating func removeFolder(_ id: UUID) {
        guard folders?.contains(where: { $0.id == id }) == true else { return }
        for i in entries.indices where entries[i].folderID == id { entries[i].folderID = nil }
        folders?.removeAll { $0.id == id }
        foldedFolders?.remove(id)
        foldedFolders?.remove(PromptFolder.unfiled.id)
    }

    mutating func moveFolder(_ id: UUID, to target: UUID, after: Bool) {
        guard var list = folders, let i = list.firstIndex(where: { $0.id == id }),
              let j = sections.firstIndex(where: { $0.id == target }) else { return }
        list.move(fromOffsets: [i], toOffset: min(list.count, j + (after ? 1 : 0)))
        folders = list
    }

    mutating func moveEntry(_ id: UUID, to folder: PromptFolder, beside target: UUID? = nil, after: Bool = false) {
        guard sections.contains(where: { $0.id == folder.id }),
              let i = entries.firstIndex(where: { $0.id == id }), target != id else { return }
        var order = orderedIDs.filter { $0 != id }
        if let target {
            guard sort == .manual, let j = order.firstIndex(of: target),
                  entries.contains(where: { $0.id == target && $0.folderID == folder.assignment }) else { return }
            order.insert(id, at: j + (after ? 1 : 0))
        } else {
            guard entries[i].folderID != folder.assignment || sort == .manual else { return }
            order.append(id)
        }
        entries[i].folderID = folder.assignment
        manualOrder = order
        setFolded(false, folder.id)
    }
}

struct PromptFolderDialog: View {
    @ObservedObject var owner: PromptController
    let folder: PromptFolder
    let remove: Bool
    @State private var name = ""
    @State private var problem = ""
    @FocusState private var editing: Bool

    var body: some View {
        let exists = owner.document.folders?.contains { $0.id == folder.id } == true
        let count = owner.document.entries.filter { $0.folderID == folder.id }.count
        VStack(alignment: .leading, spacing: 16) {
            Text(remove ? "删除分组「\(folder.name)」？" : exists ? "重命名分组" : "新建分组")
                .font(.title3.weight(.semibold)).lineLimit(2)
            if remove {
                Text(count == 0 ? "此分组为空。" : "组内的 \(count) 条提示词将移到「未分组」，正文、标签和引用关系都会保留。")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                TextField("分组名称", text: $name).focused($editing)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { owner.dialog = nil }.keyboardShortcut(.cancelAction)
                if remove {
                    Button("删除分组", role: .destructive, action: commit).tint(.red).buttonStyle(.borderedProminent)
                } else {
                    Button("保存", action: commit).keyboardShortcut(.defaultAction).disabled(name.promptTrimmed.isEmpty)
                }
            }
        }.padding(22).frame(width: 388)
            .onAppear { name = folder.name; editing = !remove }
    }

    private func commit() {
        var doc = owner.document
        if remove { doc.removeFolder(folder.id) }
        else if !doc.saveFolder(.init(id: folder.id, name: name)) {
            problem = "请使用不同的分组名称。"
            return
        }
        do { try owner.commitDocument(doc); owner.dialog = nil }
        catch { problem = "保存分组失败，请重试。" }
    }
}

enum PromptListRow: Identifiable {
    case heading(PromptFolder, count: Int, folded: Bool)
    case item(PromptEntry, outside: Bool = false)

    var id: PromptLibraryDrag {
        switch self {
        case .heading(let folder, _, _): .folder(folder.id)
        case .item(let entry, _): .entry(entry.id)
        }
    }

    var entry: PromptEntry? {
        if case .item(let item, _) = self { return item }
        return nil
    }
}

struct PromptFolderHeading: View {
    @ObservedObject var owner: PromptController
    let folder: PromptFolder
    let count: Int
    let folded: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            Button { owner.document.setFolded(!folded, folder.id) } label: {
                HStack(spacing: 6) {
                    Image(systemName: folded ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .bold)).frame(width: 11)
                    Text(verbatim: folder.name).fontWeight(.semibold).lineLimit(1)
                    Spacer(minLength: 2)
                    Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                }.padding(.leading, 9).frame(height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Menu { actions } label: {
                Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .opacity(hovering ? 1 : 0).help("分组操作").accessibilityLabel("分组操作")
        }.padding(.trailing, 7).frame(height: 24).font(.system(size: 12))
            .foregroundStyle(Color(nsColor: PromptInk.adaptive(light: 0x13594F, dark: 0xB8EFE4)))
            .background(Color(nsColor: PromptInk.adaptive(light: 0xD4EBE6, dark: 0x304F4C)))
            .onHover { hovering = $0 }
            .contextMenu { actions }
    }

    @ViewBuilder private var actions: some View {
        Button("在组内新建提示词") {
            owner.document.setFolded(false, folder.id)
            owner.present(.editor(.init(folderID: folder.assignment)))
        }
        if let folders = owner.document.folders, let i = folders.firstIndex(of: folder) {
            Button("重命名…") { owner.present(.folder(folder, remove: false)) }
            Button("上移") { if i > 0 { owner.document.moveFolder(folder.id, to: folders[i-1].id, after: false) } }.disabled(i == 0)
            Button("下移") {
                if i+1 < folders.count { owner.document.moveFolder(folder.id, to: folders[i+1].id, after: true) }
            }.disabled(i+1 == folders.count)
        }
        Divider()
        Button("全部展开") { owner.document.foldedFolders = [] }
        Button("全部折叠") { owner.document.foldedFolders = Set(owner.document.sections.map(\.id)) }
        if folder.assignment != nil {
            Divider()
            Button("删除分组…", role: .destructive) { owner.present(.folder(folder, remove: true)) }
        }
    }
}

enum PromptLibraryDrag: Codable, Hashable, Transferable {
    case folder(UUID), entry(UUID)
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "app.netrate.prompt-list-move"))
            .visibility(.ownProcess)
    }
}

struct PromptListMove: ViewModifier {
    let owner: PromptController
    let part: PromptListRow
    @State private var placement: Placement?
    @State private var height: CGFloat = 0
    enum Placement { case before, after, inside }

    private var browser: PromptBrowser { owner.browser }

    private func destination(_ source: PromptLibraryDrag?, at point: CGPoint) -> Placement? {
        guard let source, source != part.id else { return nil }
        switch (source, part) {
        case (.entry, .heading): return .inside
        case (.folder, .heading(let folder, _, _)) where folder.assignment == nil: return .before
        case (.folder, .heading): break
        case (.entry, .item(_, false)) where owner.document.sort == .manual: break
        default: return nil
        }
        return point.y > height / 2 ? .after : .before
    }

    @ViewBuilder func body(content: Content) -> some View {
        let enabled = browser.browsingFolders && browser.filters.isEmpty && browser.statistic == nil
        if enabled {
            Group {
                if part.id == .folder(PromptFolder.unfiled.id) { content }
                else {
                    content.draggable(part.id)
                        .onDragSessionUpdated { session in
                            switch session.phase {
                            case .initial, .active:
                                if browser.dragging != part.id { browser.dismiss(); browser.dragging = part.id }
                            default: browser.dragging = nil; browser.openedDuringDrag = nil
                            }
                        }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .overlay(alignment: placement == .after ? .bottom : .top) {
                if let placement {
                    Rectangle().fill(Color.accentColor.opacity(placement == .inside ? 0.2 : 0.95))
                        .frame(height: placement == .inside ? height : 2).allowsHitTesting(false)
                }
            }
            .dropDestination(for: PromptLibraryDrag.self,
                             isEnabled: part.entry == nil || owner.document.sort == .manual) { payload, session in
                placement = nil
                guard let source = payload.first, let edge = destination(source, at: session.location) else { return }
                switch (source, part) {
                case (.entry(let id), .heading(let folder, _, _)):
                    owner.document.moveEntry(id, to: folder)
                case (.folder(let id), .heading(let folder, _, _)):
                    owner.document.moveFolder(id, to: folder.id, after: edge == .after)
                case (.entry(let id), .item(let entry, _)):
                    if let folder = owner.document.sections.first(where: { $0.assignment == entry.folderID }) {
                        owner.document.moveEntry(id, to: folder, beside: entry.id, after: edge == .after)
                    }
                default: break
                }
            }
            .onDropSessionUpdated { session in
                switch session.phase {
                case .active, .entering: placement = destination(browser.dragging, at: session.location)
                default: placement = nil
                }
            }
            .task(id: placement) {
                guard placement == .inside, case .heading(let folder, _, true) = part else { return }
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled, browser.dragging != nil { browser.openedDuringDrag = folder.id }
            }
        } else { content }
    }
}
