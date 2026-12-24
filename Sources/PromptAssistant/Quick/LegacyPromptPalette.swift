import AppKit
import Carbon
import Security

/// Upgrade from the former IMK helper. No persisted flag: a failed cleanup is retried next launch.
enum LegacyPromptPalette {
    private static let identifier = "com.smartgrey.netrate.prompt-palette"
    private static let name = "NetRatePromptPalette.app"

    static func retireIfInstalled() {
        guard Bundle.main.bundleIdentifier == SleepService.appIdentifier else { return }
        Task.detached(priority: .utility) {
            let directory = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
                .appendingPathComponent("Library/Input Methods", isDirectory: true)
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path),
                  (try? LocalUpdatePackage.read(Bundle.main.bundleURL)) != nil else { return }
            do {
                try await retire(in: directory, verify: signature, deactivate: deactivate)
            } catch {
                NSLog("未能清理旧提示词字符面板，稍后启动时将重试。")
            }
        }
    }

    static func retire(in directory: URL, verify: @Sendable (URL) -> Data?,
                       deactivate: @MainActor @Sendable (URL) async -> Bool) async throws {
        let file = directory.appendingPathComponent(name, isDirectory: true)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        func matchesPath() -> Bool {
            file.resolvingSymlinksInPath().path == file.standardizedFileURL.path &&
                (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        guard matchesPath(), let original = verify(file), await deactivate(file),
              matchesPath(), verify(file) == original else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: file)
    }

    private static func signature(_ file: URL) -> Data? {
        var rule: SecRequirement?
        var code: SecStaticCode?
        var info: CFDictionary?
        guard let expression = SleepService.signingRequirement(for: identifier),
              SecRequirementCreateWithString(expression as CFString, [], &rule) == errSecSuccess, let rule,
              SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), rule) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any], let plist = fields[kSecCodeInfoPList as String] as? [String: Any],
              plist["CFBundleIdentifier"] as? String == identifier,
              plist["TISInputSourceID"] as? String == identifier,
              plist["InputMethodType"] as? String == "palette" else { return nil }
        return fields[kSecCodeInfoUnique as String] as? Data
    }

    @MainActor private static func deactivate(_ file: URL) async -> Bool {
        guard let all = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] else { return false }
        let matches = all.filter { property($0, kTISPropertyInputSourceID) == identifier }
        if let source = matches.first {
            guard matches.count == 1, property(source, kTISPropertyBundleID) == identifier,
                  property(source, kTISPropertyInputSourceType) == kTISTypeCharacterPalette as String,
                  property(source, kTISPropertyInputSourceCategory) == kTISCategoryPaletteInputSource as String
            else { return false }
            if property(source, kTISPropertyInputSourceIsSelected) == "1", TISDeselectInputSource(source) != noErr {
                return false
            }
            if property(source, kTISPropertyInputSourceIsEnabled) == "1", TISDisableInputSource(source) != noErr {
                return false
            }
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter {
            $0.bundleURL?.standardizedFileURL.path == file.path
        }
        for app in running where !app.isTerminated { app.terminate() }
        for _ in 0..<20 where running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return running.allSatisfy(\.isTerminated)
    }

    @MainActor private static func property(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let value = TISGetInputSourceProperty(source, key) else { return nil }
        return String(describing: Unmanaged<AnyObject>.fromOpaque(value).takeUnretainedValue())
    }
}
