import AppKit
import Darwin

/// File system mutations. Long-running work runs off the main actor.
nonisolated enum FileOperations {
    /// Includes dangling symlinks, which fileExists(atPath:) follows and misses.
    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// Creates a new regular file without replacing a file, directory or dangling symlink.
    static func createFileExclusively(at url: URL) throws -> FileHandle {
        try requirePaths(url)
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Only source directories contain destinations; source symlinks are copied as links.
    /// Compares directory locations, including symlinked parents and filesystem aliases.
    static func contains(_ source: URL, _ directory: URL) -> Bool {
        guard source.isFileURL, directory.isFileURL else { return false }
        var sourceInfo = stat()
        guard lstat(source.path, &sourceInfo) == 0, sourceInfo.st_mode & S_IFMT == S_IFDIR else { return false }
        var ancestor = directory.resolvingSymlinksInPath().standardizedFileURL
        while true {
            var info = stat()
            if stat(ancestor.path, &info) == 0, info.st_dev == sourceInfo.st_dev, info.st_ino == sourceInfo.st_ino { return true }
            let parent = ancestor.deletingLastPathComponent().standardizedFileURL
            if parent.path == ancestor.path { return false }
            ancestor = parent
        }
    }

    /// The same folder on disk, also when one path goes through a link or is spelled in another case.
    static func isSameDirectory(_ a: URL, _ b: URL) -> Bool {
        var first = stat(), second = stat()
        guard stat(a.path, &first) == 0, stat(b.path, &second) == 0 else { return a == b }
        return first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    static func rejectCopyIntoSource(_ source: URL, to destination: URL) throws {
        var info = stat()
        // Copying a symlink copies the link itself; only an actual source directory is traversed.
        guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
        if contains(source, destination.deletingLastPathComponent()) {
            throw OperationError.invalidDestination(destination.path)
        }
    }

    /// The C functions that copy and move would take an empty path, or one with a NUL in it, for another item.
    static func requirePaths(_ urls: URL...) throws {
        for url in urls where !url.isFileURL || url.path.isEmpty || url.path(percentEncoded: false).contains("\0") {
            throw OperationError.invalidName(url.lastPathComponent)
        }
    }

    /// Moves without replacing a racing destination; reports a surviving copy if deletion fails.
    static func moveItem(_ source: URL, to destination: URL, progress: TransferProgress = TransferProgress(), baseBytes: Int64 = 0, allowRename: Bool = true, fileManager: FileManager = .default) throws {
        try requirePaths(source, destination)
        try rejectCopyIntoSource(source, to: destination)
        if allowRename, try renameExclusively(source, to: destination) { return }
        try CopyEngine.copy(source, to: destination, progress: progress, baseBytes: baseBytes)
        do {
            if progress.isCancelled { throw CopyEngine.Cancelled() }
            // Recursive removal may partially succeed, so keep the complete destination on failure.
            try fileManager.removeItem(at: source)
        } catch {
            throw FileChange.Failure(cause: error, remaining: .moveCleanupPending(source: source, completeCopy: destination))
        }
    }

    /// Returns false when a copy is needed. Never falls back to a check followed by plain rename.
    static func renameExclusively(_ source: URL, to destination: URL) throws -> Bool {
        guard canRename(source, to: destination) else { return false }
        if renameatx_np(AT_FDCWD, source.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        if code == ENOTSUP { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    static func supportsExclusiveRename(in directory: URL) -> Bool {
        (try? directory.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey]).volumeSupportsExclusiveRenaming) == true
    }

    static func canRename(_ source: URL, to destination: URL) -> Bool {
        let parent = destination.deletingLastPathComponent()
        return sameVolume(source, parent) && supportsExclusiveRename(in: parent)
    }

    /// Also true for two items on the same server.
    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        if a.isRemote || b.isRemote { return a.remoteEndpoint != nil && a.remoteEndpoint == b.remoteEndpoint }
        let key = URLResourceKey.volumeIdentifierKey
        guard let va = try? a.resourceValues(forKeys: [key]).volumeIdentifier,
              let vb = try? b.resourceValues(forKeys: [key]).volumeIdentifier else { return false }
        return va.isEqual(vb)
    }

    enum OperationError: LocalizedError, Equatable {
        case invalidName(String)
        case alreadyExists(String)
        case invalidDestination(String)

        var errorDescription: String? {
            switch self {
            case .invalidName(let name): L10n.format("“%@” is not a valid file name.", language: .saved, arguments: [name])
            case .alreadyExists(let name): L10n.format("An item named “%@” already exists in this location.", language: .saved, arguments: [name])
            case .invalidDestination: L10n.text("The destination folder is a subfolder of the source folder.", language: .saved)
            }
        }
    }

    static func newFolder(in directory: URL) throws -> URL {
        let destination = uniqueURL(named: "New folder", in: directory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        return destination
    }

    static func newTextDocument(in directory: URL) throws -> URL {
        while true {
            let destination = uniqueURL(named: "New Text Document.txt", in: directory)
            do {
                try createFileExclusively(at: destination).close()
                return destination
            } catch let error as POSIXError where error.code == .EEXIST {
                continue // something else just took that name
            }
        }
    }

    static func rename(_ url: URL, to newName: String) throws -> URL {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isItemName, !trimmed.contains(":") else { throw OperationError.invalidName(newName) }
        let destination = url.deletingLastPathComponent().appendingPathComponent(trimmed)
        if destination == url { return url }
        // Allow case-only renames on case-insensitive volumes.
        let caseOnly = nameKey(trimmed) == nameKey(url.lastPathComponent)
        if !caseOnly && FileManager.default.fileExists(atPath: destination.path) {
            throw OperationError.alreadyExists(trimmed)
        }
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }

    /// Returns where the item is in the Trash, if the system says.
    static func moveToTrash(_ url: URL, fileManager: FileManager = .default) throws -> URL? {
        var trashed: NSURL?
        try fileManager.trashItem(at: url, resultingItemURL: &trashed)
        return trashed as URL?
    }

    /// Moves items to the Trash and returns where each one went, for undo.
    @discardableResult
    static func trash(_ urls: [URL]) throws -> [(original: URL, trashed: URL)] {
        var pairs: [(original: URL, trashed: URL)] = []
        do {
            for url in contentsFirst(urls.map(\.normalizedFileURL)) {
                if let trashed = try moveToTrash(url) { pairs.append((url, trashed)) }
            }
            return pairs
        } catch {
            throw FileChange.Failure(cause: error, remaining: .trashed(pairs))
        }
    }

    /// Equal for names a disk that ignores case takes for the same one: "a" and "A", but also "ß" and "SS", or "ς" and "σ",
    /// which stay different in small letters.
    static func nameKey(_ name: String) -> String { name.folding(options: .caseInsensitive, locale: nil) }

    /// True when `path` is somewhere inside one of `folders`, which are keys (see `nameKey`) of whole paths.
    static func isInside(_ path: String, _ folders: Set<String>) -> Bool {
        var folder = nameKey(path).parentPath
        while !folder.isEmpty, !folders.contains(folder) { folder = folder.parentPath }
        return !folder.isEmpty
    }

    /// Search results can hold a folder and items inside it. Moving the folder first would take those along, so they go first.
    /// Takes normalized URLs: another spelling of a path would hide that it is inside a chosen folder.
    static func contentsFirst(_ urls: [URL]) -> [URL] {
        let chosen = Set(urls.map { nameKey($0.path) })
        guard urls.contains(where: { isInside($0.path, chosen) }) else { return urls }
        return urls.sorted { $0.pathComponents.count > $1.pathComponents.count }
    }

    /// The names to try for a new item, in order: "name", "name (2)", …, or "name", "name - Copy", "name - Copy (2)", … when
    /// `copySuffix` is set. They never run out.
    static func candidateNames(_ name: String, copySuffix: Bool = false) -> some Sequence<String> {
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let base = copySuffix ? "\(stem) - Copy" : stem
        let end = ext.isEmpty ? "" : ".\(ext)"
        let first = copySuffix ? [name, base + end] : [name]
        return (0...).lazy.map { $0 < first.count ? first[$0] : "\(base) (\($0 - first.count + 2))\(end)" }
    }

    /// A free URL in `directory` (see `candidateNames`). `reserved` holds the keys (see `nameKey`) of names that are taken
    /// although nothing has them yet.
    static func uniqueURL(named name: String, in directory: URL, copySuffix: Bool = false, reserved: Set<String> = []) -> URL {
        let free = candidateNames(name, copySuffix: copySuffix).first {
            !reserved.contains(nameKey($0)) && !exists(directory.appendingPathComponent($0))
        }
        return directory.appendingPathComponent(free!)
    }
}
