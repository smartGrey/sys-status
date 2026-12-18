import Foundation
import Darwin

struct DesktopFile: Equatable, Sendable {
    struct Revision: Equatable, Sendable {
        let seconds: Int
        let nanos: Int
        let size: Int64
    }

    let url: URL
    let stamp: DesktopStamp
    let revision: Revision
    init(_ url: URL, expected: DesktopStamp? = nil) throws {
        self.url = url.standardizedFileURL
        // Read identity and content revision in one fresh stat. URL resource values may be cached.
        let info = try DesktopStamp.attributes(self.url)
        stamp = DesktopStamp(info)
        revision = Revision(seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec, size: info.st_size)
        if let expected, stamp != expected { throw DesktopError("“\(url.lastPathComponent)”已被替换，请刷新后重试") }
    }
    func verify(checkContents: Bool = false) throws {
        let current = try DesktopFile(url, expected: stamp)
        if (checkContents || stamp.regular) && current.revision != revision {
            throw DesktopError("“\(url.lastPathComponent)”已更改，操作已停止")
        }
    }

    static func existing(_ url: URL) throws -> DesktopFile? {
        do { return try DesktopFile(url) } catch let error as POSIXError where error.code == .ENOENT { return nil }
    }
}

struct DesktopChange: Sendable {
    enum Kind: String, Codable, Sendable { case move, copy, trash, create }
    let kind: Kind
    let source: DesktopFile?
    let result: DesktopFile
    let previous: DesktopFile?
    let originalParent: DesktopFile?
}

struct DesktopJournal: Codable {
    let action: String
    let source: URL?
    var destination: URL?
    var displaced: URL?
    var staging: URL?
    var completed: [URL]?
    var remaining: [URL]?

    var locations: [URL] { [source, destination, displaced, staging].compactMap { $0 } + (remaining ?? []) }
}

/// Only one batch is allowed at a time. All filesystem calls run off the UI thread.
/// The journal is informational on restart. Never replay a destructive operation.
struct DesktopFileOperations: Sendable {
    let journal: URL
    var desktopRoot: URL = .desktopDirectory
    var trash: @Sendable (URL) throws -> URL = { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        guard let result else { throw DesktopError("文件已移入废纸篓，但系统未提供恢复路径") }
        return result as URL
    }

    static func validate(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            name != ".", name != "..", !name.contains("/"), !name.contains(":"), !name.utf8.contains(0)
        else { throw DesktopError("请使用有效名称，不含 / 或 :") }
    }

    static func suggest(_ url: URL, folder: Bool) throws -> URL {
        let ext = folder ? "" : url.pathExtension
        let base = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        for suffix in 2...10000 {
            let candidate = url.deletingLastPathComponent().appendingPathComponent(
                base + " \(suffix)" + (ext.isEmpty ? "" : "." + ext))
            if try DesktopFile.existing(candidate) == nil { return candidate }
        }
        throw DesktopError("请手动输入其他名称")
    }

    func pending() throws -> DesktopJournal? {
        do { return try JSONDecoder().decode(DesktopJournal.self, from: Data(contentsOf: journal)) } catch let error
            as CocoaError where error.code == .fileReadNoSuchFile
        { return nil }
    }

    func finish() throws {
        // This is the assistant's private log, never a user-supplied file.
        try FileManager.default.removeItem(at: journal)
    }

    func checkFinderRecord(_ url: URL) throws {
        guard DesktopIndex.isFinderRecord(url.lastPathComponent) else { return }
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        guard try DesktopStamp(parent) != DesktopStamp(desktopRoot) else {
            throw DesktopError("无法更改桌面的访达布局记录")
        }
    }

    private func begin(_ record: DesktopJournal) throws {
        // Covers incoming replacements, outgoing moves and undo, even for stale selections.
        for url in record.locations { try checkFinderRecord(url) }
        guard try pending() == nil else { throw DesktopError("请先检查上次未完成的文件操作") }
        try AppDataFile.write(record, to: journal)
    }

