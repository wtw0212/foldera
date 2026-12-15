import Foundation
import Darwin
import UniformTypeIdentifiers

/// One item inside an archive, as 7-Zip lists it.
nonisolated struct ArchiveEntry: Hashable, Sendable {
    /// The name 7-Zip uses for it, passed back when extracting.
    let rawPath: String
    /// Folders separated by "/", without a leading "/" (the archive's top level is "").
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: Int64?
    let modified: Date?

    var name: String { ArchiveLocation.name(of: path) }
    var parent: String { ArchiveLocation.parent(of: path) }

    /// Drops "/", "." and empty parts. Nil for names that climb out with "..": 7-Zip won't extract
    /// them where they say, so they can't be shown in a folder either.
    static func cleanPath(_ raw: String) -> String? {
        var parts: [Substring] = []
        for part in raw.split(separator: "/", omittingEmptySubsequences: true) where part != "." {
            if part == ".." { return nil }
            parts.append(part)
        }
        let path = parts.joined(separator: "/")
        return path.isEmpty ? nil : path == raw ? raw : path // the same string, so an entry keeps one copy of it
    }
}

/// A folder inside an archive, as a `foldera-archive:` address: the archive's path, with the folder
/// inside it as the fragment ("foldera-archive:/Users/me/Wine.7z#Wine/Notes").
nonisolated struct ArchiveLocation: Hashable, Sendable {
    static let scheme = "foldera-archive"

    /// The archive file.
    let archive: URL
    /// The folder inside it, "" for its top level.
    let path: String

    init(archive: URL, path: String = "") {
        self.archive = URL(fileURLWithPath: archive.standardizedFileURL.path, isDirectory: false)
        self.path = ArchiveEntry.cleanPath(path) ?? ""
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false), components.path.hasPrefix("/") else { return nil }
        self.init(archive: URL(fileURLWithPath: components.path), path: components.fragment ?? "")
    }

    var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.path = archive.path
        if !path.isEmpty { components.fragment = path }
        // Built from a file path and a cleaned folder path, so this can't fail.
        return components.url!
    }

    /// A typed path that goes through an archive file, like "/Users/me/Wine.7z/Wine/Notes": the archive is
    /// the deepest part that exists on disk. Nil when no archive Foldera can browse is on the way.
    static func resolve(_ path: String) -> ArchiveLocation? {
        var prefix = URL(fileURLWithPath: path).standardizedFileURL
        var inside: [String] = []
        while prefix.path != "/" {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: prefix.path, isDirectory: &isDirectory) {
                guard !isDirectory.boolValue, Archives.isBrowsable(prefix) else { return nil }
                return ArchiveLocation(archive: prefix, path: inside.reversed().joined(separator: "/"))
            }
            inside.append(prefix.lastPathComponent)
            prefix = prefix.deletingLastPathComponent()
        }
        return nil
    }

    var isRoot: Bool { path.isEmpty }
    /// The folder's name; the archive's own name at its top level.
    var name: String { isRoot ? archive.lastPathComponent : Self.name(of: path) }
    /// The enclosing folder inside the archive; nil at the top level, whose parent is the archive's folder.
    var parent: ArchiveLocation? { isRoot ? nil : ArchiveLocation(archive: archive, path: Self.parent(of: path)) }

    func child(_ entry: ArchiveEntry) -> ArchiveLocation { ArchiveLocation(archive: archive, path: entry.path) }

    /// Every level from the archive's top level down to this one.
    var ancestors: [ArchiveLocation] {
        var result = [ArchiveLocation(archive: archive)]
        var current = ""
        for part in path.split(separator: "/") {
            current = current.isEmpty ? String(part) : current + "/" + part
            result.append(ArchiveLocation(archive: archive, path: current))
        }
        return result
    }

    /// "Wine.7z › Wine › Notes" style text for alerts and Copy as path: the archive's path, then the inside.
    var displayPath: String { isRoot ? archive.path : archive.path + "/" + path }

    static func name(of path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }
}

nonisolated extension URL {
    /// A folder or item inside an archive, browsed without extracting it.
    var isInArchive: Bool { scheme?.lowercased() == ArchiveLocation.scheme }
    var archiveLocation: ArchiveLocation? { ArchiveLocation(url: self) }
}

/// Identifies an archive revision, including a replacement that keeps the same size and modification date.
nonisolated struct ArchiveSignature: Hashable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let modified: Date
    private let changed: Date

    var cacheKey: String { "\(device):\(inode):\(size):\(modified.timeIntervalSince1970):\(changed.timeIntervalSince1970)" }

    init(_ archive: URL) throws {
        var info = stat()
        guard stat(archive.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        changed = Date(timeIntervalSince1970: Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1_000_000_000)
    }
}

