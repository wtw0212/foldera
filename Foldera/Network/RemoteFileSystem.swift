import Foundation

/// One item on a remote server.
nonisolated struct RemoteEntry: Hashable, Sendable {
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: Int64?
    let modified: Date?
    let permissions: UInt32?

    var name: String { RemotePath.name(of: path) }
    /// A folder itself, not a link to one.
    var isRealDirectory: Bool { isDirectory && !isSymlink }
}

/// Runs `body` on each item, several at a time: on a slow connection, one at a time waits a round trip for each.
/// After a failure nothing new starts, and it's thrown once what's already running has ended.
@concurrent nonisolated func inParallel<Item: Sendable, Result: Sendable>(
    _ items: [Item], limit: Int = 16, _ body: @escaping @Sendable (Item) async throws -> Result
) async throws -> [Result] {
    try await withThrowingTaskGroup(of: (Int, Result).self) { group in
        var results = [Result?](repeating: nil, count: items.count)
        for (index, item) in items.enumerated() {
            if index >= limit, let (done, result) = try await group.next() { results[done] = result }
            group.addTask { (index, try await body(item)) }
        }
        while let (done, result) = try await group.next() { results[done] = result }
        return results.compactMap(\.self)
    }
}

/// A connected remote file system. `SFTPFileSystem` talks to real servers; tests use a local stand-in.
/// Paths are absolute POSIX paths on the server.
nonisolated protocol RemoteFileSystem: AnyObject, Sendable {
    /// False once the connection has dropped; the next operation reconnects.
    var isConnected: Bool { get async }
    /// The login folder, where a site opens when it has no start folder.
    func home() async throws -> String
    func list(_ path: String) async throws -> [RemoteEntry]
    /// Nil when nothing exists at `path`.
    func entry(at path: String) async throws -> RemoteEntry?
    /// Creates a directory exclusively: an existing file, directory or link must cause an error.
    func makeDirectory(_ path: String, permissions: UInt32?) async throws
    func createFile(_ path: String) async throws
    func rename(_ path: String, to newPath: String) async throws
    func setPermissions(_ permissions: UInt32, at path: String) async throws
    func removeFile(_ path: String) async throws
    func removeDirectory(_ path: String) async throws
    /// Streams a file to `local`, calling `written` with each chunk's size; `written` throws to cancel.
    func download(_ path: String, to local: URL, written: @Sendable (Int) throws -> Void) async throws
    /// Streams `local` to a new or truncated file at `path`.
    func upload(_ local: URL, to path: String, written: @Sendable (Int) throws -> Void) async throws
    func close() async
}

nonisolated extension RemoteFileSystem {
    func makeDirectory(_ path: String) async throws {
        try await makeDirectory(path, permissions: nil)
    }

    /// The item at `path` as its folder lists it, so a symbolic link is reported as a link
    /// (`entry(at:)` follows links). Nil when it doesn't exist.
    func unfollowedEntry(at path: String) async throws -> RemoteEntry? {
        let path = RemotePath.normalize(path)
        guard path != "/" else { return try await entry(at: path) }
        return try await list(RemotePath.parent(of: path)).first { $0.path == path }
    }

    /// A folder and the folders in it, one level at a time from the top, with their items. Linked folders aren't followed.
    func levels(of folder: RemoteEntry, progress: TransferProgress? = nil) async throws -> [[(folder: RemoteEntry, items: [RemoteEntry])]] {
        var levels: [[(folder: RemoteEntry, items: [RemoteEntry])]] = []
        var folders = [folder]
        while !folders.isEmpty {
            let items = try await inParallel(folders) { folder in
                if progress?.isCancelled == true { throw CopyEngine.Cancelled() }
                progress?.setCurrentName(folder.name)
                return try await self.list(folder.path)
            }
            levels.append(Array(zip(folders, items)))
            folders = items.joined().filter(\.isRealDirectory)
        }
        return levels
    }

    /// Deletes files, and folders with everything in them. Symbolic links are removed, never followed.
    func removeRecursively(_ entries: [RemoteEntry]) async throws {
        _ = try await inParallel(entries.filter { !$0.isRealDirectory }) { try await self.removeFile($0.path) }
        for folder in entries where folder.isRealDirectory {
            let levels = try await levels(of: folder)
            _ = try await inParallel(levels.joined().flatMap(\.items).filter { !$0.isRealDirectory }) { try await self.removeFile($0.path) }
            for level in levels.reversed() {
                _ = try await inParallel(level.map(\.folder.path)) { try await self.removeDirectory($0) }
            }
        }
    }

    func removeRecursively(_ entry: RemoteEntry) async throws {
        try await removeRecursively([entry])
    }

    /// Bytes in a file or folder tree.
    func totalSize(_ entry: RemoteEntry, progress: TransferProgress? = nil) async throws -> Int64 {
        if progress?.isCancelled == true { throw CopyEngine.Cancelled() }
        progress?.setCurrentName(entry.name)
        guard entry.isRealDirectory else { return entry.size ?? 0 }
        return try await levels(of: entry, progress: progress).joined().flatMap(\.items)
            .reduce(0) { $0 + ($1.isDirectory ? 0 : $1.size ?? 0) }
    }

    /// "name", "name (2)", … like `FileOperations.uniqueURL`, but on the server.
    func uniquePath(named name: String, in directory: String, copySuffix: Bool = false, reserved: Set<String> = []) async throws -> String {
        func isFree(_ path: String) async throws -> Bool {
            if reserved.contains(RemotePath.name(of: path).lowercased()) { return false }
            return try await entry(at: path) == nil
        }
        let candidate = RemotePath.join(directory, name)
        if try await isFree(candidate) { return candidate }
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        func make(_ base: String) -> String {
            RemotePath.join(directory, ext.isEmpty ? base : "\(base).\(ext)")
        }
        let base = copySuffix ? "\(stem) - Copy" : stem
        if copySuffix, try await isFree(make(base)) { return make(base) }
        var index = 2
        while try await !isFree(make("\(base) (\(index))")) { index += 1 }
        return make("\(base) (\(index))")
    }
}

nonisolated enum RemoteError: LocalizedError, Equatable {
    case notConnected(String)
    case authenticationFailed(String)
    case hostKeyRejected(String)
    case unsupportedKey(String)
    case notFound(String)
    case alreadyExists(String)
    case replacementConflict(String, String)
    case failed(String)

    var errorDescription: String? {
        let language = AppLanguage.saved
        return switch self {
        case .notConnected(let server):
            L10n.format("Foldera couldn’t connect to %@.", language: language, arguments: [server])
        case .authenticationFailed(let server):
            L10n.format("The user name, password or key was not accepted by %@.", language: language, arguments: [server])
        case .hostKeyRejected(let server):
            L10n.format("The connection to %@ was cancelled because its identity wasn’t trusted.", language: language, arguments: [server])
        case .unsupportedKey(let path):
            L10n.format("“%@” isn’t a supported private key. Use an Ed25519, ECDSA or RSA key in OpenSSH or PEM format. PEM keys can’t have a passphrase.", language: language, arguments: [path])
        case .notFound(let name):
            L10n.format("“%@” no longer exists on the server.", language: language, arguments: [name])
        case .alreadyExists(let name):
            L10n.format("An item named “%@” already exists in this location.", language: language, arguments: [name])
        case .replacementConflict(let path, let backup):
            L10n.format("The replacement of “%@” has a conflict. The original is kept at “%@”. Resolve the conflict before reconnecting.",
                        language: language, arguments: [path, backup])
        case .failed(let message):
            message
        }
    }
}
