import Darwin
import Foundation

struct GitLineTrend: Sendable {
    struct Repository: Sendable {
        let root: URL
        let checkedOut: String?
        let branches: [String]
    }

    struct Edits: Equatable, Sendable {
        var added: Int
        var removed: Int
        var delta: Int { added - removed }
    }

    struct Point: Sendable {
        let id: String
        let author: String
        let subject: String
        let date: Date
        let lines: Int
        let edits: Edits?
        var delta: Int? { edits?.delta }
    }

    private struct Commit {
        let id: String
        let author: String
        let subject: String
        let date: Date

        func point(lines: Int, edits: Edits?) -> Point {
            Point(id: id, author: author, subject: subject, date: date, lines: lines, edits: edits)
        }
    }

    private struct Blob: Hashable {
        let id: String
        let candidate: ProjectText.Candidate

        init?(mode: String, id: String, path: Data) throws {
            guard mode.hasPrefix("100") else { return nil }
            guard let path = String(data: path, encoding: .utf8) else { throw unavailable }
            guard let candidate = ProjectText.candidate(for: path) else { return nil }
            self.id = id
            self.candidate = candidate
        }
    }

    private static let unavailable = FileToolError("提交趋势暂不可用。")
    private static let batchSize = 100
    private let root: URL
    let branch: String
    let commitLinks: GitCommitLinks?
    let commitCount: Int?
    let isShallow: Bool
    private(set) var points: [Point] = [] // Newest first, following first parents.
    private(set) var isIncomplete = false
    private var next: String?
    private var nextTotal: Int?
    private var counts: [Blob: TextLines.Measurement] = [:]

    static func inspect(_ root: URL) throws -> Repository {
        let git = GitTrendCommands(root: root)
        let refs = try git.run(["for-each-ref", "--format=%(refname)", "refs/heads/"])
        guard refs.ok else { throw unavailable }
        let prefix = "refs/heads/"
        var branches = String(decoding: refs.data, as: UTF8.self).split(separator: "\n")
            .map { String($0.dropFirst(prefix.count)) }
        let reference = try git.run(["symbolic-ref", "--quiet", "HEAD"])
        let name = String(decoding: reference.data, as: UTF8.self).trimmingCharacters(in: .newlines)
        if reference.ok, name.hasPrefix(prefix), let index = branches.firstIndex(of: String(name.dropFirst(prefix.count))) {
            let checkedOut = branches.remove(at: index)
            return Repository(root: root, checkedOut: checkedOut, branches: [checkedOut] + branches)
        }
        return Repository(root: root, checkedOut: nil, branches: branches)
    }

    static func load(in repository: Repository, branch: String) throws -> Self {
        guard repository.branches.contains(branch) else { throw unavailable }
        let git = GitTrendCommands(root: repository.root)
        let revision = try git.run(["rev-parse", "--verify", "--end-of-options", "refs/heads/\(branch)^{commit}"])
        guard revision.ok else { throw unavailable }
        let head = String(decoding: revision.data, as: UTF8.self).trimmingCharacters(in: .newlines)
        let count = try git.run(["rev-list", "--first-parent", "--count", head, "--"])
        let shallow = try git.run(["rev-parse", "--is-shallow-repository"])
        let total = count.ok ? Int(String(decoding: count.data, as: UTF8.self).trimmingCharacters(in: .newlines)) : nil
        let isShallow = String(decoding: shallow.data, as: UTF8.self).trimmingCharacters(in: .newlines) == "true"
        let links = try git.commitLinks(for: branch)
        var trend = Self(root: repository.root, branch: branch, commitLinks: links, commitCount: total, isShallow: isShallow, next: head)
        while trend.next != nil {
            do { try trend.readBatch() }
            catch {
                try Task.checkCancellation()
                guard !trend.points.isEmpty else { throw error }
                trend.isIncomplete = true
                break
            }
        }
        trend.counts.removeAll()
        return trend
    }

