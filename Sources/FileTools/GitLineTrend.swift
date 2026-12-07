import Darwin
import Foundation

struct GitLineTrend: Sendable {
    struct Repository: Sendable {
        let root: URL
        let checkedOut: String?
        let branches: [String]
    }

    struct Point: Sendable {
        let date: Date
        let lines: Int
        let delta: Int?
    }

    private struct Commit {
        let id: String
        let date: Date
    }

    private struct Blob: Hashable {
        let id: String
        let candidate: ProjectText.Candidate

        init?(mode: Substring, id: Substring, path: Data) throws {
            guard mode.hasPrefix("100") else { return nil }
            guard let path = String(data: path, encoding: .utf8) else { throw unavailable }
            guard let candidate = ProjectText.candidate(for: path) else { return nil }
            self.id = String(id)
            self.candidate = candidate
        }
    }

    private static let unavailable = FileToolError("提交趋势暂不可用。")
    private static let batchSize = 100
    private let root: URL
    let branch: String
    let commitCount: Int?
    let isShallow: Bool
    private(set) var points: [Point] = [] // Newest first, following first parents.
    private(set) var isIncomplete = false
    private var next: String?
    private var nextTotal: Int?
    private var counts: [Blob: Int] = [:]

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
        var trend = Self(root: repository.root, branch: branch, commitCount: total, isShallow: isShallow, next: head)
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
                               "--no-notes", "--no-show-signature", "-z", "--format=%H%x09%ct",
                               "--end-of-options", start, "--"])
        let commits = log.data.split(separator: 0).compactMap { record -> Commit? in
            let fields = String(decoding: record, as: UTF8.self).split(separator: "\t")
            guard fields.count == 2, let time = Int64(fields[1]) else { return nil }
            return Commit(id: String(fields[0]), date: Date(timeIntervalSince1970: TimeInterval(time)))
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
                total += try count(mode: fields[0], id: fields[2], path: record[(tab + 1)...], using: reader)
            }
        }

        let pairs = zip(commits, commits.dropFirst()).map { ($0.id, $1.id) }
        let diffArguments = ["diff-tree", "-r", "--raw", "-z", "--no-color", "--no-abbrev", "--no-renames", "--no-ext-diff",
                             "--no-textconv", "--always"]
        var differences: [String: [Data]] = [:]
        var batchOK = true
        if !pairs.isEmpty {
            let input = Data(pairs.map { "\($0.0) \($0.1)\n" }.joined().utf8)
            let diff = try git.run(diffArguments + ["--stdin"], input: input)
            batchOK = diff.ok
            if batchOK {
                var child: String?
                var records = diff.data.split(separator: 0).makeIterator()
                while let record = records.next() {
                    if record.first == 58 {
                        guard let child, let path = records.next() else { throw Self.unavailable }
                        differences[child, default: []].append(record)
                        differences[child, default: []].append(path)
                    } else {
                        let id = String(decoding: record, as: UTF8.self)
                        child = id
                        differences[id] = []
                    }
                }
            }
        }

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
                points.append(Point(date: commit.date, lines: total, delta: isRoot ? total : nil))
                isIncomplete = !isRoot
                return
            }
            do {
                let records: [Data]
                if batchOK {
                    guard let changes = differences[commit.id] else { throw Self.unavailable }
                    records = changes
                } else {
                    // A missing tree in a partial clone must not discard the preceding valid pages.
                    let diff = try git.run(diffArguments + ["--no-commit-id", pairs[index].1, commit.id])
                    guard diff.ok else { throw Self.unavailable }
                    records = diff.data.split(separator: 0)
                }
                var delta = 0
                var changes = records.makeIterator()
                while let header = changes.next() {
                    try Task.checkCancellation()
                    let fields = String(decoding: header, as: UTF8.self).dropFirst().split(separator: " ")
                    guard header.first == 58, fields.count == 5, let path = changes.next() else { throw Self.unavailable }
                    let old = try count(mode: fields[0], id: fields[2], path: path, using: reader)
                    let new = try count(mode: fields[1], id: fields[3], path: path, using: reader)
                    delta += new - old
                }
                guard total >= delta else { throw Self.unavailable }
                points.append(Point(date: commit.date, lines: total, delta: delta))
                total -= delta
            } catch {
                try Task.checkCancellation()
                points.append(Point(date: commit.date, lines: total, delta: nil))
                isIncomplete = true
                return
            }
        }
        if commits.count > Self.batchSize {
            next = commits[Self.batchSize].id
            nextTotal = total
        }
    }

    private mutating func count(mode: Substring, id: Substring, path: Data, using reader: GitTrendBlobReader) throws -> Int {
        guard let blob = try Blob(mode: mode, id: id, path: path) else { return 0 }
        if let cached = counts[blob] { return cached }
        let lines = try reader.count(blob.id, candidate: blob.candidate)
        counts[blob] = lines
        return lines
    }
}

private struct GitTrendCommands {
    let root: URL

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

    func count(_ id: String, candidate: ProjectText.Candidate) throws -> Int {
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
        let lines = try TextLines.count(read: readBlob, includeHeader: { ProjectText.include(header: $0, candidate: candidate) })
        while remaining > 0 { _ = try readBlob(64 * 1024) }
        guard try read(1).first == 10 else { throw unavailable }
        return lines ?? 0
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
