import Foundation

/// A web destination derived solely from a repository's local Git configuration.
struct GitCommitLinks: Sendable {
    private let commits: URL

    init?(remote: String) {
        let parts: URLComponents?
        if remote.contains("://") {
            parts = URLComponents(string: remote)
        } else {
            // SCP-style SSH remotes use host:path in place of an absolute URL.
            guard let colon = remote.firstIndex(of: ":"), !remote[..<colon].contains("/") else { return nil }
            parts = URLComponents(string: "ssh://" + remote[..<colon] + "/" + remote[remote.index(after: colon)...])
        }
        guard let parts, let scheme = parts.scheme?.lowercased(), ["ssh", "https", "http", "git"].contains(scheme),
              let host = parts.host?.lowercased() else { return nil }
        var web = URLComponents()
        web.scheme = "https"
        let route: String
        switch host {
        case "github.com", "ssh.github.com": web.host = "github.com"; route = "commit"
        case "gitlab.com", "altssh.gitlab.com": web.host = "gitlab.com"; route = "-/commit"
        case "bitbucket.org", "altssh.bitbucket.org": web.host = "bitbucket.org"; route = "commits"
        case "gitee.com": web.host = host; route = "commit"
        default: return nil
        }
        var path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix(".git") { path.removeLast(4) }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 2, segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        web.path = "/" + path + "/" + route
        guard let url = web.url else { return nil }
        commits = url
    }

    func url(for id: String) -> URL { commits.appending(path: id) }
}
