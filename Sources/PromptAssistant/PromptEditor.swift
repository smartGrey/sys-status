import SwiftUI

struct PromptEditor: View {
    @ObservedObject var owner: PromptController
    @StateObject private var edit: PromptLibraryEdit
    @State private var title: String
    @State private var tags: Set<UUID>
    @State private var newTags: [PromptTag] = []
    @State private var groups: [PromptGroup] = []
    @State private var pickingTags = false
    @State private var details = false
    @State private var discard = false
    @State private var review = false
    @State private var problem = ""
    @State private var tool: Tool?
    @FocusState private var naming: Bool

    private enum Tool: String, Identifiable {
        case field = "插入填空", extract = "提取为提示词"
        var id: String { rawValue }
    }

    init(owner: PromptController, entry: PromptEntry) {
        self.owner = owner
        _edit = StateObject(wrappedValue: PromptLibraryEdit(entry: entry, library: owner.library))
        _title = State(initialValue: entry.title)
        _tags = State(initialValue: entry.tags)
    }

    private var new: Bool { owner.library.entries[edit.original.id] == nil }
    private var dirty: Bool {
        title != edit.original.title || tags != edit.original.tags || !edit.state.edits.isEmpty ||
            !newTags.isEmpty || !groups.isEmpty
    }
    private var catalog: PromptDocument {
        var result = owner.document
        result.tags += newTags
        result.groups += groups
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            TextField("提示词名称", text: $title)
                .font(.system(size: 19, weight: .semibold)).textFieldStyle(.plain).focused($naming)
            tagRow
            PromptLibraryCanvas(edit: edit)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                .frame(minHeight: 156)
            if let message = edit.message { Text(message).font(.callout).foregroundStyle(.orange) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red).lineLimit(2) }
            actions
        }
        .padding(18)
        .disabled(edit.pending != nil)
        .overlay(alignment: .bottom) {
            if let pending = edit.pending { decision(pending).padding(22) }
        }
        .interactiveDismissDisabled(dirty || edit.pending != nil)
        .onAppear { if new { naming = true } }
        .alert("放弃未保存的修改？", isPresented: $discard) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { owner.dialog = nil }
        }
        .alert("保存并同步修改？", isPresented: $review) {
            Button("继续编辑", role: .cancel) {}
            Button("保存并同步") { commit() }
        } message: {
            Text("同步原文　" + edit.shared.map(\.title).joined(separator: "、") +
                 (edit.affected.isEmpty ? "" : "\n同时影响　" + edit.affected.map(\.title).joined(separator: "、")))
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
            if !edit.shared.isEmpty {
                Button("\(edit.shared.count) 条原文待同步") { review = true }
                    .buttonStyle(.link).disabled(title.promptTrimmed.isEmpty)
            }
            Button("取消") { if dirty { discard = true } else { owner.dialog = nil } }
                .keyboardShortcut(.cancelAction)
            Button("保存") {
                if edit.shared.isEmpty { commit() } else { review = true }
            }.buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
                .disabled(title.promptTrimmed.isEmpty)
        }
    }

    private var tagRow: some View {
        HStack(alignment: .center, spacing: 5) {
            if !tags.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(catalog.tags.filter { tags.contains($0.id) }) { tag in
                            Button { tags.remove(tag.id) } label: { PromptBadge(tag: tag, removable: true) }
                                .buttonStyle(.plain)
                        }
                    }.padding(1)
                }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
            }
            Button(tags.isEmpty ? "＋ 添加标签" : "＋ 标签") { pickingTags = true }
                .buttonStyle(.borderless).fixedSize()
                .popover(isPresented: $pickingTags) {
                    PromptEditorTags(document: catalog, selected: $tags, groups: $groups, tags: $newTags)
                }
            if tags.isEmpty { Spacer() }
        }.frame(height: 24)
    }

    private var actions: some View {
        HStack(spacing: 7) {
            if edit.crosses {
                Text("选区包含引用").foregroundStyle(.secondary)
                Button("仅选正文") { edit.narrow(toReference: false); edit.view?.focus() }
                Button("仅选引用") { edit.narrow(toReference: true); edit.view?.focus() }
            } else if let ref = edit.current {
                let updating = edit.state.armed == ref.path
                let name = edit.graph.entries[ref.source]?.title ?? ""
                Button {
                    edit.select(ref.range)
                    edit.view?.focus()
                } label: {
                    Label((updating ? "正在修改原文" : "引用自") + "「\(name)」",
                          systemImage: updating ? "link" : "lock").lineLimit(1).truncationMode(.middle)
                }.buttonStyle(.borderless).help("选中整处引用")
                Button("仅改此处") { edit.detach(ref) }
                Button(updating ? "完成修改" : "修改原文") {
                    if updating {
                        edit.select(NSRange(location: NSMaxRange(ref.range), length: 0))
                        edit.arm(nil)
                    } else { edit.arm(ref) }
                }
            } else {
                Button(edit.selection.length == 0 ? "插入填空" : "设为填空") { tool = .field }
                Button("提取为提示词") { tool = .extract }.disabled(edit.selection.length == 0)
                Menu("引用提示词") {
                    let excluded = edit.graph.circularChoices(for: edit.original.id)
                    let candidates = edit.graph.entries.values.filter {
                        !excluded.contains($0.id) && edit.graph.bodies[$0.id]?.isEmpty == false
                    }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    if candidates.isEmpty { Text("暂无可引用的提示词") }
                    ForEach(candidates) { entry in
                        Button(entry.title) { edit.insert(entry.id); edit.view?.focus() }
                    }
                }.fixedSize()
            }
            Spacer(minLength: 0)
            Button { edit.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .help("撤销 ⌘Z").disabled(!edit.canUndo)
            Button { edit.undo(redo: true) } label: { Image(systemName: "arrow.uturn.forward") }
                .help("重做 ⇧⌘Z").disabled(!edit.canRedo)
        }.controlSize(.small).frame(height: 27)
            .popover(item: $tool) { item in
                PromptFieldForm(edit: edit, extracting: item == .extract)
            }
    }

    private func decision(_ pending: PromptLibraryEdit.Pending) -> some View {
        let name = edit.graph.entries[pending.reference.source]?.title ?? ""
        let added = pending.preview(in: edit.layout.composition.raw)
        return VStack(alignment: .leading, spacing: 11) {
            Text("也要修改「\(name)」吗？").font(.headline).lineLimit(2)
            if !added.isEmpty {
                Text(added).lineLimit(3).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background, in: RoundedRectangle(cornerRadius: 7))
            }
            HStack {
                Button("取消") { edit.resolve(shared: nil) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("仅改此处") { edit.resolve(shared: false) }
                Button("同步修改原文") { edit.resolve(shared: true) }.buttonStyle(.borderedProminent)
            }
        }.padding(15).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary)).shadow(radius: 14, y: 4)
    }

    private func commit() {
        do {
            try owner.commitDocument(edit.merging(into: owner.document, title: title, tags: tags, newTags: newTags, groups: groups))
            owner.dialog = nil
        } catch PromptFailure.stale { problem = "原文已在其他位置修改，请重新打开" }
        catch PromptFailure.invalidReply { problem = "请填写名称和内容" }
        catch { problem = "保存失败，修改仍保留在编辑器中。\(error.localizedDescription)" }
    }
}

