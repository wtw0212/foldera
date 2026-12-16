import AppKit
import Observation

/// One running copy or move, observed by the progress window.
@Observable
final class FileTransfer: Identifiable {
    nonisolated enum Kind: Sendable { case copy, move, compress, extract }

    let id = UUID()
    let kind: Kind
    let itemCount: Int
    let source: URL
    let destination: URL
    private var startedAt = Date()
    var isPreparing = false
    var totalBytes: Int64 = 0
    private(set) var completedBytes: Int64 = 0
    private(set) var currentName = ""
    @ObservationIgnored let progress = TransferProgress()

    init(kind: Kind, itemCount: Int, source: URL, destination: URL) {
        self.kind = kind
        self.itemCount = itemCount
        self.source = source
        self.destination = destination
    }

    var sourceName: String { BrowserTab.displayName(of: source) }
    var destinationName: String { BrowserTab.displayName(of: destination) }

    var title: String {
        if kind == .extract, destination == ArchiveDirectory.temporaryRoot {
            // Taken out to open, copy or preview: the temporary folder means nothing to the user.
            return L10n.format("transfer.extract.open", itemCount, sourceName)
        }
        let key = switch kind {
        case .copy: "transfer.copy"
        case .move: "transfer.move"
        case .compress: "transfer.compress"
        case .extract: "transfer.extract"
        }
        return L10n.format(key, itemCount, sourceName, destinationName)
    }

    var fraction: Double {
        totalBytes > 0 ? min(1, Double(completedBytes) / Double(totalBytes)) : 0
    }

    var bytesPerSecond: Double {
        guard !isPreparing else { return 0 }
        let elapsed = Date().timeIntervalSince(startedAt)
        return elapsed > 0.5 ? Double(completedBytes) / elapsed : 0
    }

    var isCancelled: Bool { progress.isCancelled }

    func cancel() { progress.cancel() }

    func startProgress(totalBytes: Int64) {
        self.totalBytes = totalBytes
        startedAt = Date()
        isPreparing = false
    }

    func refresh() {
        completedBytes = progress.completedBytes
        currentName = progress.currentName
    }
}

/// What a transfer changed, so it can be undone.
nonisolated struct TransferResult: Sendable {
    /// New items in the destination (copies, or moved items at their new location).
    var results: [URL] = []
    var created: [URL] = []
    var moved: [(from: URL, to: URL)] = []
    var moveCleanups: [(source: URL, completeCopy: URL)] = []
    /// Items replaced in the destination, now in the Trash.
    var replaced: [(original: URL, trashed: URL)] = []
    /// Sources a move has finished with (server transfers, which record no undo `moved` pairs), so Cut
    /// knows what is gone.
    var completedSources: [URL] = []
    /// Sources with an authoritative committed destination; Cut must not replay them even if their
    /// deletion fails and leaves the source incomplete.
    var consumedCutSources: [URL] = []
    /// Failure/cancellation can coexist with committed items above.
    var error: Error?

    /// Takes over what a failed copy or move left behind. False when that is nothing.
    nonisolated fileprivate mutating func keep(_ remaining: FileChange?) -> Bool {
        let copies = remaining?.createdURLs ?? [], cleanups = remaining?.moveCleanups ?? []
        created += copies
        moveCleanups += cleanups
        results += copies + cleanups.map(\.completeCopy)
        return !copies.isEmpty || !cleanups.isEmpty
    }
}

/// Runs copies and moves with progress and Explorer-style conflict handling.
@Observable
final class FileTransfers {
    static let shared = FileTransfers()

    private(set) var active: [FileTransfer] = []

    private init() {}

    struct PlanItem: Sendable {
        let source: URL
        let destination: URL
        /// Only moves on volumes supporting exclusive rename can avoid copying data.
        let isRename: Bool
        let deleteSourceAfterCopy: Bool
        var replaceExisting = false
    }

    static func planItem(_ kind: FileTransfer.Kind, source: URL, destination: URL, replaceExisting: Bool = false) -> PlanItem {
        let rename = kind == .move && FileOperations.canRename(source, to: destination)
        return PlanItem(source: source, destination: destination, isRename: rename, deleteSourceAfterCopy: kind == .move && !rename, replaceExisting: replaceExisting)
    }

    nonisolated static func totalBytes(_ plan: [PlanItem], progress: TransferProgress? = nil) throws -> Int64 {
        try plan.filter { !$0.isRename }.reduce(0) { try $0 + CopyEngine.size(of: $1.source, progress: progress) }
    }