    private mutating func readBatch() throws {
        guard let start = next else { return }
        let git = GitTrendCommands(root: root)
        let log = try git.run(["log", "--first-parent", "--max-count=\(Self.batchSize + 1)", "--no-color",
                               "--no-notes", "--no-show-signature", "--encoding=UTF-8", "-z", "--format=%H%x00%ct%x00%an%x00%s",
                               "--end-of-options", start, "--"])
        var fields = log.data.split(separator: 0, omittingEmptySubsequences: false).dropLast().makeIterator()
        var commits: [Commit] = []
        while let id = fields.next() {
            guard let timestamp = fields.next(), let time = Int64(String(decoding: timestamp, as: UTF8.self)),
                  let author = fields.next(), let subject = fields.next() else { throw Self.unavailable }
            commits.append(Commit(id: String(decoding: id, as: UTF8.self), author: String(decoding: author, as: UTF8.self),
                                  subject: String(decoding: subject, as: UTF8.self), date: Date(timeIntervalSince1970: Double(time))))
        }
        guard commits.first?.id == start else { throw Self.unavailable }

        let reader = try GitTrendBlobReader(git)
        defer { reader.close() }
        var total: Int
        if let nextTotal {
            total = nextTotal
        } else {
            let tree = try git.run(["ls-tree", "-r", "-z", start])
            guard tree.ok else { throw Self.unavailable }
            total = 0
            for record in tree.data.split(separator: 0) {
                try Task.checkCancellation()
                guard let tab = record.firstIndex(of: 9) else { throw Self.unavailable }
                let fields = String(decoding: record[..<tab], as: UTF8.self).split(separator: " ")
                guard fields.count == 3 else { throw Self.unavailable }
                let blob = try Blob(mode: String(fields[0]), id: String(fields[2]), path: record[(tab + 1)...])
                total += try measurement(of: blob, using: reader).lines
            }
        }

        let pairs = zip(commits, commits.dropFirst()).map { ($0.id, $1.id) }
        let diffArguments = ["diff-tree", "-r", "--raw", "--numstat", "-z", "--no-color", "--no-abbrev",
                             "--find-renames", "--no-ext-diff", "--no-textconv", "--always", "--stdin"]
        func differences(_ pairs: [(String, String)]) throws -> [String: [GitTrendChange]]? {
            let input = Data(pairs.map { "\($0.0) \($0.1)\n" }.joined().utf8)
            let diff = try git.run(diffArguments, input: input)
            return diff.ok ? try GitTrendChange.batches(diff.data) : nil
        }
        let batch = pairs.isEmpty ? [:] : try differences(pairs)

        next = nil
        nextTotal = nil
        for (index, commit) in commits.prefix(Self.batchSize).enumerated() {
            try Task.checkCancellation()
            guard index < pairs.count else {
                // Shallow history omits parents from traversal, even when the commit declares one.
                let object = try git.run(["cat-file", "commit", commit.id])
                let headers = object.data.split(separator: 10, omittingEmptySubsequences: false)
                    .prefix(while: { !$0.isEmpty })
                let isRoot = log.ok && object.ok && !headers.contains { $0.starts(with: "parent ".utf8) }
                points.append(commit.point(lines: total, edits: isRoot ? Edits(added: total, removed: 0) : nil))
                isIncomplete = !isRoot
                return
            }
            do {
                // A missing tree must not discard the preceding valid commits.
                guard let changes = try (batch ?? differences([pairs[index]]))?[commit.id] else { throw Self.unavailable }
                var edits = Edits(added: 0, removed: 0)
                for change in changes {
                    try Task.checkCancellation()
                    let file = try fileEdits(change, using: reader)
                    edits.added += file.added
                    edits.removed += file.removed
                }
                guard total >= edits.delta else { throw Self.unavailable }
                points.append(commit.point(lines: total, edits: edits))
                total -= edits.delta
            } catch {
                try Task.checkCancellation()
                points.append(commit.point(lines: total, edits: nil))
                isIncomplete = true
                return
            }
        }
        if commits.count > Self.batchSize {
            next = commits[Self.batchSize].id
            nextTotal = total
        }
    }

    private mutating func fileEdits(_ change: GitTrendChange, using reader: GitTrendBlobReader) throws -> Edits {
        let old = try Blob(mode: change.old.mode, id: change.old.id, path: change.old.path)
        let new = try Blob(mode: change.new.mode, id: change.new.id, path: change.new.path)
        if old == new { return Edits(added: 0, removed: 0) }
        let before = try measurement(of: old, using: reader)
        let after = try measurement(of: new, using: reader)
        if before.lines == 0 || after.lines == 0 { return Edits(added: after.lines, removed: before.lines) }
        if old?.id == new?.id { return Edits(added: 0, removed: 0) }
        if before.gitLineCompatible, after.gitLineCompatible, let edits = change.edits,
           edits.delta == after.lines - before.lines { return edits }

        // Git can classify eligible text as binary, or count different line endings.
        guard let old, let new else { throw Self.unavailable }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let from = directory.appending(path: "before"), to = directory.appending(path: "after")
        try TextLines.normalizedForDiff(reader.contents(old.id)).write(to: from)
        try TextLines.normalizedForDiff(reader.contents(new.id)).write(to: to)
        let comparison = try GitTrendCommands(root: directory).run(["diff", "--no-index", "--numstat", "--text",
            "--no-ext-diff", "--no-textconv", "--", from.path, to.path])
        if comparison.ok && comparison.data.isEmpty { return Edits(added: 0, removed: 0) }
        // --no-index returns 1 for a valid difference.
        let fields = comparison.data.split(separator: 9, maxSplits: 2)
        guard fields.count == 3, let added = Int(String(decoding: fields[0], as: UTF8.self)),
              let removed = Int(String(decoding: fields[1], as: UTF8.self)),
              added - removed == after.lines - before.lines else { throw Self.unavailable }
        return Edits(added: added, removed: removed)
    }

