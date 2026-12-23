import SwiftUI

struct PromptWrap: Layout {
    var gap: CGFloat = 5
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? 320, .zero, subviews, place: false)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(bounds.width, bounds.origin, subviews, place: true)
    }
    private func arrange(_ width: CGFloat, _ origin: CGPoint, _ views: Subviews, place: Bool) -> CGSize {
        var x: CGFloat = 0, y: CGFloat = 0, h: CGFloat = 0
        for view in views {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += h + gap; h = 0 }
            if place { view.place(at: CGPoint(x: origin.x+x, y: origin.y+y), proposal: ProposedViewSize(size)) }
            h = max(h, size.height)
            x += size.width + gap
        }
        return CGSize(width: width, height: y + h)
    }
}

extension PromptTagColor {
    var tint: Color {
        switch self {
        case .teal: .teal
        case .orange: .orange
        case .purple: .purple
        case .blue: .blue
        case .pink: .pink
        case .green: .green
        case .yellow: .yellow
        }
    }
    var title: String {
        switch self {
        case .teal: "青色"
        case .orange: "橙色"
        case .purple: "紫色"
        case .blue: "蓝色"
        case .pink: "粉色"
        case .green: "绿色"
        case .yellow: "黄色"
        }
    }
}

struct PromptBadge: View {
    let tag: PromptTag
    var selected = false
    var removable = false
    private var tint: Color { tag.color?.tint ?? .secondary }
    var body: some View {
        HStack(spacing: 3) {
            if selected { Image(systemName: "checkmark").font(.caption2) }
            Text(tag.name).lineLimit(1)
            if removable { Image(systemName: "xmark").font(.system(size: 9)) }
        }.font(.system(size: 11.5, weight: .medium))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .foregroundStyle(tint.mix(with: .primary, by: 0.33))
            .background(tint.opacity(selected ? 0.23 : 0.13), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(tint.opacity(selected ? 0.65 : 0.12)))
    }
}

struct PromptColors: View {
    @Binding var selection: PromptTagColor?
    var body: some View {
        HStack(spacing: 7) {
            ForEach([nil] + PromptTagColor.allCases.map(Optional.some), id: \.self) { color in
                Button { selection = color } label: {
                    Circle().fill(color?.tint ?? .secondary).frame(width: 15, height: 15).padding(2)
                        .overlay(Circle().stroke(selection == color ? Color.primary : .clear, lineWidth: 1.2))
                }.buttonStyle(.plain).help(color?.title ?? "默认")
                    .accessibilityLabel(color?.title ?? "默认")
            }
        }
    }
}