    /// Copies or moves `sources` into `directory`, returning committed changes alongside any failure.
    func run(_ kind: FileTransfer.Kind, _ sources: [URL], into directory: URL) async -> TransferResult {
        let directory = directory.normalizedFileURL
        var sources = sources.map(\.normalizedFileURL)
        if kind == .move { sources = FileOperations.contentsFirst(sources) }
        if directory.isRemote || sources.contains(where: \.isRemote) {
            return await RemoteTransfers(transfers: self).run(kind, sources, into: directory)
        }
        guard var planner = TransferPlanner(kind, sources, into: directory, uniqueURL: {
            FileOperations.uniqueURL(named: $0, in: directory, copySuffix: $1, reserved: $2)
        }) else { return TransferResult() }

        do {
            var plan: [PlanItem] = []
            for source in sources where !planner.staysPut(source) {
                let isTaken = FileOperations.exists(directory.appendingPathComponent(source.lastPathComponent))
                guard let place = try await planner.place(source, isTaken: isTaken) else { continue }
                plan.append(Self.planItem(kind, source: source, destination: place.destination, replaceExisting: place.replacesExisting))
            }
            guard !plan.isEmpty else { return TransferResult() }

            let transfer = FileTransfer(kind: kind, itemCount: plan.count, source: sources[0].deletingLastPathComponent(), destination: directory)
            let result = try await track(transfer, preparing: { [plan] progress in
                try Self.totalBytes(plan, progress: progress)
            }) { [plan] progress in
                Self.execute(plan, progress: progress)
            }
            if let error = result.error, !error.isCancellation { BrowserTab.present(error) }
            return result
        } catch {
            if !error.isCancellation { BrowserTab.present(error) }
            return TransferResult(error: error)
        }
    }

    nonisolated static func execute(_ plan: [PlanItem], progress: TransferProgress, fileManager: FileManager = .default) -> TransferResult {
        var result = TransferResult()
        var base: Int64 = 0
        for item in plan {
            if progress.isCancelled {
                result.error = CopyEngine.Cancelled()
                return result
            }
            progress.setCurrentName(item.source.lastPathComponent)
            var replacement: (original: URL, trashed: URL)?
            do {
                if item.replaceExisting, let trashed = try FileOperations.moveToTrash(item.destination) {
                    let pair = (original: item.destination, trashed: trashed)
                    replacement = pair
                    result.replaced.append(pair)
                }
                if progress.isCancelled { throw CopyEngine.Cancelled() }
                let size = item.isRename ? 0 : try CopyEngine.size(of: item.source, progress: progress)
                if item.isRename || item.deleteSourceAfterCopy {
                    try FileOperations.moveItem(item.source, to: item.destination, progress: progress, baseBytes: base, allowRename: item.isRename, fileManager: fileManager)
                    result.moved.append((item.source, item.destination))
                } else {
                    try CopyEngine.copy(item.source, to: item.destination, progress: progress, baseBytes: base)
                    result.created.append(item.destination)
                }
                result.results.append(item.destination)
                base += size
                progress.setCompleted(base)
            } catch {
                let failure = error as? FileChange.Failure
                result.error = failure?.cause ?? error
                result.consumedCutSources += failure?.remaining.moveCleanups.map(\.source) ?? []
                let destinationCreated = result.keep(failure?.remaining)
                if let replacement, !destinationCreated {
                    do {
                        try FileOperations.moveItem(replacement.trashed, to: replacement.original, fileManager: fileManager)
                        result.replaced.removeLast()
                    } catch {
                        _ = result.keep((error as? FileChange.Failure)?.remaining)
                        result.error = FileChange.Failure(cause: error, remaining: .trashed([replacement]))
                    }
                }
                return result
            }
        }
        return result
    }

    /// Runs `work` off the main actor while the progress window shows `transfer`.
    func track<T: Sendable>(_ transfer: FileTransfer, totalBytes: Int64 = 0, preparing: (@Sendable (TransferProgress) throws -> Int64)? = nil, _ work: @escaping @Sendable (TransferProgress) throws -> T) async throws -> T {
        transfer.isPreparing = preparing != nil
        return try await showing(transfer) {
            let total = if let preparing {
                try await Task.detached(priority: .userInitiated) { [progress = transfer.progress] in try preparing(progress) }.value
            } else { totalBytes }
            if transfer.isCancelled { throw CopyEngine.Cancelled() }
            transfer.startProgress(totalBytes: total)
            return try await Task.detached(priority: .userInitiated) { [progress = transfer.progress] in try work(progress) }.value
        }
    }