/// Archive listings for browsing, and the passwords typed for them this session (in memory only). A listing is read once
/// and kept, while the archive file is unchanged, as long as a tab holds it and for `keepTime` after that or its last use.
nonisolated final class ArchiveCatalog: @unchecked Sendable {
    static let shared = ArchiveCatalog()

    final class Listing: Sendable {
        fileprivate let key: String
        fileprivate let signature: ArchiveSignature
        /// Every item, including folders that only appear as part of other items' paths, by folder.
        fileprivate let children: [String: [ArchiveEntry]]
        fileprivate let entries: [String: ArchiveEntry]

        fileprivate init(key: String, signature: ArchiveSignature, children: [String: [ArchiveEntry]], entries: [String: ArchiveEntry]) {
            (self.key, self.signature, self.children, self.entries) = (key, signature, children, entries)
        }
    }

    private struct Cached {
        weak var listing: Listing?
        /// The same listing, until it is released.
        var recent: Listing?
        let use: Int
    }

    private let keepTime: TimeInterval
    private let lock = NSLock()
    private var listings: [String: Cached] = [:]
    private var uses = 0
    private var passwords: [String: String] = [:]

    init(keepTime: TimeInterval = 30) { self.keepTime = keepTime }

    /// For a tab to hold while it shows the archive: reading the listing again takes seconds for a large one.
    func listing(of archive: URL) -> Listing? { lock.withLock { listings[archive.standardizedFileURL.path]?.listing } }

    /// Keeps a listing for `keepTime` more. A tab calls this as it leaves the archive: going straight back doesn't read it
    /// again, and a large one isn't freed on the main thread. Nothing happens when the archive has been read again since.
    func keep(_ listing: Listing) {
        let use: Int? = lock.withLock {
            if let current = listings[listing.key]?.listing, current !== listing { return nil }
            uses += 1
            listings[listing.key] = Cached(listing: listing, recent: listing, use: uses)
            return uses
        }
        guard let use else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + keepTime) { [weak self, key = listing.key] in self?.release(key, use: use) }
    }

    /// Lets go of the listing, which is freed unless a tab holds it.
    func release(_ archive: URL) { release(archive.standardizedFileURL.path, use: nil) }

    private func release(_ key: String, use: Int?) {
        let freed = lock.withLock {
            guard let cached = listings[key], use == nil || use == cached.use else { return nil as Listing? }
            listings[key]?.recent = nil
            return cached.recent
        }
        withExtendedLifetime(freed) {} // a large one takes a while to free, so not inside the lock
        lock.withLock { if listings[key]?.listing == nil { listings[key] = nil } }
    }

    func password(for archive: URL) -> String? { lock.withLock { passwords[archive.standardizedFileURL.path] } }

    func setPassword(_ password: String?, for archive: URL) {
        lock.withLock { passwords[archive.standardizedFileURL.path] = password }
    }

    /// The items directly in `location`. Throws `Archives.PasswordRequired` when the names are encrypted
    /// and no (right) password is known yet.
    func children(of location: ArchiveLocation) throws -> [ArchiveEntry] {
        let listing = try self.listing(for: location.archive)
        guard location.isRoot || listing.entries[location.path]?.isDirectory == true else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: location.displayPath])
        }
        return listing.children[location.path] ?? []
    }

    /// Bytes unpacked when extracting `paths` (with everything in the folders among them), or the whole
    /// archive when `paths` is empty. Nil when the listing can't be read, e.g. without its password.
    func unpackedSize(of paths: [String], in archive: URL) -> Int64? {
        guard let listing = try? listing(for: archive) else { return nil }
        let chosen = Set(paths)
        return listing.entries.values.reduce(0) { total, entry in
            guard !entry.isDirectory, let size = entry.size else { return total }
            var path = entry.path
            while !chosen.isEmpty, !chosen.contains(path) {
                path = ArchiveLocation.parent(of: path)
                if path.isEmpty { return total }
            }
            return total + size
        }
    }

    /// The listed item at `path`, if the archive has been read.
    func entry(_ path: String, in archive: URL) -> ArchiveEntry? {
        listing(of: archive)?.entries[path]
    }

    private func listing(for archive: URL) throws -> Listing {
        let key = archive.standardizedFileURL.path
        let signature = try ArchiveSignature(archive)
        let cached = self.listing(of: archive)
        if let cached, cached.signature == signature {
            keep(cached)
            return cached
        }
        let listing = try Self.index(Archives.list(archive, password: password(for: archive)), key: key, signature: signature)
        lock.withLock { listings[key] = nil } // out of date
        keep(listing)
        return listing
    }

    private static func index(_ listed: [ArchiveEntry], key: String, signature: ArchiveSignature) -> Listing {
        var entries = [String: ArchiveEntry](minimumCapacity: listed.count)
        for entry in listed where entries[entry.path] == nil || entry.isDirectory {
            entries[entry.path] = entry
        }
        // Zips often leave folders out and only list the files in them.
        for entry in listed {
            var parent = entry.parent
            // 7-Zip finds the folders of "./a/b.txt" only as "./a".
            let prefix = entry.rawPath.hasSuffix(entry.path) ? entry.rawPath.dropLast(entry.path.count) : ""
            while !parent.isEmpty, entries[parent] == nil {
                entries[parent] = ArchiveEntry(rawPath: prefix + parent, path: parent, isDirectory: true, isSymlink: false, size: nil, modified: nil)
                parent = ArchiveLocation.parent(of: parent)
            }
        }
        var children: [String: [ArchiveEntry]] = [:]
        for entry in entries.values { children[entry.parent, default: []].append(entry) }
        return Listing(key: key, signature: signature, children: children, entries: entries)
    }
}

