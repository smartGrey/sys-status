import SwiftUI

@MainActor
final class DesktopKeyRecorder: NSObject, NSWindowDelegate {
    private var token: Any?
    var done: (() -> Void)?
    var onClose: (() -> Void)?

    func begin(on window: NSWindow, _ action: @escaping (ShortcutBinding?) -> Void) {
        cancel()
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, event.window === window else { return event }
            cancel()
            if event.keyCode != 53 {
                action(
                    event.keyCode == 51 && event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty
                        ? nil : ShortcutBinding(event: event))
            }
            return nil
        }
    }
    func cancel() {
        if let token {
            NSEvent.removeMonitor(token)
            self.token = nil
            done?()
            done = nil
        }
    }
    func windowDidResignKey(_ notification: Notification) { cancel() }
    func windowWillClose(_ notification: Notification) {
        cancel()
        onClose?()
    }
}

extension DesktopAssistantController: ObservableObject {
    @objc func showSettings() { showPreferences(tab: 0) }
    func showPreferences(tab: Int) {
        preferencesTab = tab
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: DesktopPreferences(owner: self)))
            window.title = "桌面助手设置"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            let recorder = DesktopKeyRecorder()
            recorder.onClose = { [weak self] in self?.wallpaperSession = UUID() }
            keyRecorder = recorder
            window.delegate = recorder
            settingsWindow = window
        }
        if let settingsWindow { WindowPresentation.shared.show(settingsWindow, centeredOn: OperationFeedback.menu.screen) }
    }

    func registerShortcuts() {
        for (binding, key) in [(settings.panelKey, panelHotKey), (settings.revealKey, revealHotKey)] {
            key.unregister()
            if let binding, let error = key.register(binding) { feedback(binding.display + " " + error) }
        }
    }

    func setKey(_ binding: ShortcutBinding?, panel: Bool) {
        if let binding, shortcutConflict?(binding) == true || binding == (panel ? settings.revealKey : settings.panelKey) {
            feedback("此快捷键已分配给其他操作")
            return
        }
        var next = settings
        let key = panel ? panelHotKey : revealHotKey
        if panel { next.panelKey = binding } else { next.revealKey = binding }
        if let binding, let issue = key.register(binding) {
            registerShortcuts()
            feedback(issue)
            return
        }
        if binding == nil { key.unregister() }
        if !persist(next) { registerShortcuts() }
    }

    func editTag(assign ids: [String] = []) {
        guard let name = ask("新建标签", value: "", button: "保存"), !name.isEmpty else { return }
        guard !organization.tags.contains(where: { $0.name == name }) else {
            feedback("标签名称已存在")
            return
        }
        change { state in
            let tag = DesktopTag(name: name, color: state.tags.count % DesktopTagStyle.names.count)
            state.tags.append(tag)
            for id in ids { state.labels[id, default: []].append(tag.id) }
        }
    }
}

struct DesktopPreferences: View {
    @ObservedObject var owner: DesktopAssistantController
    @State private var recording: Bool?

