import Foundation

struct RecentUpdatePackages {
    let file: URL

    var paths: [String] {
        guard let data = try? Data(contentsOf: file),
              let paths = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return paths
    }

    func remember(_ url: URL) throws {
        let path = url.standardizedFileURL.path
        let recent = [path] + paths.filter { $0 != path }.prefix(4)
        try AppDataFile.write(Array(recent), to: file)
    }
}
