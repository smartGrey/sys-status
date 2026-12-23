import AppKit
import Carbon
import Security

/// Only operate on our signed character palette, never on a keyboard input source.
@MainActor
enum PromptPaletteService {
    private static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Input Methods", isDirectory: true)
    private static let destination = directory.appendingPathComponent(PaletteLink.name + ".app")
    private static let embedded = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
        .appendingPathComponent(PaletteLink.name + ".app")
    enum Startup: Equatable { case request, resume, recover(pid_t) }
    enum Issue: Error {
        case unavailable, notEnabled, notSelected
        var message: String {
            switch self {
            case .unavailable: "自动插入组件暂不可用，仍可复制。"
            case .notEnabled: "字符面板尚未启用。若系统询问，请允许「状态栏扩展」。若没有弹窗，可注销后重新登录。"
            case .notSelected: "字符面板未启动，仍可复制。"
            }
        }
    }
    private static var failure: Error { Issue.unavailable }

    private static func fingerprint(_ url: URL) throws -> Data {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard Bundle.main.bundleIdentifier == SleepService.appIdentifier,
              try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              let rule = PaletteLink.requirement(PaletteLink.identifier),
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), rule) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any], let hash = dictionary[kSecCodeInfoUnique as String] as? Data,
              let plist = dictionary[kSecCodeInfoPList as String] as? [String: Any],
              plist["InputMethodType"] as? String == "palette",
              plist["TISInputSourceID"] as? String == PaletteLink.identifier,
              plist["CFBundleIdentifier"] as? String == PaletteLink.identifier else { throw failure }
        return hash
    }

    private static func property(_ source: TISInputSource, _ name: CFString) -> String {
        guard let ptr = TISGetInputSourceProperty(source, name) else { return "" }
        return String(describing: Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue())
    }

    static func keyboard() -> String {
        guard let keyboard = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return "" }
        return property(keyboard, kTISPropertyInputSourceID)
    }

    private static func source() throws -> TISInputSource? {
        guard let all = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] else {
            throw failure
        }
        let matches = all.filter { property($0, kTISPropertyInputSourceID) == PaletteLink.identifier }
        guard let item = matches.first else { return nil }
        guard matches.count == 1, property(item, kTISPropertyBundleID) == PaletteLink.identifier,
              property(item, kTISPropertyInputSourceType) == kTISTypeCharacterPalette as String,
              property(item, kTISPropertyInputSourceCategory) == kTISCategoryPaletteInputSource as String
        else { throw failure }
        return item
    }

    private static func waitFor(_ attribute: CFString) async throws -> TISInputSource {
        for _ in 0..<100 {
            try Task.checkCancellation()
            if let item = try source(), property(item, attribute) == "1" { return item }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw attribute == kTISPropertyInputSourceIsEnabled ? Issue.notEnabled : Issue.notSelected
    }

    static func isEnabled() -> Bool {
        guard let item = try? source() else { return false }
        return property(item, kTISPropertyInputSourceIsEnabled) == "1"
    }

    private static func running() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: PaletteLink.identifier).first {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == destination.standardizedFileURL.path
        }
    }

    static func start(_ mode: Startup) async throws -> pid_t {
        try Task.checkCancellation()
        let fm = FileManager.default
        let hash = try fingerprint(embedded)
        // Only an explicit start may install the component or request enablement.
        if mode != .request {
            return try await select(hash, mode: mode)
        }
        let exists = fm.fileExists(atPath: destination.path)
        let previous = exists ? try fingerprint(destination) : nil
        if previous != hash {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                     appropriateFor: directory, create: true)
            defer { try? fm.removeItem(at: staging) }
            let file = staging.appendingPathComponent(destination.lastPathComponent)
            try fm.copyItem(at: embedded, to: file)
            guard try fingerprint(file) == hash else { throw failure }
            if exists {
                try stop(remove: false)
                _ = try fm.replaceItemAt(destination, withItemAt: file)
            } else {
                try fm.moveItem(at: file, to: destination)
            }
        }
        guard try fingerprint(destination) == hash else { throw failure }
        let existing = try source()
        if previous != hash || existing == nil {
            guard TISRegisterInputSource(destination as CFURL) == noErr else { throw failure }
            // Registration and discovery are asynchronous. Avoid blocking the menu bar.
            try await Task.sleep(for: .milliseconds(300))
        }
        guard let item = try source() else { throw Issue.notEnabled }
        if property(item, kTISPropertyInputSourceIsEnabled) != "1" {
            guard TISEnableInputSource(item) == noErr else { throw Issue.notEnabled }
        }
        _ = try await waitFor(kTISPropertyInputSourceIsEnabled)
        return try await select(hash, mode: mode)
    }

    private static func select(_ hash: Data, mode: Startup) async throws -> pid_t {
        try Task.checkCancellation()
        guard try fingerprint(destination) == hash else { throw failure }
        if case let .recover(pid) = mode {
            guard isEnabled() else { throw Issue.notEnabled }
            // A crash can leave TIS selected. Keep a replacement already launched by macOS.
            let previous = running()
            if previous == nil || previous?.processIdentifier == pid {
                try stop(remove: false)
                if let previous {
                    for _ in 0..<20 {
                        if previous.isTerminated { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard previous.isTerminated else { throw Issue.notSelected }
                }
            }
        }
        try Task.checkCancellation()
        guard let ready = try source(), property(ready, kTISPropertyInputSourceIsEnabled) == "1"
        else { throw Issue.notEnabled }
        // The user can legitimately change keyboards while the system dialog is open.
        let initial = keyboard()
        guard !initial.isEmpty else { throw failure }
        if property(ready, kTISPropertyInputSourceIsSelected) != "1" {
            guard TISSelectInputSource(ready) == noErr else { throw Issue.notSelected }
        }
        _ = try await waitFor(kTISPropertyInputSourceIsSelected)
        guard keyboard() == initial else { throw failure }
        // The selected flag can be set before the input method has finished launching.
        for _ in 0..<50 {
            try Task.checkCancellation()
            if let app = running(), app.isFinishedLaunching { return app.processIdentifier }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Issue.notSelected
    }

    static func stop(remove: Bool) throws {
        guard FileManager.default.fileExists(atPath: destination.path) else { return }
        _ = try fingerprint(destination)
        if let source = try source() {
            if property(source, kTISPropertyInputSourceIsSelected) == "1" {
                guard TISDeselectInputSource(source) == noErr else { throw failure }
            }
            if remove, property(source, kTISPropertyInputSourceIsEnabled) == "1" {
                guard TISDisableInputSource(source) == noErr else { throw failure }
            }
        }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: PaletteLink.identifier)
            where app.bundleURL?.standardizedFileURL.path == destination.standardizedFileURL.path {
            app.terminate()
        }
        if remove { try FileManager.default.removeItem(at: destination) }
    }
}
