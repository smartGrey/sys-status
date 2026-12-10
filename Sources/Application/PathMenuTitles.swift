import Foundation

enum PathMenuTitles {
    static func titles(for urls: [URL]) -> [URL: String] {
        var titles: [URL: String] = [:]
        for (name, group) in Dictionary(grouping: urls, by: { $0.lastPathComponent }) {
            if group.count == 1 {
                titles[group[0]] = name
                continue
            }
            var suffixes: [URL: [String]] = [:]
            var counts: [String: Int] = [:]
            for entry in group {
                let parents = entry.deletingLastPathComponent().pathComponents
                let paths = parents.indices.map { NSString.path(withComponents: Array(parents.suffix($0 + 1))) }
                suffixes[entry] = paths
                for path in paths { counts[path, default: 0] += 1 }
            }
            for entry in group {
                let paths = suffixes[entry] ?? []
                let parent = paths.first { counts[$0] == 1 } ?? entry.deletingLastPathComponent().path
                titles[entry] = name + " — " + parent
            }
        }
        return titles
    }
}
