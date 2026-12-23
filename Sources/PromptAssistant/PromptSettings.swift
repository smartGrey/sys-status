import SwiftUI

struct PromptSettings: View {
    @ObservedObject var owner: PromptController
    @State private var connections: [PromptConnection]
    @State private var active: UUID?
    @State private var editing: UUID?
    @State private var keys = [UUID: String]()
    @State private var status = ""
    @State private var saveError = ""
    @State private var saving = false
    @State private var requestTask: Task<Void, Never>?
    private var pending: Bool { saving || requestTask != nil }
    @State private var rules: PromptInstructions
    @State private var rulePage = PromptInstructions.Page.general
    @State private var shortcut: ShortcutBinding?
    @State private var page: PromptSettingsPage
    @State private var shortcutError = ""

    private var changed: Bool {
        connectionsChanged || rules != owner.document.instructions || shortcut != owner.document.quickShortcut
    }

    private var connectionsChanged: Bool {
        active != owner.document.selectedConnection || connections != owner.document.connections
            || keys.values.contains { !$0.promptTrimmed.isEmpty }
    }

    init(owner: PromptController, initialPage: PromptSettingsPage = .connections) {
        self.owner = owner
        let document = owner.document
        _rules = State(initialValue: document.instructions)
        _shortcut = State(initialValue: document.quickShortcut)
        _page = State(initialValue: initialPage)
        _connections = State(initialValue: document.connections)
        _active = State(initialValue: document.selectedConnection)
        _editing = State(initialValue: document.selectedConnection ?? document.connections.first?.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            PromptSettingsToolbar(page: Binding(get: { page }, set: { next in
                guard next != page else { return }
                owner.quick.stopRecording()
                NSApp.currentEvent?.window?.makeFirstResponder(nil)
                page = next
            }))
                .frame(height: 52).disabled(pending)
            Divider()
            ZStack {
                ForEach(PromptSettingsPage.allCases, id: \.self) { item in
                    content(item)
                        .opacity(item == page ? 1 : 0)
                        .disabled(pending || item != page)
                        .allowsHitTesting(item == page)
                        .accessibilityHidden(item != page)
                }
            }
            .frame(height: 410)
            Divider()
            HStack {
                if page == .instructions {
                    let value = PromptInstructions()[keyPath: rulePage.key]
                    Button("恢复默认") { rules[keyPath: rulePage.key] = value }
                        .disabled(rules[keyPath: rulePage.key] == value || saving)
                }
                if !saveError.isEmpty {
                    Text(saveError).font(.caption).foregroundStyle(.red).lineLimit(3)
                } else if page == .connections {
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                Spacer()
                if pending { ProgressView().controlSize(.small) }
                Button(requestTask == nil ? "取消" : "停止") {
                    if let requestTask { requestTask.cancel() }
                    else { owner.dialog = nil }
                }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("保存") { save() }.keyboardShortcut(.defaultAction).disabled(pending || !changed)
            }.padding(14)
        }.frame(width: 660).interactiveDismissDisabled(pending)
        .onChange(of: editing) { status = "" }
        .onDisappear { owner.quick.stopRecording() }
    }

    @ViewBuilder private func content(_ item: PromptSettingsPage) -> some View {
        switch item {
        case .instructions:
            PromptRulesEditor(rules: $rules, page: $rulePage, saved: owner.document.instructions)
        case .quick:
            PromptQuickSettings(quick: owner.quick, shortcut: $shortcut, error: $shortcutError)
        case .connections:
            connectionPage
        }
    }

    private var connectionPage: some View {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("API 连接").fontWeight(.medium)
                        if active == nil && !connections.isEmpty {
                            Text("未启用").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    ScrollView {
                        ForEach(connections) { item in
                            HStack(spacing: 8) {
                                Button {
                                    active = active == item.id ? nil : item.id
                                    editing = item.id
                                } label: {
                                    Image(systemName: item.id == active ? "largecircle.fill.circle" : "circle")
                                        .foregroundStyle(item.id == active ? Color.accentColor : .secondary)
                                        .frame(width: 18, height: 22).contentShape(Rectangle())
                                }
                                .help(active == item.id ? "停用此连接" : "启用此连接")
                                .accessibilityLabel(item.name.isEmpty ? "新连接" : item.name)
                                .accessibilityValue(active == item.id ? "已启用" : "未启用")
                                Button { editing = item.id } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name.isEmpty ? "新连接" : item.name).lineLimit(1)
                                        Text(item.selected.isEmpty ? "请选择模型" : item.selected)
                                            .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }
                            }.buttonStyle(.plain).padding(8)
                                .background(editing == item.id ? Color.accentColor.opacity(0.13) : .clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    Button { add() } label: { Label("添加连接", systemImage: "plus") }
                }.padding(12).frame(width: 176)
                Divider()
                if let current = connections.first(where: { $0.id == editing }) {
                    let id = current.id
                    PromptConnectionEditor(connection: Binding(get: {
                        connections.first { $0.id == id } ?? current
                    }, set: { value in
                        if let i = connections.firstIndex(where: { $0.id == id }) { connections[i] = value }
                    }),
                        original: owner.document.connections.first(where: { $0.id == id }),
                        key: Binding(get: { keys[id] ?? "" }, set: { keys[id] = $0 }),
                        requestTask: $requestTask, status: $status, usage: owner.usage,
                        remove: { remove(id) }).id(id)
                        .environment(\.promptConnectionVisible, page == .connections)
                } else {
                    ContentUnavailableView("添加一个 API 连接", systemImage: "network",
                        description: Text("选择服务商预设，或填写自定义的 OpenAI 兼容地址。"))
                }
            }
    }

    private func remove(_ id: UUID) {
        keys[id] = nil
        connections.removeAll { $0.id == id }
        if active == id { active = nil }
        editing = connections.first?.id
    }

    private func add() {
        let item = PromptConnection.blank
        connections.append(item)
        editing = item.id
        active = item.id
    }

    private func save() {
        owner.quick.stopRecording()
        saveError = ""
        let updateAPI = connectionsChanged
        let old = owner.document.connections
        func invalid(_ text: String) {
            status = text
            page = .connections
        }
        var next = connections
        for i in next.indices where updateAPI {
            let item = next[i]
            let original = old.first { $0.id == item.id }
            guard !item.name.promptTrimmed.isEmpty else { invalid("请填写连接名称"); return }
            guard item.baseURL != nil, item.model != nil else {
                invalid("请检查「\(item.name)」的地址和所选模型"); return
            }
            if !item.canReuseKey(from: original) && (keys[item.id] ?? "").promptTrimmed.isEmpty {
                invalid("请为「\(item.name)」输入密钥，新地址不会沿用旧密钥"); return
            }
            if let value = keys[item.id], !value.promptTrimmed.isEmpty {
                guard let token = try? PromptKeychain.checked(value) else { invalid("请检查 API Key"); return }
                next[i].keySuffix = PromptKeychain.hint(token)
                next[i].credentialID = UUID()
            }
        }
        let candidate: PromptQuickController.Prepared?
        do { candidate = try owner.quick.prepare(shortcut) }
        catch { shortcutError = error.localizedDescription; page = .quick; return }
        saving = true
        let items = next, chosen = active, secrets = keys
        Task {
            defer { candidate?.discard(); saving = false }
            var created: [PromptKeychain] = []
            do {
                for item in items where updateAPI {
                    if let key = secrets[item.id], !key.promptTrimmed.isEmpty {
                        try await Task.detached { try item.credentials.save(key) }.value
                        created.append(item.credentials)
                    }
                }
                if updateAPI, let selected = items.first(where: { $0.id == chosen }) {
                    _ = try await Task.detached { try selected.credentials.read() }.value
                }
                var doc = owner.document
                if updateAPI {
                    doc.connections = items
                    doc.selectedConnection = chosen
                }
                doc.instructions = rules
                doc.quickShortcut = shortcut
                try owner.commitDocument(doc)
                owner.quick.adopt(candidate)
                for item in old where !items.contains(where: { $0.credentials.account == item.credentials.account }) {
                    do { try await Task.detached { try item.credentials.remove() }.value }
                    catch { owner.issue = "已保存连接，旧密钥未能从系统钥匙串移除" }
                }
                keys = [:]
                owner.dialog = nil
            } catch {
                for key in created { try? await Task.detached { try key.remove() }.value }
                if updateAPI { invalid(error.localizedDescription) }
                else if page == .quick { shortcutError = error.localizedDescription }
                else { saveError = error.localizedDescription }
            }
        }
    }
}

private extension EnvironmentValues {
    @Entry var promptConnectionVisible = true
}

private struct PromptConnectionEditor: View {
    @Environment(\.promptConnectionVisible) private var visible
    @Binding var connection: PromptConnection
    let original: PromptConnection?
    @Binding var key: String
    @Binding var requestTask: Task<Void, Never>?
    @Binding var status: String
    let usage: PromptUsageStore
    let remove: () -> Void
    @State private var removing = false
    @State private var hoveringTrash = false
    @State private var replacement: PromptConnection?
    @State private var revealTask: Task<Void, Never>?
    @State private var revealed: String?
    @State private var manual = ""
    @State private var discovered: [PromptModel] = []
    @State private var fetching = false
    @State private var search = ""