    private mutating func measurement(of blob: Blob?, using reader: GitTrendBlobReader) throws -> TextLines.Measurement {
        let empty = TextLines.Measurement(lines: 0, gitLineCompatible: true)
        guard let blob else { return empty }
        if let cached = counts[blob] { return cached }
        let value = try reader.withBlob(blob.id) { read in
            try TextLines.measure(read: read, includeHeader: { ProjectText.include(header: $0, candidate: blob.candidate) })
        } ?? empty
        counts[blob] = value
        return value
    }
}

private struct GitTrendCommands {
    let root: URL

    func commitLinks(for branch: String) throws -> GitCommitLinks? {
        func output(_ arguments: [String]) throws -> String? {
            let result = try run(arguments)
            guard result.ok else { return nil }
            return String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        let remotes = try output(["remote"])?.components(separatedBy: "\n").filter { !$0.isEmpty } ?? []
        guard !remotes.isEmpty else { return nil }
        let upstream = try output(["config", "--get", "branch.\(branch).remote"])
        let name: String
        if let upstream, remotes.contains(upstream) { name = upstream }
        else if remotes.contains("origin") { name = "origin" }
        else if remotes.count == 1 { name = remotes[0] }
        else { return nil }
        return try output(["remote", "get-url", "--", name]).flatMap(GitCommitLinks.init(remote:))
    }

    func process(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--no-lazy-fetch", "--no-optional-locks", "--no-replace-objects",
                             "-c", "core.fsmonitor=false", "-C", root.path] + arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_ALLOW_PROTOCOL"] = ""
        process.environment = environment
        process.standardError = FileHandle.nullDevice
        return process
    }

    func run(_ arguments: [String], input: Data? = nil) throws -> (data: Data, ok: Bool) {
        try Task.checkCancellation()
        let process = process(arguments)
        let output = Pipe()
        process.standardOutput = output
        let inputFile = input == nil ? nil : tmpfile()
        defer { if let inputFile { fclose(inputFile) } }
        if let input {
            guard let inputFile else { throw DirectoryFiles.systemError() }
            let file = FileHandle(fileDescriptor: fileno(inputFile), closeOnDealloc: false)
            try file.write(contentsOf: input)
            try file.seek(toOffset: 0)
            process.standardInput = file
        }
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        var data = Data()
        while true {
            try Task.checkCancellation()
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        process.waitUntilExit()
        return (data, process.terminationStatus == 0)
    }
}

private final class GitTrendBlobReader {
    private let process: Process
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private let unavailable = FileToolError("无法读取本地提交对象。")

    init(_ git: GitTrendCommands) throws {
        process = git.process(["cat-file", "--batch"])
        process.standardInput = input
        process.standardOutput = output
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw DirectoryFiles.systemError()
        }
        try process.run()
    }

    func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    func contents(_ id: String) throws -> Data {
        try withBlob(id) { read in
            var data = Data()
            while true {
                let chunk = try read(64 * 1024)
                if chunk.isEmpty { return data }
                data.append(chunk)
            }
        }
    }

    func withBlob<T>(_ id: String, _ consume: ((Int) throws -> Data) throws -> T) throws -> T {
        try Task.checkCancellation()
        try input.fileHandleForWriting.write(contentsOf: Data("\(id)\n".utf8))
        while !buffer.contains(10) {
            guard buffer.count < 256 else { throw unavailable }
            try fill()
        }
        guard let end = buffer.firstIndex(of: 10) else { throw unavailable }
        let fields = String(decoding: buffer[..<end], as: UTF8.self).split(separator: " ")
        buffer = buffer[(end + 1)...]
        guard fields.count == 3, fields[0] == id, fields[1] == "blob",
              let size = Int(fields[2]), size >= 0 else { throw unavailable }

        var remaining = size
        func readBlob(_ limit: Int) throws -> Data {
            let length = min(limit, remaining)
            remaining -= length
            return try read(length)
        }
        let value = try consume(readBlob)
        while remaining > 0 { _ = try readBlob(64 * 1024) }
        guard try read(1).first == 10 else { throw unavailable }
        return value
    }

    private func fill() throws {
        try Task.checkCancellation()
        let data = output.fileHandleForReading.availableData
        guard !data.isEmpty else { throw unavailable }
        buffer.append(data)
    }

    private func read(_ length: Int) throws -> Data {
        while buffer.count < length { try fill() }
        let end = buffer.startIndex + length
        let result = buffer[..<end]
        buffer = buffer[end...]
        return result
    }
}
