import AppKit
import Darwin

struct UpdateWorkspace {
    let destination: URL
    let id: UUID
    static let approval = Data([1])
    private static let launchFlag = "--netrate-local-update"

    var launchArguments: [String] { [Self.launchFlag, id.uuidString] }

    static func launchedUpdate(in arguments: [String]) -> UUID? {
        guard let i = arguments.firstIndex(of: launchFlag), i + 1 < arguments.count else { return nil }
        return UUID(uuidString: arguments[i + 1])
    }

    var directory: URL { destination.deletingLastPathComponent().appending(path: ".netrate-update-" + id.uuidString) }
    var staged: URL { directory.appending(path: destination.lastPathComponent, directoryHint: .isDirectory) }

    func discard() { try? FileManager.default.removeItem(at: directory) }

    private func exchange() throws {
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    // Both bundles stay on the same volume. After the exchange, staged holds the original
    // until Launch Services confirms the new copy opened at the requested location.
    @MainActor
    func install(launch: (URL) async throws -> Void) async throws {
        do {
            try exchange()
        } catch {
            discard()
            try await reopenOriginal(after: error, launch: launch)
        }
        do {
            try await launch(destination)
        } catch {
            let launchError = error
            do {
                try exchange()
            } catch {
                throw LocalUpdateError("新版启动失败（\(launchError.localizedDescription)）。恢复旧版时出错（\(error.localizedDescription)）。原应用保留在 \(staged.path)。")
            }
            discard()
            try await reopenOriginal(after: launchError, launch: launch)
        }
        discard()
    }

    @MainActor
    private func reopenOriginal(after error: Error, launch: (URL) async throws -> Void) async throws -> Never {
        do {
            try await launch(destination)
        } catch let reopenError {
            throw LocalUpdateError("更新失败（\(error.localizedDescription)）。旧版仍在 \(destination.path)，重新打开时出错（\(reopenError.localizedDescription)）。")
        }
        throw LocalUpdateError("已重新打开原版本。\n\(error.localizedDescription)")
    }

    @MainActor
    func openApplication(at url: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = launchArguments
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        guard !app.isTerminated, app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path ==
                url.standardizedFileURL.resolvingSymlinksInPath().path else {
            throw LocalUpdateError("macOS 未能从安装位置启动应用。")
        }
    }
}