struct PromptTagPicker: View {
    let document: PromptDocument
    @Binding var selected: Set<UUID>
    var requiringAll: Binding<Set<UUID>>? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(requiringAll == nil ? "选择标签" : "标签筛选").fontWeight(.semibold)
                Spacer()
                if !selected.isEmpty { Button("清空") { selected = [] }.buttonStyle(.link) }
            }
            if document.tags.isEmpty {
                Text("暂无标签").foregroundStyle(.secondary)
            }
            ForEach(document.groups) { category in
                let tags = document.orderedTags(category.id)
                if !tags.isEmpty {
                    HStack {
                        Text(category.name).foregroundStyle(.secondary)
                        Spacer()
                        if let requiringAll, tags.filter({ selected.contains($0.id) }).count > 1 {
                            Picker("同组条件", selection: Binding(get: { requiringAll.wrappedValue.contains(category.id) },
                                set: { all in
                                    if all { requiringAll.wrappedValue.insert(category.id) }
                                    else { requiringAll.wrappedValue.remove(category.id) }
                                })) {
                                Text("任意").tag(false)
                                Text("全部").tag(true)
                            }.labelsHidden().pickerStyle(.segmented).frame(width: 100)
                        }
                    }
                    PromptWrap {
                        ForEach(tags) { item in
                            let on = selected.contains(item.id)
                            Button {
                                if on { selected.remove(item.id) } else { selected.insert(item.id) }
                            } label: {
                                PromptBadge(tag: item, selected: on)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }.controlSize(.small)
    }
}

struct PromptTagManager: View {
    @ObservedObject var owner: PromptController
    @State private var active: UUID?
    @State private var editGroup: PromptGroup?
    @State private var tag: PromptTag?
    @State private var error = ""
    @State private var removing: PromptTag?
    private var groups: [PromptGroup] { owner.document.groups }
    private var category: PromptGroup? { groups.first { $0.id == active } ?? groups.first }

    var body: some View {
        HStack(spacing: 14) {
            VStack {
                List(groups, selection: Binding(get: { category?.id }, set: { active = $0; tag = nil; editGroup = nil; error = "" })) { g in
                    Text(g.name).lineLimit(1).tag(g.id)
                }
                Button("＋ 新建标签组") { editGroup = .init(name: ""); tag = nil; error = "" }
            }.frame(width: 160)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if let group = editGroup {
                    TextField("标签组名称", text: Binding(get: { editGroup?.name ?? "" }, set: { editGroup?.name = $0 }))
                    HStack {
                        Button("取消") { editGroup = nil; error = "" }
                        Button("保存标签组") { saveGroup(group) }
                    }
                } else if let group = category {
                    let tags = owner.document.orderedTags(group.id)
                    HStack {
                        Text(group.name).fontWeight(.medium).lineLimit(1)
                        Spacer()
                        Menu("标签组操作") {
                            Button("重命名") { editGroup = group; tag = nil }
                            Button("上移") { move(group, -1) }.disabled(groups.first == group)
                            Button("下移") { move(group, 1) }.disabled(groups.last == group)
                            Button("删除空标签组", role: .destructive) {
                                owner.document.groups.removeAll { $0.id == group.id }
                                tag = nil
                            }.disabled(!tags.isEmpty)
                        }.fixedSize()
                    }
                    ScrollView {
                        ForEach(tags) { t in
                            HStack {
                                PromptBadge(tag: t)
                                Spacer()
                                Text("\(owner.document.entries.filter { $0.tags.contains(t.id) }.count) 条").foregroundStyle(.secondary)
                                Button { owner.document.moveTag(t, by: -1) } label: { Image(systemName: "arrow.up") }
                                    .disabled(tags.first?.id == t.id).help("上移")
                                Button { owner.document.moveTag(t, by: 1) } label: { Image(systemName: "arrow.down") }
                                    .disabled(tags.last?.id == t.id).help("下移")
                                Button { tag = t; error = "" } label: { Image(systemName: "pencil") }
                                Button { removing = t } label: { Image(systemName: "trash") }
                            }.padding(.vertical, 4).buttonStyle(.borderless)
                        }
                    }
                    if let tag {
                        PromptColors(selection: Binding(get: { self.tag?.color }, set: { self.tag?.color = $0 }))
                        TextField("标签名称", text: Binding(get: { self.tag?.name ?? "" }, set: { self.tag?.name = $0 }))
                        HStack {
                            Picker("标签组", selection: Binding(get: { self.tag?.group ?? group.id }, set: { self.tag?.group = $0 })) {
                                ForEach(groups) { Text($0.name).tag($0.id) }
                            }
                            Button("取消") { self.tag = nil; error = "" }
                            Button("保存") { saveTag(tag) }
                        }
                    } else {
                        Button("＋ 添加标签") { tag = .init(group: group.id, name: ""); error = "" }
                    }
                } else { Text("请先新建一个标签组").foregroundStyle(.secondary) }
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
                Spacer(minLength: 0)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.textFieldStyle(.roundedBorder)
        .alert("删除标签「\(removing?.name ?? "")」？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                if let removing { owner.document.removeTag(removing.id); tag = nil }
            }
        } message: { Text("保留所有提示词。") }
    }

    private func move(_ group: PromptGroup, _ step: Int) {
        guard let i = groups.firstIndex(of: group), groups.indices.contains(i+step) else { return }
        owner.document.groups.swapAt(i, i+step)
    }

    private func saveGroup(_ value: PromptGroup) {
        var item = value
        item.name = item.name.promptTrimmed
        let rest = owner.document.groups.filter { $0.id != item.id }
        guard !item.name.isEmpty, !rest.contains(where: { $0.name.caseInsensitiveCompare(item.name) == .orderedSame })
        else { error = "请输入非空且唯一的标签组名称"; return }
        if let i = owner.document.groups.firstIndex(where: { $0.id == item.id }) { owner.document.groups[i] = item }
        else { owner.document.groups.append(item) }
        active = item.id; editGroup = nil; error = ""
    }

    private func saveTag(_ value: PromptTag) {
        var item = value
        item.name = item.name.promptTrimmed
        let rest = owner.document.tags.filter { $0.id != item.id }
        guard !item.name.isEmpty, !rest.contains(where: { $0.name.caseInsensitiveCompare(item.name) == .orderedSame })
        else { error = "请输入非空且唯一的标签名称"; return }
        if let index = owner.document.tags.firstIndex(where: { $0.id == item.id }) {
            let old = owner.document.tags[index]
            item.order = old.group == item.group ? old.order : nil
            owner.document.tags[index] = item
        } else { owner.document.tags.append(item) }
        active = item.group; tag = nil; error = ""
    }
}

// Edits here are private to the editor until the enclosing prompt is saved.
struct PromptEditorTags: View {
    let document: PromptDocument
    @Binding var selected: Set<UUID>
    @Binding var groups: [PromptGroup]
    @Binding var tags: [PromptTag]
    @State private var groupID: UUID?
    @State private var groupName = ""
    @State private var creatingGroup = false
    @State private var adding = false
    @State private var name = ""
    @State private var color: PromptTagColor?
    @Environment(\.dismiss) private var dismiss

    private var group: UUID? { groupID ?? document.groups.first?.id }
    private var validGroup: Bool {
        !groupName.promptTrimmed.isEmpty && !document.groups.contains { $0.name.caseInsensitiveCompare(groupName.promptTrimmed) == .orderedSame }
    }
    private var valid: Bool {
        !name.promptTrimmed.isEmpty && !document.tags.contains { $0.name.caseInsensitiveCompare(name.promptTrimmed) == .orderedSame }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView { PromptTagPicker(document: document, selected: $selected) }
                .frame(height: min(230, 75 + CGFloat(document.tags.count + document.groups.count) * 26))
            Divider()
            if adding || document.groups.isEmpty {
                if creatingGroup || document.groups.isEmpty {
                    HStack {
                        TextField("标签组名称", text: $groupName)
                        Button("新建标签组") {
                            let item = PromptGroup(name: groupName.promptTrimmed)
                            groups.append(item)
                            groupID = item.id
                            groupName = ""
                            creatingGroup = false
                            adding = true
                        }.disabled(!validGroup)
                    }
                } else {
                    HStack {
                        Picker("标签组", selection: Binding(get: { group }, set: { groupID = $0 })) {
                            ForEach(document.groups) { Text($0.name).tag(Optional($0.id)) }
                        }
                        Button("新建标签组") { creatingGroup = true }
                    }
                    TextField("标签名称", text: $name)
                    HStack {
                        PromptColors(selection: $color)
                        Spacer()
                        Button("添加") {
                            guard let group else { return }
                            let item = PromptTag(group: group, name: name.promptTrimmed, color: color)
                            tags.append(item)
                            selected.insert(item.id)
                            name = ""
                            color = nil
                            adding = false
                        }.disabled(!valid || group == nil)
                    }
                }
            }
            HStack {
                if !document.groups.isEmpty {
                    if adding { Button("取消") { adding = false; creatingGroup = false } }
                    else { Button("＋ 新建标签") { adding = true } }
                }
                Spacer()
                Button("完成") { dismiss() }
            }
        }.textFieldStyle(.roundedBorder).controlSize(.small).padding(15).frame(width: 324)
    }
}
