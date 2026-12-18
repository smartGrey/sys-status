import SwiftUI

extension DesktopTagStyle {
    static let names = ["湖青", "杏橙", "藤紫", "天蓝", "玫粉", "草绿", "麦黄"]
    @MainActor private static let soft = [0x40C7BC, 0xF29956, 0xAF91F4, 0x639FF7, 0xF17B9D, 0x83C969, 0xE7C451]
        .map { DesktopPalette.color($0) }
    @MainActor private static let system: [NSColor] = [
        .systemTeal, .systemOrange, .systemPurple, .systemBlue, .systemPink, .systemGreen, .systemYellow,
    ]

    @MainActor func tint(_ index: Int) -> NSColor {
        let colors = palette == .system ? Self.system : Self.soft
        return colors.indices.contains(index) ? colors[index] : colors[0]
    }

    @MainActor func swatch(_ index: Int) -> NSImage {
        let color = tint(index)
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { frame in
            color.setFill()
            NSBezierPath(ovalIn: frame.insetBy(dx: 2, dy: 2)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

extension DesktopOrganization {
    func tagsForDisplay(_ item: String) -> [DesktopTag] {
        guard let assigned = labels[item], !assigned.isEmpty else { return [] }
        return tags.filter { assigned.contains($0.id) }
    }

    mutating func reorderTags(_ indices: IndexSet, to destination: Int) {
        tags.move(fromOffsets: indices, toOffset: destination)
    }

    mutating func renameTag(_ id: String, to value: String) -> Bool {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = tags.firstIndex(where: { $0.id == id }),
            !tags.contains(where: { $0.id != id && $0.name == name })
        else { return false }
        tags[i].name = name
        return true
    }
}

struct DesktopTagPreferences: View {
    @ObservedObject var owner: DesktopAssistantController

    private func option<T>(_ key: WritableKeyPath<DesktopTagStyle, T>) -> Binding<T> {
        Binding(get: { owner.settings.tagStyle[keyPath: key] }, set: { value in
            var next = owner.settings
            next.tagStyle[keyPath: key] = value
            if owner.persist(next) { owner.redraw() }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Text("助手标签").font(.headline)
                Picker("标签配色", selection: option(\.palette)) {
                    Text("系统色").tag(DesktopTagStyle.Palette.system)
                    Text("柔和色").tag(DesktopTagStyle.Palette.soft)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 144)
                Toggle("显示文件标签色点", isOn: option(\.showsDots)).toggleStyle(.switch).controlSize(.small)
                Spacer()
                Button("新建标签") { owner.editTag() }
            }
            if owner.organization.tags.isEmpty {
                Text("用标签跨组筛选项目，文件本身的访达标签保持不变。").font(.callout).foregroundStyle(.secondary)
                    .frame(height: 118, alignment: .topLeading)
            } else {
                List {
                    ForEach(owner.organization.tags) { tag in
                        DesktopTagRow(owner: owner, tag: tag)
                    }.onMove { indices, destination in
                        owner.change { $0.reorderTags(indices, to: destination) }
                    }
                }.listStyle(.plain).scrollContentBackground(.hidden).frame(height: 118)
            }
        }.disabled(owner.busy)
    }
}

private struct DesktopTagRow: View {
    @ObservedObject var owner: DesktopAssistantController
    let tag: DesktopTag
    @State private var choosing = false
    @State private var draft: String?
    @FocusState private var editing: Bool

    private func finish() {
        guard let value = draft else { return }
        draft = nil
        owner.change {
            if !$0.renameTag(tag.id, to: value) { owner.feedback("请输入未使用的标签名称") }
        }
    }

    private func circle(_ index: Int, size: CGFloat) -> some View {
        Circle().fill(Color(nsColor: owner.settings.tagStyle.tint(index)))
            .overlay(Circle().stroke(.primary.opacity(0.15), lineWidth: 0.7))
            .frame(width: size, height: size)
    }

    private var chooser: some View {
        HStack(spacing: 6) {
            ForEach(DesktopTagStyle.names.indices, id: \.self) { index in
                Button {
                    choosing = false
                    owner.change { state in
                        if let i = state.tags.firstIndex(where: { $0.id == tag.id }) {
                            state.tags[i].color = index
                        }
                    }
                } label: {
                    VStack(spacing: 7) {
                        circle(index, size: 23)
                            .overlay {
                                if tag.color == index {
                                    Image(systemName: "checkmark").font(.body.bold()).foregroundStyle(.black.opacity(0.8))
                                }
                            }
                        Text(DesktopTagStyle.names[index]).font(.caption)
                    }.frame(width: 34).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityValue(tag.color == index ? "已选择" : "")
            }
        }.padding(14)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).help("拖动调整顺序")
            Button { choosing = true } label: {
                circle(tag.color, size: 15).frame(width: 24, height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("选择颜色").popover(isPresented: $choosing) { chooser }
            TextField("标签名称", text: Binding(get: { draft ?? tag.name }, set: { draft = $0 }))
                .textFieldStyle(.plain).focused($editing)
                .onSubmit { finish(); editing = false }
                .onExitCommand { draft = nil; editing = false }
                .onChange(of: editing) { _, active in if !active { finish() } }
                .onChange(of: owner.preferencesTab) { _, _ in editing = false }
            Button("删除") {
                owner.change { state in
                    state.tags.removeAll { $0.id == tag.id }
                    for key in Array(state.labels.keys) { state.labels[key]?.removeAll { $0 == tag.id } }
                }
            }.buttonStyle(.borderless).foregroundStyle(.secondary)
        }.padding(.vertical, 2)
    }
}
