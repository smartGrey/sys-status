import SwiftUI

struct PromptEditor: View {
    @ObservedObject var owner: PromptController
    @State private var stack: [PromptLibraryEdit]

    init(owner: PromptController, entry: PromptEntry) {
        self.owner = owner
        _stack = State(initialValue: [PromptLibraryEdit(entry: entry, library: owner.library)])
    }

    var body: some View {
        if let edit = stack.last {
            PromptEditorPage(owner: owner, edit: edit, parents: Array(stack.dropLast()), enter: { source in
                guard let entry = owner.library.entries[source], !stack.contains(where: { $0.id == source }) else { return }
                edit.scroll = edit.view?.enclosingScrollView?.contentView.bounds.origin ?? .zero
                stack.append(PromptLibraryEdit(entry: entry, library: owner.library, ancestors: Set(stack.map(\.id))))
            }, close: {
                if stack.count == 1 { owner.dialog = nil }
                else {
                    stack.removeLast()
                    stack.last?.refresh(owner.library)
                }
            })
            .id(edit.id)
        }
    }
}

private struct PromptEditorPage: View {
    @ObservedObject var owner: PromptController
    @ObservedObject var edit: PromptLibraryEdit
    let parents: [PromptLibraryEdit]
    let enter: (UUID) -> Void
    let close: () -> Void
    @State private var pickingTags = false
    @State private var details = false
    @State private var discard = false
    @State private var review = false
    @State private var problem = ""
    @FocusState private var naming: Bool

    private var new: Bool { edit.baseline == nil }
    private var impact: String {
        owner.document.impact(of: edit.id, in: owner.library, additional: parents.map(\.original))
    }
    private var catalog: PromptDocument {
        var result = owner.document
        result.tags += edit.newTags
        result.groups += edit.groups
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            HStack(spacing: 12) {
                TextField("提示词名称", text: $edit.title)
                    .font(.system(size: 19, weight: .semibold)).textFieldStyle(.plain).focused($naming)
                Toggle("允许 AI 自动参考", isOn: $edit.allowsAIReference)
                    .toggleStyle(.switch).controlSize(.small).fixedSize()
                    .help("关闭后，AI 不会自动取用。手动加入草稿或在对话中 @ 引用时，内容仍可随请求发送。")
            }
            tagRow
            PromptCanvas(owner: owner, edit: edit, enter: enter)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                .frame(minHeight: 156)
            if !problem.isEmpty { Text(problem).foregroundStyle(.red).lineLimit(2) }
        }
        .padding(18)
        .interactiveDismissDisabled(edit.dirty || !parents.isEmpty)
        .onAppear { if new && edit.scroll == nil { naming = true } }
        .alert("放弃未保存的修改？", isPresented: $discard) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { close() }
        }
        .alert("保存并同步修改？", isPresented: $review) {
            Button("继续编辑", role: .cancel) {}
            Button("保存并同步") { commit() }
        } message: {
            Text("保存「\(edit.title)」将同步更新以下内容，返回上一级后仍然生效。\n" + impact)
        }
    }

    private var header: some View {
        HStack {
            Text(new ? "新建提示词" : "编辑提示词").font(.headline)
            if !new {
                Button { details = true } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.borderless).help("提示词详情")
                    .popover(isPresented: $details) { Text(owner.details(edit.original)).padding(15) }
            }
            Spacer()
            Button(parents.isEmpty ? "取消" : "返回上一级") {
                if edit.dirty { discard = true } else { close() }
            }.keyboardShortcut(.cancelAction)
            Button("保存") {
                if !edit.contentChanged || impact.isEmpty { commit() } else { review = true }
            }.buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
                .disabled(edit.title.promptTrimmed.isEmpty || edit.layout.raw.promptTrimmed.isEmpty)
        }
    }

    private var tagRow: some View {
        HStack(alignment: .center, spacing: 5) {
            if let folders = catalog.folders, !folders.isEmpty {
                Picker("提示词分组", selection: $edit.folderID) {
                    Text("未分组").tag(nil as UUID?)
                    ForEach(folders) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                }.labelsHidden().frame(maxWidth: 140).controlSize(.small)
                Divider().frame(height: 12)
            }
            if !edit.tags.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(catalog.tags.filter { edit.tags.contains($0.id) }) { tag in
                            Button { edit.tags.remove(tag.id) } label: { PromptBadge(tag: tag, removable: true) }
                                .buttonStyle(.plain)
                        }
                    }.padding(1)
                }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
            }
            Button(edit.tags.isEmpty ? "＋ 添加标签" : "＋ 标签") { pickingTags = true }
                .buttonStyle(.borderless).fixedSize()
                .popover(isPresented: $pickingTags) {
                    PromptEditorTags(document: catalog, selected: $edit.tags, groups: $edit.groups, tags: $edit.newTags)
                }
            if edit.tags.isEmpty { Spacer() }
        }.frame(height: 24)
    }

    private func commit() {
        do {
            try owner.commitDocument(edit.merging(into: owner.document))
            close()
        } catch PromptFailure.stale { problem = "原文已在其他位置修改，请重新打开" }
        catch PromptFailure.invalidReply { problem = "请填写名称和内容" }
        catch { problem = "保存失败，修改仍保留在编辑器中。\(error.localizedDescription)" }
    }
}
