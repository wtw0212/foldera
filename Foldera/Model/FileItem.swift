import Foundation
import UniformTypeIdentifiers

nonisolated struct FileItem: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let isPackage: Bool
    let isVolume: Bool
    let isHidden: Bool
    let size: Int64?
    let dateModified: Date?
    let dateCreated: Date?
    let kind: String
    let contentType: UTType?

    var id: URL { url }

    /// Folders the explorer navigates into instead of opening (packages such as .app open like files).
    var isNavigable: Bool { isDirectory && !isPackage }

    @MainActor var localizedKind: String {
        isNavigable ? L10n.text("Folder") : L10n.text(kind)
    }

    /// Only what the list shows. The type's name comes from `contentType` (see `TypeNames`): asking each
    /// file for its localized type description, or for a localized name, is the slowest part of a listing.
    static let resourceKeys: [URLResourceKey] = [
        .nameKey, .isDirectoryKey, .isPackageKey, .isVolumeKey, .isHiddenKey,
        .fileSizeKey, .contentModificationDateKey, .creationDateKey, .contentTypeKey,
    ]
    private static let resourceKeySet = Set(resourceKeys)

    init(url: URL) {
        let values = try? url.resourceValues(forKeys: Self.resourceKeySet)
        let name = values?.name ?? url.lastPathComponent
        self.url = url.normalizedFileURL
        self.name = name
        self.isDirectory = values?.isDirectory ?? false
        self.isPackage = values?.isPackage ?? false
        self.isVolume = values?.isVolume ?? false
        self.isHidden = values?.isHidden ?? name.hasPrefix(".")
        self.size = isDirectory && !isPackage ? nil : values?.fileSize.map(Int64.init)
        self.dateModified = values?.contentModificationDate
        self.dateCreated = values?.creationDate
        let type = TypeNames.shared(values?.contentType)
        self.contentType = type.type
        self.kind = isDirectory && !isPackage ? "Folder" : type.name
    }

    /// An item on a server or inside an archive, of which only this much is known.
    init(url: URL, listedAs name: String, isDirectory: Bool, size: Int64?, modified: Date?) {
        let type = TypeNames.shared(isDirectory ? .folder : UTType(filenameExtension: (name as NSString).pathExtension))
        self.url = url
        self.name = name
        self.isDirectory = isDirectory
        self.isPackage = false
        self.isVolume = false
        self.isHidden = name.hasPrefix(".")
        self.size = isDirectory ? nil : size
        self.dateModified = modified
        self.dateCreated = nil
        self.kind = isDirectory ? "Folder" : type.name
        self.contentType = type.type
    }

    /// Name shown in the list; extensions are hidden like Windows unless the user turns them on.
    func title(showExtensions: Bool) -> String {
        if showExtensions || isNavigable { return name }
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty ? name : stem
    }
}

nonisolated extension URL {
    /// Standardized file URL without a trailing slash, so URLs for the same item always compare equal
    /// (directory listings add a trailing slash to folders; URLs we build do not).
    var normalizedFileURL: URL {
        // First, as this runs for every item of a folder, and looking at the scheme for the others takes a while.
        guard isFileURL else {
            if isRemote, let endpoint = remoteEndpoint { return endpoint.url(path: remotePath) }
            return archiveLocation?.url ?? self // itself for, e.g., the "This Mac" page
        }
        // Standardizing was the slowest part of listing a folder, so skip it for paths it wouldn't change.
        // It also shortens the links in /private.
        let path = path
        if !path.hasPrefix("/private"), path.isNormalPath { return URL(fileURLWithPath: path, isDirectory: false) }
        var standard = self
        if path.lastPathPart.isItemName, path.pathParts.contains("..") {
            // With ".." in the path, standardizing would also follow a link at the end, and Delete would get what it points to.
            standard = deletingLastPathComponent().standardizedFileURL.appendingPathComponent(path.lastPathPart, isDirectory: false)
        }
        return URL(fileURLWithPath: standard.standardizedFileURL.path, isDirectory: false)
    }
}