    /// Keeps `transfer` in the progress window, up to date, while `work` runs.
    func showing<T>(_ transfer: FileTransfer, _ work: () async throws -> T) async rethrows -> T {
        active.append(transfer)
        TransferWindow.shared.scheduleShow()
        let ticker = Task {
            while !Task.isCancelled {
                transfer.refresh()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer {
            ticker.cancel()
            transfer.refresh()
            active.removeAll { $0.id == transfer.id }
            TransferWindow.shared.hideIfIdle()
        }
        return try await work()
    }

    static func alert(_ message: String, detail: String) {
        NSAlert(message, detail: detail).runModal()
    }
}

/// Picks where each item of one copy or move goes, the same way on this Mac and on a server.
struct TransferPlanner {
    /// Finds a free URL in the folder for a name. `reserved` holds the keys (see `FileOperations.nameKey`) of more names to avoid.
    typealias UniqueURL = (_ name: String, _ copySuffix: Bool, _ reserved: Set<String>) async throws -> URL

    let kind: FileTransfer.Kind
    private let directory: URL
    private let itemCount: Int
    private let conflicts: ConflictResolver
    private let uniqueURL: UniqueURL
    /// The sources that are in the folder already.
    private let itemsInFolder: Set<URL>
    /// Search results can hold the same name from several folders: a later one must not replace an earlier one, nor any of them
    /// one that is in the folder already, which may not have had its turn.
    private var reserved: Set<String>

    /// Nil, once the user has been told, when the folder is one of `sources` or inside one: that can't go into itself.
    init?(
        _ kind: FileTransfer.Kind, _ sources: [URL], into directory: URL, conflicts: ConflictResolver? = nil,
        alert: (String, String) -> Void = { FileTransfers.alert($0, detail: $1) }, uniqueURL: @escaping UniqueURL
    ) {
        if let source = sources.first(where: { RemoteTransfers.contains($0, directory) }) {
            alert(
                L10n.text("The destination folder is a subfolder of the source folder."),
                L10n.format(kind == .copy ? "“%@” can’t be copied into itself." : "“%@” can’t be moved into itself.", RemoteTransfers.name(of: source))
            )
            return nil
        }
        self.kind = kind
        self.directory = directory
        itemCount = sources.count
        self.conflicts = conflicts ?? ConflictResolver(kind: kind, destination: directory)
        self.uniqueURL = uniqueURL
        // Looked up once for each folder the items are in, as most share one.
        let sameFolders = Set(sources.map(RemoteTransfers.parent)).filter { Self.isSame($0, directory) }
        itemsInFolder = Set(sources.filter { sameFolders.contains(RemoteTransfers.parent(of: $0)) })
        reserved = Set(itemsInFolder.map { FileOperations.nameKey(RemoteTransfers.name(of: $0)) })
    }

    /// Moving an item to the folder it is in does nothing.
    func staysPut(_ source: URL) -> Bool { kind == .move && itemsInFolder.contains(source) }

    /// Where `source` goes, and whether it replaces what is there. Nil when it stays put or the user skips it.
    /// `isTaken` tells whether the folder has an item with its name.
    mutating func place(_ source: URL, isTaken: Bool) async throws -> (destination: URL, replacesExisting: Bool)? {
        guard !staysPut(source) else { return nil }
        let name = RemoteTransfers.name(of: source)
        var destination = RemoteTransfers.child(directory, name), replacesExisting = false
        if itemsInFolder.contains(source) {
            destination = try await uniqueURL(name, true, reserved)
        } else if reserved.contains(FileOperations.nameKey(name)) {
            destination = try await uniqueURL(name, false, reserved)
        } else if isTaken {
            switch conflicts.resolve(name: name, remaining: itemCount) {
            case .replace: replacesExisting = true
            case .keepBoth: destination = try await uniqueURL(name, false, reserved)
            case .skip: return nil
            case .cancel: throw CopyEngine.Cancelled()
            }
        }
        reserved.insert(FileOperations.nameKey(RemoteTransfers.name(of: destination)))
        return (destination, replacesExisting)
    }

    /// On this Mac the disk decides: a folder reached through a link is still the same one.
    private static func isSame(_ folder: URL, _ directory: URL) -> Bool {
        folder.isFileURL && directory.isFileURL ? FileOperations.isSameDirectory(folder, directory) : folder == directory
    }
}

/// Asks what to do when an item with the same name already exists, like Explorer's "Replace or Skip Files".
final class ConflictResolver {
    enum Choice { case replace, keepBoth, skip, cancel }

    private let kind: FileTransfer.Kind
    private let destination: URL
    private var remembered: Choice?
    /// Replaced in tests.
    var ask: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }

    init(kind: FileTransfer.Kind, destination: URL) {
        self.kind = kind
        self.destination = destination
    }

    func resolve(name: String, remaining: Int) -> Choice {
        if let remembered { return remembered }
        let alert = NSAlert(
            L10n.format("The destination already has an item named “%@”", name),
            detail: L10n.format(kind == .copy ? "Copying to %@. " : "Moving to %@. ", BrowserTab.displayName(of: destination))
                + L10n.text(destination.isRemote ? "Replacing permanently deletes the existing item on the server." : "Replacing moves the existing item to the Trash."),
            buttons: [L10n.text("Replace"), L10n.text("Keep Both"), L10n.text("Skip"), L10n.text("Cancel")]
        )
        if remaining > 1 {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = L10n.text("Do this for all conflicts")
        }
        let choice: Choice = switch ask(alert) {
        case .alertFirstButtonReturn: .replace
        case .alertSecondButtonReturn: .keepBoth
        case .alertThirdButtonReturn: .skip
        default: .cancel
        }
        if alert.suppressionButton?.state == .on, choice != .cancel { remembered = choice }
        return choice
    }
}