    private var displayName: String { connection.name.promptTrimmed.isEmpty ? "新连接" : connection.name }
    private var mayReuse: Bool { connection.canReuseKey(from: original) }
    private var modelList: [PromptModel] {
        (connection.models + discovered.filter { item in !connection.models.contains { $0.id == item.id } })
            .filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.id.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            connectionFields
            Divider().opacity(0.7)
            HStack {
                Text("模型").fontWeight(.medium)
                HStack(spacing: 6) {
                    if fetching {
                        Text("正在获取")
                    } else if !discovered.isEmpty {
                        Text("已获取 \(discovered.count) 个")
                    }
                    if !connection.models.isEmpty {
                        if fetching || !discovered.isEmpty { Text("·") }
                        Text("已星标 \(connection.models.count) 个")
                    }
                }.font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("获取模型列表") { request(test: false) }
                Button("测试模型") { request(test: true) }.disabled(connection.model == nil)
            }
            if modelList.count > 5 || !search.isEmpty { TextField("搜索模型", text: $search) }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(modelList) { item in
                        HStack {
                            let favorite = connection.models.contains { $0.id == item.id }
                            Button {
                                include(item)
                                connection.selected = item.id
                            } label: {
                                HStack {
                                    Image(systemName: connection.selected == item.id ? "largecircle.fill.circle" : "circle")
                                        .foregroundStyle(connection.selected == item.id ? Color.accentColor : .secondary)
                                    VStack(alignment: .leading) {
                                        Text(item.title).lineLimit(1)
                                        if item.id != item.title { Text(item.id).font(.caption).foregroundStyle(.secondary) }
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }
                            Button {
                                if favorite {
                                    connection.models.removeAll { $0.id == item.id }
                                    if connection.selected == item.id { connection.selected = connection.models.first?.id ?? "" }
                                } else { include(item) }
                            } label: { Image(systemName: favorite ? "star.fill" : "star").foregroundStyle(favorite ? Color.orange : .secondary) }
                                .help(favorite ? "取消星标，从主面板移除" : "添加星标，在主面板切换")
                                .accessibilityLabel(favorite ? "取消星标" : "添加星标")
                        }.buttonStyle(.plain).padding(6)
                    }
                }
            }.frame(maxWidth: .infinity)
            HStack {
                TextField("也可手动填写模型 ID", text: $manual)
                Button("添加") {
                    let id = manual.promptTrimmed
                    var item = PromptModel(id: id)
                    if connection.isDeepSeek { item.capabilities = PromptModel.flash.capabilities }
                    include(discovered.first { $0.id == id } ?? item)
                    connection.selected = id
                    manual = ""
                }.disabled(manual.promptTrimmed.isEmpty)
            }
            Text("密钥保存在本机钥匙串。切换连接后仍会发送本稿记忆。")
                .font(.caption).foregroundStyle(.secondary)
        }.textFieldStyle(.roundedBorder).controlSize(.small).padding(16)
            .onChange(of: connection.selected) { status = "" }
            .onChange(of: key) { discovered = []; status = "" }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in hideKey() }
            .onChange(of: visible) { _, shown in if !shown { hideKey() } }
            .onDisappear { hideKey(); requestTask?.cancel() }
    }

    private var connectionFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 9) {
            GridRow {
                Text("服务商")
                HStack {
                    Picker("服务商", selection: Binding(get: { connection.service }, set: { preset in
                        guard preset != connection.service else { return }
                        changeAddress(to: preset.address, preset: preset)
                    })) {
                        // A divider inside ForEach can inherit the service's tag and replace the closed picker's title.
                        Text(PromptService.custom.rawValue).tag(PromptService.custom)
                        Divider()
                        ForEach(PromptService.domestic, id: \.self) { service in
                            Text(service.rawValue).tag(service)
                        }
                        Divider()
                        ForEach(PromptService.international, id: \.self) { service in
                            Text(service.rawValue).tag(service)
                        }
                    }.labelsHidden().fixedSize()
                    Spacer()
                    Button { removing = true } label: {
                        Image(systemName: "trash").font(.system(size: 12))
                            .foregroundStyle(hoveringTrash ? Color.red : .secondary)
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).onHover { hoveringTrash = $0 }
                    .help("移除连接「\(displayName)」").accessibilityLabel("移除连接「\(displayName)」")
                    .alert("移除连接「\(displayName)」？", isPresented: $removing) {
                        Button("取消", role: .cancel) {}
                        Button("移除", role: .destructive, action: remove)
                    } message: {
                        Text(original == nil ? "将放弃这条尚未保存的连接。" : "保存设置后，将从本机移除这条连接及其密钥。")
                    }
                }
            }
            GridRow {
                Text("连接名称")
                TextField("连接名称", text: $connection.name).modifier(ConnectionInput())
            }
            GridRow {
                Text("API 地址")
                TextField("https://example.com/v1", text: Binding(get: { connection.address }, set: { changeAddress(to: $0) }))
                    .modifier(ConnectionInput())
            }
            GridRow {
                Text("API Key")
                HStack(spacing: 4) {
                    if let revealed {
                        TextField("API Key", text: Binding(get: { self.revealed ?? revealed },
                                                           set: { key = $0; self.revealed = $0 }))
                    } else {
                        SecureField(mayReuse ? "•••••••• " + (connection.keySuffix ?? "已保存") : "填写密钥", text: $key)
                    }
                    Button { toggleReveal() } label: {
                        Image(systemName: revealed == nil ? "eye" : "eye.slash")
                            .frame(width: 20, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless).help(revealed == nil ? "查看 API Key" : "隐藏 API Key")
                    .accessibilityLabel(revealed == nil ? "查看 API Key" : "隐藏 API Key")
                }.modifier(ConnectionInput())
            }
        }
        .alert("更换「\(displayName)」的 API 地址？", isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { next in
            Button("取消", role: .cancel) {}
            Button("更换", role: .destructive) { apply(next) }
        } message: { _ in
            Text("新地址需要重新填写密钥并选择模型。取消本次设置可保留原有配置。")
        }
    }

    private func changeAddress(to address: String, preset: PromptService? = nil) {
        let next = connection.replacingAddress(address, preset: preset)
        if next.baseURL == connection.baseURL && preset == nil {
            connection = next
        } else if !connection.address.isEmpty && (mayReuse || !key.isEmpty || !connection.models.isEmpty || preset != nil) {
            replacement = next
        } else {
            apply(next)
        }
    }

    private func apply(_ next: PromptConnection) {
        hideKey()
        key = ""
        manual = ""
        search = ""
        discovered = []
        status = ""
        connection = next
    }

    private func include(_ model: PromptModel) {
        if !connection.models.contains(where: { $0.id == model.id }) { connection.models.append(model) }
        if connection.selected.isEmpty { connection.selected = model.id }
    }

    private func hideKey() {
        revealTask?.cancel()
        revealTask = nil
        revealed = nil
    }

    private func toggleReveal() {
        if revealed != nil || revealTask != nil { hideKey(); return }
        if !key.isEmpty || !mayReuse { revealed = key; return }
        let store = connection.credentials
        revealTask = Task {
            defer { if !Task.isCancelled { revealTask = nil } }
            do {
                let value = try await Task.detached { try store.read() }.value
                if !Task.isCancelled, mayReuse, key.isEmpty { revealed = value }
            }
            catch { if !Task.isCancelled { status = error.localizedDescription } }
        }
    }

    private func request(test: Bool) {
        let value = key.promptTrimmed
        let item = connection
        guard item.baseURL != nil else { status = "请选择服务商或填写有效的 API 地址"; return }
        guard !value.isEmpty || mayReuse else { status = "请先填写 API Key"; return }
        let store = usage
        let client = PromptAPIClient(connection: item) { event in
            if case .usage(let usage) = event { await store.record(usage, connection: item, draft: nil, turn: nil) }
        }
        status = test ? "正在验证模型工具调用" : ""
        fetching = !test
        requestTask = Task {
            defer { fetching = false; requestTask = nil }
            do {
                let token = try await Task.detached { try value.isEmpty ? item.credentials.read() : PromptKeychain.checked(value) }.value
                try Task.checkCancellation()
                if test {
                    try await client.check(key: token)
                    status = "测试通过 · \(item.selected) 支持工具调用"
                } else {
                    let results = try await client.list(key: token)
                    discovered = results
                    for i in connection.models.indices {
                        if var model = results.first(where: { $0.id == connection.models[i].id }) {
                            model.effort = connection.models[i].effort
                            connection.models[i] = model
                        }
                    }
                }
            } catch { status = Task.isCancelled ? "已停止" : error.localizedDescription }
        }
    }
}

private struct ConnectionInput: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 6).frame(maxWidth: .infinity).frame(height: 24)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(
                focused ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: focused ? 2 : 1)
                .allowsHitTesting(false))
    }
}
