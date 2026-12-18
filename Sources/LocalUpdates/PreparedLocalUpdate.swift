import Foundation

struct PreparedLocalUpdate {
    let workspace: UpdateWorkspace
    let installed: LocalUpdatePackage
    let candidate: LocalUpdatePackage

    static func prepare(source: URL, destination: URL) throws -> Self {
        let files = FileManager.default
        let workspace = UpdateWorkspace(destination: destination, id: UUID())
        let installed = try LocalUpdatePackage.read(destination)
        guard files.isDeletableFile(atPath: destination.path) else {
            throw LocalUpdateError("无法替换 \(destination.path)。请检查应用程序目录的写入权限。")
        }
        // Skip unrelated (potentially very large) apps before copying. Only the staged
        // signature and sealed Info.plist below are authoritative.
        let plist = source.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let fields = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              fields["CFBundleIdentifier"] as? String == SleepService.appIdentifier else {
            throw LocalUpdateError("请选择状态栏扩展的 .app 安装包。")
        }
        try files.createDirectory(at: workspace.directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        do {
            try files.copyItem(at: source.resolvingSymlinksInPath(), to: workspace.staged)
            let candidate = try LocalUpdatePackage.read(workspace.staged)
            return Self(workspace: workspace, installed: installed, candidate: candidate)
        } catch {
            workspace.discard()
            throw error
        }
    }

    // The old app only starts its normal shutdown after the helper has acknowledged the handoff.
    func startHelper(source: URL) throws -> FileHandle {
        let process = Process()
        process.executableURL = workspace.destination.appending(path: "Contents/MacOS/NetRateUpdater")
        process.arguments = [String(getpid()), workspace.id.uuidString, installed.hash.base64EncodedString(),
                             candidate.hash.base64EncodedString(), source.path]
        let approval = Pipe()
        process.standardInput = approval
        let reply = Pipe()
        process.standardOutput = reply
        try process.run()
        let answer = try reply.fileHandleForReading.readToEnd() ?? Data()
        guard answer == Data("ready".utf8) else {
            throw LocalUpdateError(String(data: answer, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "更新助手未能启动。")
        }
        return approval.fileHandleForWriting
    }
}