private struct PromptFieldForm: View {
    let edit: PromptLibraryEdit
    let extracting: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var fallback = ""
    @State private var choices = ""
    @FocusState private var focused: Bool

    private var invalid: Bool {
        name.promptTrimmed.isEmpty || (!extracting && (name.contains { "{}|=\n\r".contains($0) } ||
            fallback.contains { "{}|\n\r".contains($0) } || choices.contains { "{}\n\r".contains($0) }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(extracting ? "提取为提示词" : "填空").font(.headline)
            TextField(extracting ? "新提示词名称" : "填空名称", text: $name).focused($focused)
            if !extracting {
                TextField("默认值（可选）", text: $fallback)
                TextField("备选值（用 | 分隔）", text: $choices)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button(extracting ? "提取" : "插入") {
                    if extracting { edit.extract(name.promptTrimmed) }
                    else {
                        let token = "{{" + name.promptTrimmed + (fallback.isEmpty ? "" : "=" + fallback)
                            + (choices.isEmpty ? "" : "|" + choices) + "}}"
                        edit.replace(edit.selection, with: token)
                    }
                    dismiss()
                    edit.view?.focus()
                }.keyboardShortcut(.defaultAction).disabled(invalid)
            }
        }.textFieldStyle(.roundedBorder).padding(15).frame(width: 280)
            .onAppear {
                let value = edit.selectedText
                if extracting { name = String(value.prefix(16)) }
                else if !value.contains(where: { "{}|\n\r".contains($0) }) { fallback = value }
                focused = true
            }
    }
}
