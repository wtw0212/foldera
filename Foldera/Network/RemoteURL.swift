import Foundation

/// Where an SFTP folder lives: `sftp://user@host:port/path`. One endpoint is one SSH connection.
nonisolated struct RemoteEndpoint: Hashable, Sendable, Codable {
    static let defaultPort = 22

    var host: String
    var port: Int
    var username: String

    init(host: String, port: Int = RemoteEndpoint.defaultPort, username: String) {
        // IPv6 addresses have brackets only in URLs.
        self.host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        self.port = port
        self.username = username
    }

    /// Nil unless `url` is an sftp:// address with a host and user name.
    init?(url: URL) {
        guard url.scheme?.lowercased() == "sftp",
              let host = url.host(percentEncoded: false), !host.isEmpty,
              let user = url.user(percentEncoded: false), !user.isEmpty else { return nil }
        self.init(host: host, port: url.port ?? Self.defaultPort, username: user)
    }

    func url(path: String) -> URL {
        var components = URLComponents()
        components.scheme = "sftp"
        // Encoded here because macOS 26 leaves a ":" in `user` as it is, which makes the rest of the name a password.
        components.percentEncodedUser = username.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed)
        components.host = bracketedHost
        if port != Self.defaultPort { components.port = port }
        components.path = RemotePath.normalize(path)
        if let url = components.url { return url }
        // A saved site can hold a host no URL allows, such as "my nas". Connecting reports it; percent-encoded it's always valid.
        components.encodedHost = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        return components.url!
    }

    var root: URL { url(path: "/") }

    /// "user@host", plus the port when it isn't 22.
    var displayName: String {
        port == Self.defaultPort ? "\(username)@\(bracketedHost)" : "\(username)@\(bracketedHost):\(port)"
    }

    /// IPv6 addresses need brackets before a port or a path.
    private var bracketedHost: String { host.contains(":") ? "[\(host)]" : host }

    /// The host:port key used to remember a server's host key.
    var hostKeyID: String { "\(host):\(port)" }
}

/// POSIX paths on the server. Kept separate from `NSString` path APIs, which also rewrite local paths
/// (tilde expansion, /private prefixes) and must not touch remote ones.
nonisolated enum RemotePath {
    static func normalize(_ path: String) -> String {
        if path.isNormalPath { return path } // most are, and looking is far quicker than putting it together again
        var parts: [Substring] = []
        for part in path.pathParts {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    static func join(_ directory: String, _ name: String) -> String {
        normalize(directory + "/" + name)
    }

    static func parent(of path: String) -> String {
        let parent = normalize(path).parentPath
        return parent.isEmpty ? "/" : parent
    }

    static func name(of path: String) -> String {
        let name = normalize(path).lastPathPart
        return name.isEmpty ? "/" : name
    }

    /// True when `path` is `ancestor` or inside it.
    static func isWithin(_ path: String, _ ancestor: String) -> Bool {
        let path = normalize(path), ancestor = normalize(ancestor)
        return ancestor == "/" || (path + "/").utf8.starts(with: (ancestor + "/").utf8)
    }
}

extension Notification.Name {
    static let hiddenFilesChanged = Notification.Name("Foldera.hiddenFilesChanged")
    /// Posted with `userInfo["url"]` when a transfer changes a server folder.
    static let remoteFolderChanged = Notification.Name("FolderaRemoteFolderChanged")
    /// Posted when the user disconnects from a server; userInfo["endpoint"] is its `RemoteEndpoint`.
    static let remoteServerDisconnected = Notification.Name("FolderaRemoteServerDisconnected")
}

nonisolated extension URL {
    /// An sftp:// address handled by Foldera's own SFTP client.
    var isRemote: Bool { scheme?.lowercased() == "sftp" }

    var remoteEndpoint: RemoteEndpoint? { RemoteEndpoint(url: self) }

    /// The path on the server for an sftp:// URL ("/" for the server root).
    var remotePath: String { RemotePath.normalize(path(percentEncoded: false)) }
}
