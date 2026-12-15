import Citadel
import Crypto
import Darwin
import Foundation
import NIOCore
import NIOSSH
import Synchronization

/// How to sign in to an SFTP server.
nonisolated enum SFTPCredentials: Sendable {
    case password(String)
    /// A private key file (see `SSHPrivateKey` for the formats) and its passphrase, if it has one.
    case privateKey(Data, path: String, passphrase: String?)
}

/// An SFTP session over one SSH connection, built on Citadel.
/// Citadel's client types aren't Sendable; they are thread-safe because every call hops to their NIO
/// event loop, and each file handle is used by one task at a time.
nonisolated final class SFTPFileSystem: RemoteFileSystem, @unchecked Sendable {
    /// Reads are requested in chunks this size; OpenSSH's sftp-server serves up to 256 KB per request.
    static let chunkSize = 64 * 1024
    /// Citadel splits writes at 32,000 bytes (swift-nio-ssh#99), so uploads send requests of that size.
    static let writeSize = 32_000
    /// Requests kept in flight, like OpenSSH's sftp: waiting for each reply limits a transfer to one chunk per round trip.
    /// Files copied at the same time share them: one file alone already keeps the connection busy, and each request
    /// holds its data in memory, with several copies on the way.
    static let pipelineDepth = 32
    /// The SSH channel window, which caps how much a download can have in flight. NIOSSH defaults to 128 KB.
    static let windowSize = 1 << 22

    nonisolated(unsafe) private let client: SSHClient
    private let sftp: SFTPClient
    private let filesInTransit = Atomic(0)

    /// The requests a file may have in flight now; the others' share grows as files finish.
    private var pipelineShare: Int { Self.share(of: filesInTransit.load(ordering: .relaxed)) }
    static func share(of files: Int) -> Int { max(1, pipelineDepth / max(1, files)) }

    private init(client: SSHClient, sftp: SFTPClient) {
        self.client = client
        self.sftp = sftp
    }

    /// Connects and starts the SFTP subsystem. `hostKey` decides whether to trust the server's key.
    static func connect(
        to endpoint: RemoteEndpoint,
        credentials: SFTPCredentials,
        hostKey: SSHHostKeyValidator,
        timeout: Duration = .seconds(15)
    ) async throws -> SFTPFileSystem {
        // Parse the key up front so a bad key or missing passphrase is reported before connecting.
        let signIns = try signIns(for: endpoint.username, credentials)
        // An RSA key has one sign-in per signature algorithm. Citadel gives a login a single try, so each
        // one the server refuses is retried on a fresh connection with the next.
        for (index, signIn) in signIns.enumerated() {
            do {
                return try await connect(to: endpoint, signIn: signIn, hostKey: hostKey, timeout: timeout)
            } catch RemoteError.authenticationFailed where index < signIns.count - 1 {
                continue
            }
        }
        throw RemoteError.authenticationFailed(endpoint.displayName)
    }

    private static func connect(
        to endpoint: RemoteEndpoint,
        signIn: @escaping @Sendable () -> SSHAuthenticationMethod,
        hostKey: SSHHostKeyValidator,
        timeout: Duration
    ) async throws -> SFTPFileSystem {
        var settings = SSHClientSettings(
            host: endpoint.host,
            port: endpoint.port,
            authenticationMethod: signIn,
            hostKeyValidator: hostKey
        )
        settings.connectTimeout = .milliseconds(Int64(timeout.components.seconds * 1000))
        settings.protocolOptions = [.maximumPacketSize(windowSize)]
        let client: SSHClient
        do {
            client = try await SSHClient.connect(to: settings)
        } catch is InvalidHostKey {
            throw RemoteError.hostKeyRejected(endpoint.displayName)
        } catch let error as SSHClientError {
            if case .allAuthenticationOptionsFailed = error { throw RemoteError.authenticationFailed(endpoint.displayName) }
            throw RemoteError.notConnected(endpoint.displayName)
        } catch is HostKeyRejected {
            throw RemoteError.hostKeyRejected(endpoint.displayName)
        } catch {
            if Self.isAuthenticationFailure(error) { throw RemoteError.authenticationFailed(endpoint.displayName) }
            // Refused, unreachable or timed out: NIO's own descriptions aren't meant for people.
            throw RemoteError.notConnected(endpoint.displayName)
        }
        do {
            return SFTPFileSystem(client: client, sftp: try await client.openSFTP())
        } catch {
            try? await client.close()
            throw RemoteError.failed(L10n.format("%@ doesn’t offer SFTP.", language: .saved, arguments: [endpoint.displayName]))
        }
    }

    /// Thrown by Foldera's host key prompt when the user declines the server.
    struct HostKeyRejected: Error {}

    private static func isAuthenticationFailure(_ error: Error) -> Bool {
        String(describing: error).localizedCaseInsensitiveContains("authentication")
    }

    /// The sign-ins to try, in order; each builds a fresh method, as Citadel asks for one per connection attempt.
    private static func signIns(for user: String, _ credentials: SFTPCredentials) throws -> [@Sendable () -> SSHAuthenticationMethod] {
        switch credentials {
        case .password(let password):
            return [{ .passwordBased(username: user, password: password) }]
        case .privateKey(let data, let path, let passphrase):
            guard let text = String(data: data, encoding: .utf8) else { throw RemoteError.unsupportedKey(path) }
            let decryption = passphrase.flatMap { $0.isEmpty ? nil : Data($0.utf8) }
            let keys: [NIOSSHPrivateKey]
            do {
                keys = try SSHPrivateKey.privateKeys(text, passphrase: decryption)
            } catch let error as KeyNeedsPassphrase {
                throw error
            } catch {
                // Includes a wrong passphrase, which shows up as an unreadable key.
                throw RemoteError.unsupportedKey(path)
            }
            return keys.map { key in
                nonisolated(unsafe) let key = key
                return { SSHPrivateKey.authenticationMethod(username: user, key: key) }
            }
        }
    }

    /// The key is encrypted and no passphrase was given.
    struct KeyNeedsPassphrase: Error {}

    // MARK: RemoteFileSystem

    var isConnected: Bool { client.isConnected && sftp.isActive }

    func home() async throws -> String {
        try await translate { try await self.sftp.getRealPath(atPath: ".") }
    }

    func list(_ path: String) async throws -> [RemoteEntry] {
        let names = try await translate(path) { try await self.sftp.listDirectory(atPath: path) }
        var entries = names.flatMap(\.components).filter { Self.isChildName($0.filename) }
            .map { Self.entry(RemotePath.join(path, $0.filename), $0.attributes, longname: $0.longname) }
        // Links show what they point to, like Finder; deleting still removes only the link.
        let links = entries.indices.filter { entries[$0].isSymlink }
        let targets = try await inParallel(links.map { entries[$0].path }) { try? await self.entry(at: $0) }
        for (index, target) in zip(links, targets) {
            guard let target else { continue }
            entries[index] = RemoteEntry(path: target.path, isDirectory: target.isDirectory, isSymlink: true,
                                         size: target.size, modified: target.modified, permissions: target.permissions)
        }
        return entries
    }

    /// A name with "/" isn't an item of the folder: a broken or hostile server could send Delete or a download
    /// elsewhere with "../x", or back to the same folder forever.
    static func isChildName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    func entry(at path: String) async throws -> RemoteEntry? {
        do {
            return Self.entry(path, try await sftp.getAttributes(at: path), longname: "")
        } catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile {
            return nil
        } catch {
            throw Self.translated(error, path: path)
        }
    }

    func makeDirectory(_ path: String, permissions: UInt32?) async throws {
        try await translate(path) {
            var attributes = SFTPFileAttributes()
            attributes.permissions = permissions
            try await self.sftp.createDirectory(atPath: path, attributes: attributes)
        }
    }

    func setPermissions(_ permissions: UInt32, at path: String) async throws {
        try await translate(path) {
            var attributes = SFTPFileAttributes()
            attributes.permissions = permissions
            try await self.sftp.setAttributes(at: path, to: attributes)
        }
    }

    func createFile(_ path: String) async throws {
        try await translate(path) {
            nonisolated(unsafe) let file = try await self.sftp.openFile(filePath: path, flags: [.write, .create, .forceCreate])
            try await file.close()
        }
    }

    func rename(_ path: String, to newPath: String) async throws {
        try await translate(path) { try await self.sftp.rename(at: path, to: newPath) }
    }

    func removeFile(_ path: String) async throws {
        try await translate(path) { try await self.sftp.remove(at: path) }
    }

    func removeDirectory(_ path: String) async throws {
        try await translate(path) { try await self.sftp.rmdir(at: path) }
    }

    func download(_ path: String, to local: URL, written: @Sendable (Int) throws -> Void) async throws {
        nonisolated(unsafe) let file = try await translate(path) { try await self.sftp.openFile(filePath: path, flags: .read) }
        let handle: FileHandle
        do {
            handle = try FileOperations.createFileExclusively(at: local)
        } catch {
            try? await file.close()
            throw error // An occupied destination is not ours to remove.
        }
        defer { try? handle.close() }
        filesInTransit.add(1, ordering: .relaxed)
        defer { filesInTransit.subtract(1, ordering: .relaxed) }
        var reads: [Task<ByteBuffer, Error>] = []
        do {
            let knownSize = try? await file.readAttributes().size
            var next: UInt64 = 0, offset: UInt64 = 0, length = Self.chunkSize
            while true {
                // Ask ahead up to the known size; past it, one read at a time confirms the end.
                while reads.count < (knownSize.map { next < $0 } ?? true ? pipelineShare : 1) {
                    let start = next, size = UInt32(length)
                    reads.append(Task { try await file.read(from: start, length: size) })
                    next += UInt64(length)
                }
                let read = reads.removeFirst()
                var chunk = try await translate(path) { try await read.value }
                guard chunk.readableBytes > 0, let bytes = chunk.readBytes(length: chunk.readableBytes) else {
                    // The end. A file growing meanwhile can still have answered later reads, but what's between is missing.
                    for later in reads { _ = try? await later.value }
                    break
                }
                try handle.write(contentsOf: bytes)
                offset += UInt64(bytes.count)
                try written(bytes.count)
                if bytes.count < length {
                    // A short read: drop what was asked after it and continue from here. Some servers never send more
                    // than 32 KB at once; asking for that from now on keeps this from happening at every chunk.
                    for later in reads { _ = try? await later.value }
                    reads.removeAll()
                    next = offset
                    length = max(bytes.count, 32 * 1024)
                }
            }
            let attributes = try? await file.readAttributes()
            try? await file.close()
            if let modified = attributes?.accessModificationTime?.modificationTime {
                let time = timeval(tv_sec: Int(modified.timeIntervalSince1970), tv_usec: 0)
                var times = [time, time]
                _ = futimes(handle.fileDescriptor, &times)
            }
        } catch {
            // Let reads already sent finish before the handle closes, as uploads do.
            for read in reads { _ = try? await read.value }
            try? await file.close()
            var owned = stat(), current = stat()
            if fstat(handle.fileDescriptor, &owned) == 0, lstat(local.path, &current) == 0,
               owned.st_dev == current.st_dev, owned.st_ino == current.st_ino {
                _ = unlink(local.path)
            }
            throw error
        }
    }

    func upload(_ local: URL, to path: String, written: @Sendable (Int) throws -> Void) async throws {
        let handle = try FileHandle(forReadingFrom: local)
        defer { try? handle.close() }
        nonisolated(unsafe) let file = try await translate(path) {
            try await self.sftp.openFile(filePath: path, flags: [.write, .create, .truncate])
        }
        filesInTransit.add(1, ordering: .relaxed)
        defer { filesInTransit.subtract(1, ordering: .relaxed) }
        var writes: [(size: Int, task: Task<Void, Error>)] = []
        do {
            var offset: UInt64 = 0
            var finished = false
            while !finished || !writes.isEmpty {
                while !finished, writes.count < pipelineShare {
                    guard let data = try handle.read(upToCount: Self.writeSize), !data.isEmpty else {
                        finished = true
                        break
                    }
                    let start = offset
                    writes.append((data.count, Task { try await file.write(ByteBuffer(bytes: data), at: start) }))
                    offset += UInt64(data.count)
                }
                guard !writes.isEmpty else { break }
                let write = writes.removeFirst()
                try await translate(path) { try await write.task.value }
                try written(write.size)
            }
            if let modified = (try? local.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                try? await file.setAttributes(to: SFTPFileAttributes(accessModificationTime: .init(accessTime: modified, modificationTime: modified)))
            }
            try await translate(path) { try await file.close() }
        } catch {
            // Let requests already sent finish before the handle closes.
            for write in writes { _ = try? await write.task.value }
            try? await file.close()
            throw error
        }
    }

    func close() async {
        try? await sftp.close()
        try? await client.close()
    }

    // MARK: Helpers

    private static func entry(_ path: String, _ attributes: SFTPFileAttributes, longname: String) -> RemoteEntry {
        let type = attributes.permissions.map { $0 & 0o170000 }
        let isDirectory = type.map { $0 == 0o040000 } ?? longname.hasPrefix("d")
        let isSymlink = type.map { $0 == 0o120000 } ?? longname.hasPrefix("l")
        return RemoteEntry(
            path: path,
            isDirectory: isDirectory,
            isSymlink: isSymlink,
            size: attributes.size.map { Int64(clamping: $0) },
            modified: attributes.accessModificationTime?.modificationTime,
            permissions: attributes.permissions
        )
    }

    private func translate<T>(_ path: String = "", _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            throw Self.translated(error, path: path)
        }
    }

    /// SFTP status codes become readable errors; everything else keeps its own description.
    private static func translated(_ error: Error, path: String) -> Error {
        if error is CopyEngine.Cancelled || error is RemoteError || error is CocoaError { return error }
        let name = RemotePath.name(of: path)
        if let status = error as? SFTPMessage.Status {
            switch status.errorCode {
            case .noSuchFile: return RemoteError.notFound(name)
            case .permissionDenied:
                return RemoteError.failed(L10n.format("You don’t have permission to access “%@” on the server.", language: .saved, arguments: [name]))
            default:
                return RemoteError.failed(status.message.isEmpty ? String(describing: status.errorCode) : status.message)
            }
        }
        if let error = error as? SFTPError, case .errorStatus(let status) = error {
            return translated(status, path: path)
        }
        return RemoteError.failed(L10n.text("The connection to the server was lost.", language: .saved))
    }
}
