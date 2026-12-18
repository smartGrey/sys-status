import AppKit
import Security

@MainActor
func present(_ message: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "本地更新"
    alert.informativeText = message
    alert.runModal()
}

@MainActor
func run() async throws {
    let args = CommandLine.arguments
    guard args.count == 6, let parent = pid_t(args[1]), parent > 1, getppid() == parent,
          let id = UUID(uuidString: args[2]), let original = Data(base64Encoded: args[3]),
          let replacement = Data(base64Encoded: args[4]) else {
        throw LocalUpdateError("请从状态栏的「从本地安装包升级」启动更新。")
    }
    let executable = URL(fileURLWithPath: args[0]).resolvingSymlinksInPath()
    let destination = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    // Accept a handoff only from the signed application at this install location.
    var host: SecCode?
    var staticHost: SecStaticCode?
    var hostPath: CFURL?
    let rule = try LocalUpdatePackage.signingRule()
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: parent] as CFDictionary, [], &host) == errSecSuccess,
          let host, SecCodeCheckValidity(host, [], rule) == errSecSuccess,
          SecCodeCopyStaticCode(host, [], &staticHost) == errSecSuccess, let staticHost,
          SecCodeCopyPath(staticHost, [], &hostPath) == errSecSuccess, let hostPath,
          (hostPath as URL).resolvingSymlinksInPath().path == destination.path else {
        throw LocalUpdateError("无法确认发起更新的应用，请从已安装的状态栏扩展重试。")
    }
    let workspace = UpdateWorkspace(destination: destination, id: id)
    let source = URL(fileURLWithPath: args[5], isDirectory: true)
    func validate() throws {
        guard try LocalUpdatePackage.read(destination).hash == original,
              try LocalUpdatePackage.read(workspace.staged).hash == replacement else {
            throw LocalUpdateError("安装期间应用包已更改，请重新选择安装包。")
        }
    }
    try validate()
    try FileHandle.standardOutput.write(contentsOf: Data("ready".utf8))
    try FileHandle.standardOutput.close()

    // A refused termination (e.g. a desktop file operation) closes the pipe without approval.
    guard (try? FileHandle.standardInput.read(upToCount: UpdateWorkspace.approval.count)) == UpdateWorkspace.approval else {
        workspace.discard()
        return
    }

    // Reparenting indicates the original process actually exited, even if its PID gets reused.
    let deadline = ContinuousClock.now + .seconds(60)
    while getppid() == parent {
        guard ContinuousClock.now < deadline else {
            workspace.discard()
            present("原应用尚未退出，本次更新已取消。")
            return
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    do {
        try validate()
    } catch {
        workspace.discard()
        // Another installation may have replaced the destination in the meantime.
        if (try? LocalUpdatePackage.read(destination)) != nil {
            do { try await workspace.openApplication(at: destination) }
            catch let launchError {
                present("\(error.localizedDescription)\n\(launchError.localizedDescription)")
                return
            }
        }
        present(error.localizedDescription)
        return
    }
    do {
        try await workspace.install(launch: workspace.openApplication)
    } catch {
        present(error.localizedDescription)
        return
    }
    do {
        try RecentUpdatePackages(file: AppDataFile.recentUpdates.url(in: AppDataFile.directory)).remember(source)
    } catch {
        present("新版本已打开，保存安装包路径时出错。\n\(error.localizedDescription)")
    }
}

do {
    try await run()
} catch {
    try? FileHandle.standardOutput.write(contentsOf: Data(error.localizedDescription.utf8))
    exit(EXIT_FAILURE)
}