/// Paths as text. These work on bytes: to Swift, "/" and an accent after it are one character, but to a disk, a server and
/// an archive that "/" still ends one name and starts the next.
nonisolated extension String {
    /// The names in a path, without empty ones.
    var pathParts: [Substring] { utf8.split(separator: UInt8(ascii: "/")).map { Substring($0) } }

    /// What follows the last "/".
    var lastPathPart: String {
        guard let slash = utf8.lastIndex(of: UInt8(ascii: "/")) else { return self }
        return String(self[utf8.index(after: slash)...])
    }

    /// What comes before the last "/": "" for a name on its own, and for an item of "/".
    var parentPath: String {
        guard let slash = utf8.lastIndex(of: UInt8(ascii: "/")) else { return "" }
        return String(self[..<slash])
    }

    /// Can name an item directly in a folder: "../x" leads elsewhere, and "." back to the same folder.
    var isItemName: Bool {
        !isEmpty && self != "." && self != ".." && !utf8.contains { $0 == UInt8(ascii: "/") || $0 == 0 }
    }

    /// Absolute, with no empty, "." or ".." part, other than "/" itself.
    var isNormalPath: Bool {
        var path = self
        // Every item of a folder is checked, and reading the bytes through `utf8` takes ten times as long.
        return path.withUTF8 { bytes in
            guard bytes.first == UInt8(ascii: "/") else { return false }
            var length = 0, dots = 0
            for byte in bytes.dropFirst() {
                if byte == UInt8(ascii: "/") {
                    if length == dots, length < 3 { return false }
                    (length, dots) = (0, 0)
                } else {
                    length += 1
                    if byte == UInt8(ascii: ".") { dots += 1 }
                }
            }
            return length != dots || length > 2
        }
    }
}

/// Types and their localized names ("PNG image", "Swift Source"), looked up once per type and shared by every item,
/// which saves the per-file lookup and a copy per file. For types it doesn't know well, such as .docx, the system makes
/// a new `UTType` for every file, each with its own copy of the type's name in every language.
nonisolated enum TypeNames {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: (type: UTType, name: String)] = [:]

    static func shared(_ type: UTType?) -> (type: UTType?, name: String) {
        guard let type else { return (nil, "File") }
        let identifier = type.identifier
        if let cached = lock.withLock({ known[identifier] }) { return cached }
        let name = type.localizedDescription ?? "File"
        return lock.withLock {
            let entry = known[identifier] ?? (type, name) // another thread may have been first
            known[identifier] = entry
            return entry
        }
    }
}

nonisolated enum DirectoryLoader {
    /// Folders up to this size are read on one thread; larger ones are split across cores.
    static let parallelThreshold = 512

    /// Reads this many items at a time. What the system prepares for each one takes more memory than the item itself,
    /// and memory used for all of a large folder at once stays with the app afterwards.
    static let batchSize = 1024

    static func load(_ directory: URL) async throws -> [FileItem] {
        try await Task.detached(priority: .userInitiated) {
            var failure: Error?
            let enumerator = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: FileItem.resourceKeys,
                options: .skipsSubdirectoryDescendants
            ) { _, error in
                failure = error
                return false
            }
            guard let enumerator else { throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: directory]) }
            var items: [FileItem] = []
            var isFinished = false
            while !isFinished {
                autoreleasepool {
                    var urls: [URL] = []
                    while urls.count < batchSize, let url = enumerator.nextObject() as? URL { urls.append(url) }
                    items += Self.items(for: urls)
                    isFinished = urls.count < batchSize
                }
            }
            if let failure { throw failure }
            return items
        }.value
    }

    static func items(for urls: [URL]) -> [FileItem] {
        guard urls.count > parallelThreshold else { return urls.map(FileItem.init(url:)) }
        // More than 4 threads mostly wait for each other: 8 use twice the CPU time and finish no sooner.
        let chunks = min(ProcessInfo.processInfo.activeProcessorCount, 4)
        let chunkSize = (urls.count + chunks - 1) / chunks
        var parts = [[FileItem]](repeating: [], count: chunks)
        parts.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let buffer = buffer
            DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                let range = (chunk * chunkSize)..<min(urls.count, (chunk + 1) * chunkSize)
                buffer[chunk] = range.isEmpty ? [] : urls[range].map(FileItem.init(url:))
            }
        }
        return parts.flatMap { $0 }
    }
}