nonisolated extension FileItem {
    init(archiveEntry entry: ArchiveEntry, in archive: URL) {
        let name = entry.name
        let type = TypeNames.shared(entry.isDirectory ? .folder : UTType(filenameExtension: (name as NSString).pathExtension))
        url = ArchiveLocation(archive: archive, path: entry.path).url
        self.name = name
        isDirectory = entry.isDirectory
        isPackage = false
        isVolume = false
        isHidden = name.hasPrefix(".")
        size = entry.size
        dateModified = entry.modified
        dateCreated = nil
        kind = entry.isDirectory ? "Folder" : type.name
        contentType = type.type
    }
}

/// Listing archive folders for `BrowserTab`, and taking items out of archives to open or copy them.
nonisolated enum ArchiveDirectory {
    /// Where items are taken out to open, copy or preview them; macOS clears the temporary folder over time.
    static let temporaryRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Foldera Archive Items", isDirectory: true)

    static func load(_ url: URL, catalog: ArchiveCatalog = .shared) async throws -> [FileItem] {
        guard let location = url.archiveLocation else { throw CocoaError(.fileReadInvalidFileName) }
        return try await Task.detached(priority: .userInitiated) {
            try catalog.children(of: location).map { FileItem(archiveEntry: $0, in: location.archive) }
        }.value
    }

    /// Extracts items from one archive into a new temporary folder and returns where each one landed.
    /// Throws `Archives.PasswordRequired` until `catalog` knows the right password.
    static func extractToTemporaryFolder(_ urls: [URL], catalog: ArchiveCatalog = .shared,
                                         progress: TransferProgress? = nil, totalBytes: Int64 = 0) throws -> [URL] {
        let locations = urls.compactMap(\.archiveLocation)
        guard let archive = locations.first?.archive else { return [] }
        let folder = temporaryRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            return try extract(locations, from: archive, into: folder, catalog: catalog, progress: progress, totalBytes: totalBytes)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Extracts items (with everything in the folders among them) and returns where each one landed: at its path inside the
    /// archive, in a numbered folder in `folder`. Items this disk can't tell apart ("a.txt" and "A.txt") get different ones.
    /// A folder the archive only implies, with no entry of its own, still brings the items under it.
    static func extract(_ locations: [ArchiveLocation], from archive: URL, into folder: URL, catalog: ArchiveCatalog = .shared,
                        progress: TransferProgress? = nil, totalBytes: Int64 = 0) throws -> [URL] {
        var seen: [String: Int] = [:]
        let numbers = locations.map { location in
            seen[location.path.lowercased(), default: 0] += 1
            return seen[location.path.lowercased()]!
        }
        for number in Set(numbers).sorted() {
            let names = zip(locations, numbers).filter { $1 == number }.map { catalog.entry($0.0.path, in: archive)?.rawPath ?? $0.0.path }
            try Archives.extract(archive, into: folder.appendingPathComponent(String(number)), password: catalog.password(for: archive), entries: names,
                                 progress: progress, totalBytes: totalBytes)
        }
        return zip(locations, numbers).map { folder.appendingPathComponent("\($1)/\($0.path)") }
    }

    /// Extracts items into `folder` through a staging folder, keeping both when names clash. Returns what was added.
    static func extractKeepingBoth(_ locations: [ArchiveLocation], from archive: URL, into folder: URL, catalog: ArchiveCatalog = .shared,
                                   progress: TransferProgress? = nil, totalBytes: Int64 = 0) throws -> [URL] {
        let fm = FileManager.default
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        defer { try? fm.removeItem(at: staging) }
        let items = try extract(locations, from: archive, into: staging, catalog: catalog, progress: progress, totalBytes: totalBytes)
        return try Archives.publishExtractedItems(items, into: folder, progress: progress)
    }
}
