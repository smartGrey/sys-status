import Foundation

// --raw and --numstat describe the same file pairs in the same order. With -z,
// renamed paths occupy two separate fields, and tabs/newlines in paths are literal.
struct GitTrendChange {
    struct Side {
        let mode: String
        let id: String
        let path: Data
    }

    let old: Side
    let new: Side
    var edits: GitLineTrend.Edits?

    static func batches(_ data: Data) throws -> [String: [Self]] {
        var fields = data.split(separator: 0).makeIterator()
        var field = fields.next()
        var result: [String: [Self]] = [:]
        let invalid = FileToolError("无法解析本地提交差异。")
        while let commit = field {
            let id = String(decoding: commit, as: UTF8.self)
            var changes: [Self] = []
            field = fields.next()
            while let header = field, header.first == 58 {
                let parts = String(decoding: header.dropFirst(), as: UTF8.self).split(separator: " ")
                guard parts.count == 5, let oldPath = fields.next() else { throw invalid }
                let renamed = parts[4].first == "R"
                guard let newPath = renamed ? fields.next() : oldPath else { throw invalid }
                changes.append(Self(old: Side(mode: String(parts[0]), id: String(parts[2]), path: oldPath),
                                    new: Side(mode: String(parts[1]), id: String(parts[3]), path: newPath)))
                field = fields.next()
            }
            for index in changes.indices {
                guard let stat = field else { throw invalid }
                let parts = stat.split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3 else { throw invalid }
                if parts[2].isEmpty {
                    guard fields.next() == changes[index].old.path, fields.next() == changes[index].new.path else { throw invalid }
                } else if parts[2] != changes[index].new.path { throw invalid }
                if let added = Int(String(decoding: parts[0], as: UTF8.self)),
                   let removed = Int(String(decoding: parts[1], as: UTF8.self)) {
                    changes[index].edits = .init(added: added, removed: removed)
                }
                field = fields.next()
            }
            result[id] = changes
        }
        return result
    }
}