    private func toggle(_ key: WritableKeyPath<DesktopSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { owner.settings[keyPath: key] },
            set: { value in
                var next = owner.settings
                next[keyPath: key] = value
                if owner.persist(next) {
                    owner.redraw()
                    owner.refresh()
                }
            })
    }

    private func shortcut(_ title: String, panel: Bool) -> some View {
        let value = panel ? owner.settings.panelKey : owner.settings.revealKey
        return HStack {
            Text(title)
            Spacer()
            Button(recording == panel ? "按下快捷键…" : value?.display ?? "设置快捷键") {
                guard let window = owner.settingsWindow, let recorder = owner.keyRecorder else { return }
                recorder.cancel()
                recording = panel
                recorder.done = { recording = nil }
                recorder.begin(on: window) { key in owner.setKey(key, panel: panel) }
            }
            if value != nil {
                Button("清除") { owner.setKey(nil, panel: panel) }.buttonStyle(.link)
            }
        }
    }

    @State private var screens = NSScreen.screens

    private func style<Value>(_ key: WritableKeyPath<DesktopStyle, Value>) -> Binding<Value> {
        Binding(get: { owner.settings.style[keyPath: key] }, set: { value in owner.changeStyle { $0[keyPath: key] = value } })
    }

    @State private var hours = ""
    @FocusState private var editingHours: Bool
    private func saveHours() {
        guard let n = Int(hours), (1...168).contains(n) else {
            hours = String(owner.settings.recentHours)
            owner.feedback("请输入 1 至 168 之间的整数小时")
            return
        }
        guard n != owner.settings.recentHours else { return }
        var next = owner.settings
        next.recentHours = n
        if owner.persist(next) { owner.redraw() }
    }
    private func slider(
        _ title: String, _ key: WritableKeyPath<DesktopStyle, Double>, _ range: ClosedRange<Double>, unit: String = " pt"
    ) -> some View {
        HStack {
            Text(title).frame(width: 85, alignment: .leading)
            Slider(value: style(key), in: range, step: 1)
            Text("\(Int(owner.settings.style[keyPath:key]))\(unit)").monospacedDigit().frame(width: 60, alignment: .trailing)
        }
    }
    @State private var draggingMaterial = false
    private func materialSlider(
        _ title: String, _ key: WritableKeyPath<DesktopStyle, Double>, _ range: ClosedRange<Double>, _ unit: String
    ) -> some View {
        let value = Binding<Double>(
            get: { owner.displayStyle[keyPath: key] },
            set: { value in
                owner.previewMaterial(key, value: value)
                if !draggingMaterial { owner.commitMaterial() }
            })
        return HStack {
            Text(title).frame(width: 85, alignment: .leading)
            Slider(value: value, in: range, step: 1) { editing in
                draggingMaterial = editing
                if !editing { owner.commitMaterial() }
            }
            Text("\(Int(value.wrappedValue))\(unit)").monospacedDigit().frame(width: 60, alignment: .trailing)
        }
    }

    private var layout: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("列数")
                Picker(
                    "列数",
                    selection: Binding(
                        get: { owner.organization.columns.count }, set: { value in owner.change { $0.resize(value) } })
                ) {
                    ForEach(2...8, id: \.self) { i in Text("\(i) 列").tag(i) }
                }.labelsHidden().fixedSize()
                Spacer()
                Button("重置列宽") { owner.change { $0.weights = Array(repeating: 1, count: $0.columns.count) } }
            }
            Divider()
            HStack {
                Text("桌面缩放").frame(width: 85, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { Double(owner.settings.style.zoom) }, set: { v in owner.changeStyle { $0.zoom = Int(v) } }),
                    in: 80...180, step: 10)
                Text("\(owner.settings.style.zoom)%").monospacedDigit().frame(width: 60, alignment: .trailing)
            }
            slider("分组间距", \.gap, 0...48)
            slider("屏幕边距", \.margin, 0...80)
            slider("分组圆角", \.radius, 0...36)
            Divider()
            HStack {
                Text("桌面材质").frame(width: 85, alignment: .leading)
                Picker("桌面材质", selection: style(\.material)) {
                    Text("可调玻璃").tag(DesktopStyle.Material.adjustable)
                    Text("系统原生").tag(DesktopStyle.Material.native)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 185, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 14) {
                if owner.settings.style.material == .native {
                    HStack {
                        Text("玻璃样式").frame(width: 85, alignment: .leading)
                        Picker("玻璃样式", selection: style(\.glass)) {
                            Text("常规").tag(DesktopStyle.Glass.regular)
                            Text("清透").tag(DesktopStyle.Glass.clear)
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 185, alignment: .leading)
                    }
                    Text("模糊和折射效果由 macOS 控制。").foregroundStyle(.secondary)
                } else {
                    materialSlider("透明度", \.transparency, 0...100, "%")
                    materialSlider("背景模糊", \.blur, 0...64, " pt")
                }
                materialSlider("背景明暗", \.brightness, -40...40, "%")
                Toggle("增强边缘高光", isOn: style(\.enhancedEdges))
            }.frame(height: 140, alignment: .topLeading)
            Divider()
            HStack {
                Text("拖动组头靠上或靠下排列，拖动列边缘调整宽度。").foregroundStyle(.secondary)
                Spacer()
                Button("恢复默认外观") { owner.changeStyle { $0 = .init() } }
            }
        }
    }
    @ViewBuilder private var wallpaper: some View {
        let _ = screens
        if let screen = DesktopDisplay.target(owner.settings.display) {
            DesktopWallpaperPicker(owner: owner, screen: screen)
                .id("\(DesktopDisplay.id(screen))-\(screen.frame.size)-\(screen.backingScaleFactor)")
        } else {
            Text("请在通用设置中选择可用的显示器。").foregroundStyle(.secondary)
        }
    }
    var body: some View {
        VStack(spacing: 20) {
            Picker("桌面助手设置", selection: $owner.preferencesTab) {
                Text("通用").tag(0)
                Text("布局与外观").tag(1)
                Text("更换背景").tag(2)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 310)
            ZStack(alignment: .topLeading) {
                page(0) { general }
                page(1) { layout }
                page(2) { wallpaper }
            }
        }.padding(20).frame(width: 640).allowsWindowActivationEvents()
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
                screens = NSScreen.screens
            }
            .onChange(of: owner.preferencesTab) { _, _ in
                owner.keyRecorder?.cancel()
                editingHours = false
                owner.wallpaperSession = UUID()
            }
    }
    private func page<Content: View>(_ tab: Int, @ViewBuilder content: () -> Content) -> some View {
        let active = tab == owner.preferencesTab
        return content().frame(maxWidth: .infinity, alignment: .topLeading)
            .opacity(active ? 1 : 0).allowsHitTesting(active).disabled(!active).accessibilityHidden(!active)
    }

    @State private var delayDraft: Double?

    private func hoverOption<Value>(_ key: WritableKeyPath<DesktopHoverSettings, Value>) -> Binding<Value> {
        Binding(get: { owner.settings.hover[keyPath: key] }, set: { value in
            var next = owner.settings
            next.hover[keyPath: key] = value
            if next != owner.settings, owner.persist(next) {
                if !next.hover.enabled { owner.hoverPreview.cancel() }
                owner.redraw()
            }
        })
    }

    private func saveDelay() {
        guard let delayDraft else { return }
        self.delayDraft = nil
        var next = owner.settings
        next.hover.delay = Int(delayDraft)
        if next != owner.settings { owner.persist(next) }
    }

    private var hoverOptions: some View {
        let delay = Binding<Double>(get: { delayDraft ?? Double(owner.settings.hover.delay) }, set: {
            delayDraft = $0
            if !draggingDelay { saveDelay() }
        })
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Toggle("文件预览", isOn: hoverOption(\.enabled))
                    .help("悬停或选中文件时展示预览，多选时展示缩略图拼图")
                Spacer()
                Toggle("连续浏览加速", isOn: hoverOption(\.accelerate))
                    .disabled(!owner.settings.hover.enabled)
                    .help("预览打开后，停留 110 毫秒即可切换到下一个文件")
            }
            HStack {
                Text("预览大小").frame(width: 85, alignment: .leading)
                Picker("预览大小", selection: hoverOption(\.size)) {
                    ForEach(DesktopPreviewSize.allCases, id: \.self) { size in
                        Text(size.title).tag(size)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 280, alignment: .leading)
                    .help("桌面和状态栏面板共用，空间不足时自动缩小")
            }.disabled(!owner.settings.hover.enabled)
            HStack {
                Text("首次停留时间").frame(width: 85, alignment: .leading)
                Slider(value: delay, in: 150...1000, step: 10) { editing in
                    draggingDelay = editing
                    if !editing { saveDelay() }
                }
                Text("\(Int(delay.wrappedValue)) ms").monospacedDigit().frame(width: 70, alignment: .trailing)
            }.disabled(!owner.settings.hover.enabled)
        }
    }

    @State private var draggingDelay = false
    private var general: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(
                "显示位置",
                selection: Binding(
                    get: { owner.settings.display },
                    set: { id in
                        var next = owner.settings
                        next.display = id
                        if owner.persist(next) { owner.updateScreen() }
                    })
            ) {
                Text("内建显示器").tag("builtin")
                Text("跟随系统主屏幕").tag("main")
                ForEach(screens.filter { DesktopDisplay.id($0) != "builtin" }, id: \.self) { screen in
                    Text(screen.localizedName).tag(DesktopDisplay.id(screen))
                }
                if !["builtin", "main"].contains(owner.settings.display) && DesktopDisplay.target(owner.settings.display) == nil
                {
                    Text("已断开的外接显示器").tag(owner.settings.display)
                }
            }
            if DesktopDisplay.target(owner.settings.display) == nil { Text("目标屏幕不可用，桌面覆盖已暂停。").foregroundStyle(.secondary) }
            Toggle("显示隐藏文件", isOn: toggle(\.showHidden))
            Toggle("显示挂载盘", isOn: toggle(\.showDisks))
            Toggle("包括内置磁盘", isOn: toggle(\.internalDisks)).padding(.leading, 19).disabled(!owner.settings.showDisks)
            HStack {
                Text("最近文件时间阈值")
                Spacer()
                TextField("12", text: $hours).focused($editingHours).frame(width: 65).multilineTextAlignment(.trailing)
                    .onAppear { hours = String(owner.settings.recentHours) }
                    .onSubmit { editingHours = false }
                    .onChange(of: editingHours) { _, active in if !active { saveHours() } }
                Text("小时").foregroundStyle(.secondary)
            }
            Divider()
            hoverOptions
            Divider()
            shortcut("呼出置顶窗口", panel: true)
            shortcut("切换原生桌面", panel: false)
            Divider()
            DesktopTagPreferences(owner: owner)
            if owner.protected { Button("检查未完成的文件操作") { owner.checkJournal() } }
        }
    }
}
