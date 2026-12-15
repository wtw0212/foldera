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
        if isRemote, let endpoint = remoteEndpoint { return endpoint.url(path: remotePath) }
        if let archiveLocation { return archiveLocation.url }
        guard isFileURL else { return self } // e.g. the "This Mac" page
        // Standardizing was the slowest part of listing a folder, so skip it for paths it wouldn't change.
        let path = path
        return URL(fileURLWithPath: Self.isStandardPath(path) ? path : standardizedFileURL.path, isDirectory: false)
    }

    /// Absolute, with no empty, "." or ".." component, and not in /private, whose links standardizing shortens.
    private static func isStandardPath(_ path: String) -> Bool {
        guard path.utf8.first == UInt8(ascii: "/"), !path.hasPrefix("/private") else { return false }
        var length = 0, dots = 0
        for byte in path.utf8.dropFirst() {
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
