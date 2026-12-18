import AppKit
import UniformTypeIdentifiers

@MainActor
final class LocalUpdateMenu: NSObject, NSMenuDelegate {
    let item = NSMenuItem(title: "从本地安装包升级", action: nil, keyEquivalent: "")
    private let history: RecentUpdatePackages
    private var busy = false
    private(set) var pending: (id: UUID, approval: FileHandle)?
    private weak var picker: NSOpenPanel?

    init(historyFile: URL) {
        history = RecentUpdatePackages(file: historyFile)
        super.init()
        let menu = NSMenu(title: item.title)
        menu.autoenablesItems = false
        menu.showsStateColumn = false
        item.submenu = menu
        let choose = menu.addItem(withTitle: "选择安装包", action: #selector(selectPackage(_:)), keyEquivalent: "")
        choose.target = self
        menu.delegate = self
        menuNeedsUpdate(menu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let urls = history.paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard urls != menu.items.compactMap({ $0.representedObject as? URL }) else { return }
        while menu.numberOfItems > 1 { menu.removeItem(at: menu.numberOfItems - 1) }
        guard !urls.isEmpty else { return }
        menu.addItem(.separator())
        for url in urls {
            let recent = menu.addItem(withTitle: url.path,
                                      action: #selector(selectPackage(_:)), keyEquivalent: "")
            recent.target = self
            recent.representedObject = url
            recent.toolTip = url.path
        }
    }

    @objc private func selectPackage(_ sender: NSMenuItem) {
        let feedback = OperationFeedback.menu
        if let picker {
            // A second invocation retrieves the pending selection if another app covered it.
            DispatchQueue.main.async { [weak self, weak picker] in
                guard let picker, self?.picker === picker else { return }
                WindowPresentation.shared.show(picker, centeredOn: feedback.screen)
            }
            return
        }
        guard !busy else { return }
        busy = true
        item.isEnabled = false
        let recent = sender.representedObject as? URL
        Task {
            defer {
                busy = false
                item.isEnabled = true
            }
            let source: URL
            if let recent, FileManager.default.fileExists(atPath: recent.path) {
                source = recent
            } else {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.applicationBundle]
                panel.treatsFilePackagesAsDirectories = false
                panel.canChooseDirectories = false
                panel.canCreateDirectories = false
                panel.title = item.title
                panel.prompt = "选择安装包"
                if let recent {
                    panel.message = "上次使用的安装包已移走，请重新选择。"
                    panel.directoryURL = recent.deletingLastPathComponent()
                }
                picker = panel
                item.isEnabled = true
                let selection = await WindowPresentation.shared.select(panel, from: nil, on: feedback.screen)
                picker = nil
                item.isEnabled = false
                guard let selection else { return }
                source = selection
            }
            do {
                let destination = Bundle.main.bundleURL.resolvingSymlinksInPath()
                let update = try await Task.detached(priority: .userInitiated) {
                    try PreparedLocalUpdate.prepare(source: source, destination: destination)
                }.value
                var handedOff = false
                defer { if !handedOff { update.workspace.discard() } }
                switch update.candidate.action(comparedTo: update.installed) {
                case .alreadyInstalled:
                    try history.remember(source)
                    feedback.show("已安装此版本")
                    return
                case .confirmDowngrade:
                    let alert = NSAlert()
                    alert.messageText = "安装较早的版本？"
                    alert.informativeText = "当前构建号为 \(update.installed.build)，所选安装包为 \(update.candidate.build)。"
                    alert.addButton(withTitle: "取消")
                    alert.addButton(withTitle: "安装并重启")
                    guard WindowPresentation.shared.run(alert) == .alertSecondButtonReturn else { return }
                case .install: break
                }
                let approval = try await Task.detached(priority: .userInitiated) {
                    try update.startHelper(source: source)
                }.value
                handedOff = true
                pending = (update.workspace.id, approval)
                defer {
                    pending = nil
                    try? approval.close()
                }
                NSApp.terminate(nil)
            } catch {
                let alert = NSAlert()
                alert.messageText = "无法安装本地更新"
                alert.informativeText = error.localizedDescription
                WindowPresentation.shared.alert(alert)
            }
        }
    }
}
