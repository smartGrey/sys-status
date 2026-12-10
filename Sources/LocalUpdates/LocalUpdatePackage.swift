import Foundation
import Security

struct LocalUpdateError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct LocalUpdatePackage {
    let build: String
    let hash: Data

    static func signingRule() throws -> SecRequirement {
        guard let requirement = SleepService.signingRequirement(for: SleepService.appIdentifier) else {
            throw LocalUpdateError("本机更新需要使用 Developer ID 签名的状态栏扩展。")
        }
        let developerID = requirement + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        var rule: SecRequirement?
        guard SecRequirementCreateWithString(developerID as CFString, [], &rule) == errSecSuccess, let rule else {
            throw LocalUpdateError("无法读取状态栏扩展的签名要求。")
        }
        return rule
    }

    static func read(_ url: URL) throws -> Self {
        let rule = try signingRule()
        var code: SecStaticCode?
        var info: CFDictionary?
        // Validate nested executables and the sealed metadata of this exact copy.
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any],
              let hash = fields[kSecCodeInfoUnique as String] as? Data,
              let plist = fields[kSecCodeInfoPList as String] as? [String: Any],
              plist["CFBundleIdentifier"] as? String == SleepService.appIdentifier,
              let build = plist["CFBundleVersion"] as? String, !build.isEmpty else {
            throw LocalUpdateError("无法验证「\(url.lastPathComponent)」。请选择同一开发团队签名的完整状态栏扩展应用。")
        }
        return Self(build: build, hash: hash)
    }

    enum Action { case alreadyInstalled, install, confirmDowngrade }

    func action(comparedTo installed: Self) -> Action {
        if hash == installed.hash { return .alreadyInstalled }
        return build.compare(installed.build, options: .numeric) == .orderedAscending ? .confirmDowngrade : .install
    }
}