    private func move(_ file: DesktopFile, to destination: URL) throws {
        try file.verify()
        // A concurrent create must fail the move. Never use rename() or a copy/delete fallback.
        let result = renamex_np(file.url.path, destination.path, UInt32(RENAME_EXCL))
        guard result == 0 else {
            let code = errno
            if code == EEXIST { throw DesktopError("目标名称已被占用，未覆盖文件") }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private func trashed(_ file: DesktopFile, record: inout DesktopJournal) throws -> DesktopFile {
        try file.verify()
        let target = try trash(file.url)
        // Trash may be write-only under macOS privacy controls. Record the returned path before stat.
        if record.displaced == file.url { record.displaced = target } else { record.destination = target }
        try AppDataFile.write(record, to: journal)
        return try DesktopFile(target, expected: file.stamp)
    }

    func discard(_ file: DesktopFile) throws -> DesktopChange {
        let parent = try DesktopFile(file.url.deletingLastPathComponent())
        try file.verify()
        var record = DesktopJournal(action: "移到废纸篓", source: file.url, destination: nil)
        try begin(record)
        let result = try trashed(file, record: &record)
        try finish()
        return .init(
            kind: .trash, source: file, result: result, previous: nil,
            originalParent: parent)
    }

    func makeFolder(named name: String, in parent: DesktopFile) throws -> DesktopChange {
        try Self.validate(name)
        try parent.verify()
        let target = parent.url.appendingPathComponent(name)
        guard try DesktopFile.existing(target) == nil else { throw DesktopError("已有同名项目") }
        try begin(.init(action: "新建文件夹", source: nil, destination: target))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let result = try DesktopFile(target)
        try finish()
        return .init(
            kind: .create, source: nil, result: result, previous: nil,
            originalParent: nil)
    }

    func transfer(
        _ file: DesktopFile, into folder: DesktopFile, name: String,
        copy: Bool, replacing old: DesktopFile? = nil
    ) throws -> DesktopChange {
        try Self.validate(name)
        try file.verify()
        try folder.verify()
        guard folder.stamp.folder, file.stamp.regular || file.stamp.folder || file.stamp.mode == S_IFLNK else {
            throw DesktopError("此项目请使用访达处理")
        }
        let parent = try DesktopFile(file.url.deletingLastPathComponent())
        let destination = folder.url.appendingPathComponent(name)
        guard file.url.path != destination.path, copy || file.stamp.device == folder.stamp.device else {
            throw DesktopError("不能移动到原位置或跨卷移动")
        }
        if file.stamp.folder {
            let root = file.url.resolvingSymlinksInPath().path + "/"
            let target = folder.url.resolvingSymlinksInPath().path + "/"
            guard !target.hasPrefix(root), file.stamp.device == parent.stamp.device else {
                throw DesktopError("无法将磁盘或文件夹移入自身")
            }
        }
        let current = try DesktopFile.existing(destination)
        guard current == old else { throw DesktopError("目标文件已变化，请重新确认") }
        if let old {
            guard old.stamp.regular, file.stamp.regular, file.stamp != old.stamp else {
                throw DesktopError("仅支持替换不同的普通文件")
            }
        }
        let staging = copy ? folder.url.appendingPathComponent(".netrate-incoming-" + UUID().uuidString) : nil
        let backup = old.map { previous in
            let prefix = "替换前-" + UUID().uuidString.prefix(8) + "-"
            let original = previous.url.lastPathComponent
            let suffix = original.utf8.count <= 225 ? original : String(original.unicodeScalars.suffix(40))
            return folder.url.appendingPathComponent(prefix + suffix)
        }
        var record = DesktopJournal(
            action: copy ? "拷贝" : "移动", source: file.url, destination: destination,
            displaced: backup, staging: staging)
        try begin(record)
        var displaced: DesktopFile?
        var published: DesktopFile?
        do {
            let incoming: DesktopFile
            if let staging {
                try FileManager.default.copyItem(at: file.url, to: staging)
                incoming = try DesktopFile(staging)
                try file.verify()
            } else {
                incoming = file
            }
            try folder.verify()
            if let old, let backup {
                try move(old, to: backup)
                displaced = try DesktopFile(backup, expected: old.stamp)
            }
            try move(incoming, to: destination)
            let result = try DesktopFile(destination, expected: incoming.stamp)
            published = result
            if let displaced {
                let saved = try trashed(displaced, record: &record)
                try finish()
                return .init(
                    kind: copy ? .copy : .move, source: file, result: result, previous: saved,
                    originalParent: parent)
            }
            try finish()
            return .init(
                kind: copy ? .copy : .move, source: file, result: result, previous: nil,
                originalParent: parent)
        } catch {
            // Roll back only identities we still own, without replacing concurrent edits.
            if let displaced, (try? displaced.verify()) != nil {
                if let published { try? move(published, to: staging ?? file.url) }
                try? move(displaced, to: destination)
            }
            // Clear the log only on a verified full rollback. A failed lookup is not proof of absence.
            do {
                try file.verify()
                let current = try DesktopFile.existing(destination)
                let staged = try staging.flatMap { try DesktopFile.existing($0) }
                if current == old && staged == nil { try finish() }
            } catch { /* Leave the on-disk record for manual review. */  }
            throw error
        }
    }

    func undo(_ change: DesktopChange) throws {
        try change.result.verify(checkContents: true)
        let current = change.result.url
        try change.previous?.verify()
        if change.kind == .move || change.kind == .trash {
            try change.originalParent?.verify()
            guard let original = change.source, try DesktopFile.existing(original.url) == nil else {
                throw DesktopError("原位置已被占用，未执行撤销")
            }
        }
        if change.kind == .create, try !FileManager.default.contentsOfDirectory(atPath: current.path).isEmpty {
            throw DesktopError("文件夹已有内容，未执行撤销")
        }
        var record = DesktopJournal(
            action: "撤销", source: current, destination: change.source?.url, displaced: change.previous?.url)
        try begin(record)
        switch change.kind {
        case .move, .trash:
            if let source = change.source { try move(change.result, to: source.url) }
        case .copy, .create:
            _ = try trashed(change.result, record: &record)
        }
        if let previous = change.previous { try move(previous, to: current) }
        try finish()
    }
}

extension DesktopFileOperations {
    static func copyName(_ file: DesktopFile) throws -> String {
        let ext = file.stamp.folder ? "" : file.url.pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        let base = String(file.url.lastPathComponent.dropLast(suffix.count))
        for n in 1...10000 {
            let name = base + " 副本" + (n == 1 ? "" : " \(n)") + suffix
            if try DesktopFile.existing(file.url.deletingLastPathComponent().appendingPathComponent(name)) == nil {
                return name
            }
        }
        throw DesktopError("无法为副本分配名称")
    }

    func erase(_ file: DesktopFile, desktop: DesktopFile) throws {
        try eraseBatch([file], desktop: desktop)
    }

    func eraseBatch(_ files: [DesktopFile], desktop: DesktopFile) throws {
        let identities = try DesktopErasure.preflight(files, desktop: desktop)
        var record = DesktopJournal(action: "彻底删除", source: nil, completed: [], remaining: files.map(\.url))
        try begin(record)
        for file in files {
            try DesktopErasure.walk(file, desktop: desktop, expected: identities)
            record.completed?.append(file.url)
            record.remaining?.removeFirst()
            try AppDataFile.write(record, to: journal)
        }
        try finish()
    }
}

/// Descent is relative to open directories. Never resolve a link or enter a mounted filesystem.
enum DesktopErasure {
    static func check(_ file: DesktopFile, desktop: DesktopFile) throws {
        try desktop.verify()
        guard !DesktopIndex.isFinderRecord(file.url.lastPathComponent) else {
            throw DesktopError("无法删除桌面的访达布局记录")
        }
        guard desktop.stamp.folder, file.url.deletingLastPathComponent().standardizedFileURL.path == desktop.url.path,
            desktop.stamp.device == file.stamp.device
        else { throw DesktopError("只允许删除桌面项目") }
        try file.verify(checkContents: true)
    }

    struct Entry: Sendable, Equatable {
        let stamp: DesktopStamp
        let mtime: Int
        let nanos: Int
        let size: Int64
        init(_ stat: stat) {
            stamp = DesktopStamp(stat)
            mtime = stat.st_mtimespec.tv_sec
            nanos = stat.st_mtimespec.tv_nsec
            size = stat.st_size
        }
    }

    @discardableResult static func preflight(_ files: [DesktopFile], desktop: DesktopFile) throws -> [String: Entry] {
        var checked = [String: Entry]()
        for f in files {
            let tree = try walk(f, desktop: desktop, expected: nil)
            for (path, entry) in tree { checked[path] = entry }
        }
        return checked
    }

    @discardableResult static func walk(_ file: DesktopFile, desktop: DesktopFile, expected: [String: Entry]?) throws
        -> [String: Entry]
    {
        try check(file, desktop: desktop)
        var collected = [String: Entry]()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(desktop.url.path, flags)
        guard root >= 0 else { throw DirectoryFiles.systemError() }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, DesktopStamp(info) == desktop.stamp else { throw DesktopError("桌面目录已更改") }

        func visit(_ parent: Int32, _ name: String, path: String, rootStamp: DesktopStamp? = nil) throws {
            var item = stat()
            guard fstatat(parent, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else { throw DirectoryFiles.systemError() }
            let stamp = DesktopStamp(item)
            guard stamp.device == desktop.stamp.device, rootStamp == nil || stamp == rootStamp else {
                throw DesktopError("项目已变化或包含挂载盘，已停止")
            }
            if let expected {
                guard expected[path] == Entry(item) else { throw DesktopError("目录内容已变化，已停止删除") }
            } else {
                collected[path] = Entry(item)
            }
            if stamp.folder {
                let fd = openat(parent, name, flags)
                guard fd >= 0 else { throw DirectoryFiles.systemError() }
                guard let stream = fdopendir(fd) else { close(fd); throw DirectoryFiles.systemError() }
                defer { closedir(stream) }
                var dir = stat()
                guard fstat(fd, &dir) == 0, DesktopStamp(dir) == stamp else { throw DesktopError("目录已更改") }
                while true {
                    errno = 0
                    guard let entry = readdir(stream) else {
                        if errno != 0 { throw DirectoryFiles.systemError() }
                        break
                    }
                    guard
                        let child = withUnsafeBytes(
                            of: &entry.pointee.d_name,
                            { raw in
                                String(validatingCString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
                            })
                    else { throw DesktopError("文件名无法识别") }
                    if child != "." && child != ".." { try visit(fd, child, path: path + "/" + child) }
                }
            }
            guard expected != nil else { return }
            var current = stat()
            guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0, DesktopStamp(current) == stamp else {
                throw DesktopError("删除前项目发生了变化")
            }
            guard unlinkat(parent, name, stamp.folder ? AT_REMOVEDIR : 0) == 0 else { throw DirectoryFiles.systemError() }
        }
        try visit(root, file.url.lastPathComponent, path: file.url.lastPathComponent, rootStamp: file.stamp)
        return collected
    }
}
