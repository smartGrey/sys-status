import Foundation
import Security
import Darwin

/// One authenticated local connection per message. No pasteboard, files or distributed
/// notifications carry the prompt. Each side verifies the actual connected process.
enum PaletteLink {
    static let identifier = "com.smartgrey.netrate.prompt-palette"
    static let name = "NetRatePromptPalette"
    static let maximum = 8 * 1024 * 1024
    enum Reply: UInt8, Sendable { case refused, ready, submitted, unknown, unavailable }

    struct Message: Codable, Sendable {
        let session: UUID
        let pid: pid_t
        let bundle: String
        let text: String?
        let created: TimeInterval
        init(session: UUID, pid: pid_t, bundle: String, text: String? = nil) {
            self.session = session
            self.pid = pid
            self.bundle = bundle
            self.text = text
            created = ProcessInfo.processInfo.systemUptime
        }
        var fresh: Bool {
            let age = ProcessInfo.processInfo.systemUptime - created
            return age >= 0 && age < 0.75
        }
    }

    static func requirement(_ identifier: String) -> SecRequirement? {
        guard let expression = SleepService.signingRequirement(for: identifier) else { return nil }
        var rule: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &rule) == errSecSuccess else { return nil }
        return rule
    }

    static func verify(_ fd: Int32, peer: String) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token), let rule = requirement(peer) else { return false }
        let identity = Data(bytes: &token, count: Int(length))
        var guest: SecCode?
        return SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: identity] as CFDictionary, [], &guest) == errSecSuccess
            && guest.map { SecCodeCheckValidity($0, [], rule) == errSecSuccess } == true
    }

    private static var path: String {
        FileManager.default.temporaryDirectory.appendingPathComponent("netrate-palette-v1.sock").path
    }
    private static func withAddress(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
    private static func configure(_ fd: Int32) {
        var limit = timeval(tv_sec: 0, tv_usec: 600000)
        var yes: Int32 = 1
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, option, &limit, socklen_t(MemoryLayout<timeval>.size))
        }
    }
    private static func writeAll(_ data: Data, _ fd: Int32) -> Bool {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let n = send(fd, base.advanced(by: offset), buffer.count - offset, 0)
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }
    private static func read(_ count: Int, _ fd: Int32) -> Data? {
        guard (1...maximum).contains(count) else { return nil }
        var data = Data(count: count)
        let n = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress, count, MSG_WAITALL) }
        return n == count ? data : nil
    }
    static func request(_ message: Message) async -> Reply {
        await Task.detached(priority: .userInitiated) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return Reply.unavailable }
            defer { close(fd) }
            configure(fd)
            guard withAddress({ connect(fd, $0, $1) }) == 0, verify(fd, peer: identifier)
            else { return .unavailable }
            guard let data = try? JSONEncoder().encode(message), data.count <= maximum, message.fresh
            else { return .refused }
            var length = UInt32(data.count).bigEndian
            guard writeAll(Data(bytes: &length, count: 4), fd), writeAll(data, fd) else { return .refused }
            guard let byte = read(1, fd)?.first, let reply = Reply(rawValue: byte) else { return .unknown }
            return reply
        }.value
    }

    static func listenForHost(_ handle: @escaping @MainActor @Sendable (Message) -> Reply) -> DispatchSourceRead? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var info = stat()
        if lstat(path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK {
            unlink(path)
        }
        guard withAddress({ bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0, listen(fd, 4) == 0 else {
            close(fd)
            return nil
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "netrate.palette"))
        source.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            _ = fcntl(client, F_SETFL, 0)
            configure(client)
            guard verify(client, peer: SleepService.appIdentifier), let prefix = read(4, client),
                  let body = read(prefix.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }, client),
                  let request = try? JSONDecoder().decode(Message.self, from: body), request.fresh else { return }
            let reply = DispatchQueue.main.sync { handle(request) }
            _ = writeAll(Data([reply.rawValue]), client)
        }
        source.setCancelHandler { close(fd); unlink(path) }
        source.resume()
        return source
    }
}
