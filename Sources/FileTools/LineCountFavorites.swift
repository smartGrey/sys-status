import Foundation

struct LineCountFavorite: Codable, Equatable {
    let id: UUID
    let url: URL
    private let bookmark: Data
    private static let volumeKeys: Set<URLResourceKey> = [.volumeURLKey, .volumeUUIDStringKey]

    init(url: URL, id: UUID = UUID()) throws {
        self.id = id
        self.url = url
        bookmark = try url.bookmarkData(options: .withoutImplicitSecurityScope, includingResourceValuesForKeys: Self.volumeKeys)
    }

    struct Resolution {
        let original: LineCountFavorite
        let url: URL
        let stale: Bool

        var needsUpdate: Bool { stale || url.path != original.url.path }
    }

    func resolve() throws -> Resolution {
        var stale = false
        let target = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                             relativeTo: nil, bookmarkDataIsStale: &stale)
        return Resolution(original: self, url: target, stale: stale)
    }

    // A manually picked item may have moved since it was favorited. Inspect only bookmarks
    // from its own volume, using cached volume metadata without contacting other drives.
    static func match(_ selected: URL, in entries: [Self]) -> Resolution? {
        guard !entries.isEmpty else { return nil }
        let selectedVolume = try? selected.resourceValues(forKeys: volumeKeys)
        let selectedPath = selected.standardizedFileURL.path
        let selectedID = try? selected.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        for entry in entries {
            let cached = URL.resourceValues(forKeys: volumeKeys, fromBookmarkData: entry.bookmark)
            let sameVolume: Bool
            if let lhs = selectedVolume?.volumeUUIDString, let rhs = cached?.volumeUUIDString { sameVolume = lhs == rhs }
            else { sameVolume = selectedVolume?.volume != nil && selectedVolume?.volume == cached?.volume }
            guard sameVolume || entry.url.path == selected.path, let resolved = try? entry.resolve() else { continue }
            if resolved.url.standardizedFileURL.path == selectedPath { return resolved }
            if let selectedID, let otherID = try? resolved.url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
               selectedID.isEqual(otherID) { return resolved }
        }
        return nil
    }

    static func menuTitles(for entries: [Self]) -> [UUID: String] {
        var titles: [UUID: String] = [:]
        for (name, group) in Dictionary(grouping: entries, by: { $0.url.lastPathComponent }) {
            if group.count == 1 {
                titles[group[0].id] = name
                continue
            }
            var suffixes: [UUID: [String]] = [:]
            var counts: [String: Int] = [:]
            for entry in group {
                let parents = entry.url.deletingLastPathComponent().pathComponents
                let paths = parents.indices.map { NSString.path(withComponents: Array(parents.suffix($0 + 1))) }
                suffixes[entry.id] = paths
                for path in paths { counts[path, default: 0] += 1 }
            }
            for entry in group {
                let paths = suffixes[entry.id] ?? []
                let parent = paths.first { counts[$0] == 1 } ?? entry.url.deletingLastPathComponent().path
                titles[entry.id] = name + " — " + parent
            }
        }
        return titles
    }
}

struct LineCountFavorites {
    let file: URL
    private(set) var entries: [LineCountFavorite]

    init(file: URL) {
        self.file = file
        entries = (try? Self.read(file)) ?? []
    }

    private static func read(_ file: URL) throws -> [LineCountFavorite] {
        do { return try JSONDecoder().decode([LineCountFavorite].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    mutating func store(_ entry: LineCountFavorite) throws {
        try update { entries in
            if let index = entries.firstIndex(where: { $0.id == entry.id }) { entries[index] = entry }
            else { entries.append(entry) }
        }
    }

    mutating func remove(_ id: UUID) throws {
        try update { $0.removeAll { $0.id == id } }
    }

    private mutating func update(_ change: (inout [LineCountFavorite]) -> Void) throws {
        // A read or write error must not replace the user's existing collection with an empty list.
        var updated = try Self.read(file)
        change(&updated)
        try AppDataFile.write(updated, to: file)
        entries = updated
    }
}
