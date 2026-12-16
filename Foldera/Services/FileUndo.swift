import AppKit
import Observation

/// A file system change that can be reverted.
nonisolated enum FileChange: Sendable {
    case created([URL])
    case trashed([(original: URL, trashed: URL)])
    case renamed(from: URL, to: URL)
    case moved([(from: URL, to: URL)])
    /// Source removal failed after a complete copy; the source may now be incomplete.
    case moveCleanupPending(source: URL, completeCopy: URL)
    /// Several renames applied together (may include swaps).
    case batchRenamed([(from: URL, to: URL)])
    case composite([FileChange])

    /// Exact surviving forward changes, or pending undo steps plus the inverse already performed.
    struct Failure: LocalizedError {
        let cause: Error
        let remaining: FileChange
        var inverse: FileChange = .composite([])

        var errorDescription: String? { cause.localizedDescription }
        var recoverySuggestion: String? {
            remaining.isEmpty && inverse.isEmpty ? nil : L10n.text("Some items may have changed. Their remaining changes are available in Undo or Redo.", language: .saved)
        }
    }

    init(_ transfer: TransferResult, kind: FileTransfer.Kind) {
        let main = FileChange.composite([.created(transfer.created), .moved(kind == .move ? transfer.moved : [])]
            + transfer.moveCleanups.map { .moveCleanupPending(source: $0.source, completeCopy: $0.completeCopy) })
        self = transfer.replaced.isEmpty ? main : .composite([.trashed(transfer.replaced), main])
    }

    var isEmpty: Bool {
        switch self {
        case .created(let urls): urls.isEmpty
        case .trashed(let pairs): pairs.isEmpty
        case .renamed, .moveCleanupPending: false
        case .moved(let pairs), .batchRenamed(let pairs): pairs.isEmpty
        case .composite(let changes): changes.allSatisfy(\.isEmpty)
        }
    }

    var createdURLs: [URL] {
        switch self {
        case .created(let urls): urls
        case .composite(let changes): changes.flatMap(\.createdURLs)
        default: []
        }
    }

    var batchRenames: [(from: URL, to: URL)] {
        switch self {
        case .batchRenamed(let pairs): pairs
        case .composite(let changes): changes.flatMap(\.batchRenames)
        default: []
        }
    }

    var moveCleanups: [(source: URL, completeCopy: URL)] {
        switch self {
        case .moveCleanupPending(let source, let completeCopy): [(source, completeCopy)]
        case .composite(let changes): changes.flatMap(\.moveCleanups)
        default: []
        }
    }
}

/// App-wide undo / redo for file operations, like Explorer's Ctrl+Z / Ctrl+Y.
@Observable
final class FileUndo {
    static let shared = FileUndo()

    private var undoStack: [(change: FileChange, name: String)] = []
    private var redoStack: [(change: FileChange, name: String)] = []
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) { self.fileManager = fileManager }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var undoTitle: String { undoStack.last.map { L10n.format("Undo %@", L10n.text($0.name)) } ?? L10n.text("Undo") }
    var redoTitle: String { redoStack.last.map { L10n.format("Redo %@", L10n.text($0.name)) } ?? L10n.text("Redo") }

    func record(_ change: FileChange, name: String) {
        guard !change.isEmpty else { return }
        undoStack.append((change, name))
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    @discardableResult
    func undo() -> Error? {
        Self.step(&undoStack, into: &redoStack, fileManager: fileManager)
    }

    @discardableResult
    func redo() -> Error? {
        Self.step(&redoStack, into: &undoStack, fileManager: fileManager)
    }

    private static func step(_ source: inout [(change: FileChange, name: String)], into destination: inout [(change: FileChange, name: String)], fileManager: FileManager) -> Error? {
        guard let entry = source.popLast() else { return nil }
        do {
            let inverse = try revert(entry.change, fileManager: fileManager)
            if !inverse.isEmpty { destination.append((inverse, entry.name)) }
            return nil
        } catch let failure as FileChange.Failure {
            if !failure.remaining.isEmpty { source.append((failure.remaining, entry.name)) }
            if !failure.inverse.isEmpty { destination.append((failure.inverse, entry.name)) }
            return failure
        } catch {
            source.append(entry)
            return error
        }
    }

    /// Performs the inverse of `change` and returns the change that inverse made.
    static func revert(_ change: FileChange, fileManager fm: FileManager = .default) throws -> FileChange {
        func moveBack(_ item: URL, to original: URL) throws {
            do {
                try FileOperations.moveItem(item, to: original, fileManager: fm)
            } catch let failure as FileChange.Failure {
                if case .moveCleanupPending = failure.remaining {
                    // The item may be partly removed. Keep the complete copy, and let the next Undo remove what remains.
                    throw FileChange.Failure(cause: failure.cause, remaining: .created([item]), inverse: failure.remaining)
                }
                // Remove a surviving copy before trying again.
                throw FileChange.Failure(cause: failure.cause, remaining: .composite([change, failure.remaining]))
            }
        }
        switch change {
        case .created(let urls) where urls.count != 1:
            return try revertSteps(urls.map { .created([$0]) }, fileManager: fm)
        case .trashed(let pairs) where pairs.count != 1:
            return try revertSteps(pairs.reversed().map { .trashed([$0]) }, fileManager: fm)
        case .moved(let pairs) where pairs.count != 1:
            return try revertSteps(pairs.reversed().map { .moved([$0]) }, fileManager: fm)
        case .created(let urls):
            guard FileOperations.exists(urls[0]), let trashed = try FileOperations.moveToTrash(urls[0], fileManager: fm) else { return .trashed([]) }
            return .trashed([(urls[0], trashed)])
        case .trashed(let pairs):
            try moveBack(pairs[0].trashed, to: pairs[0].original)
            return .created([pairs[0].original])
        case .renamed(let from, let to):
            try moveBack(to, to: from)
            return .renamed(from: to, to: from)
        case .moved(let pairs):
            try moveBack(pairs[0].to, to: pairs[0].from)
            return .moved([(pairs[0].to, pairs[0].from)])
        case .moveCleanupPending(let source, let completeCopy):
            guard FileOperations.exists(completeCopy) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: completeCopy.path])
            }
            // Back up the possibly partial source, then rebuild it from the authoritative copy.
            // The complete copy is removed only after a successful copy/commit at the source.
            return try revertSteps([.created([source]), .moved([(source, completeCopy)])], fileManager: fm)
        case .batchRenamed(let pairs):
            do {
                return .batchRenamed(try BulkRename.apply(pairs.map { ($0.to, $0.from) }, fileManager: fm))
            } catch let failure as FileChange.Failure {
                let actual = failure.remaining.batchRenames
                var pending: [(from: URL, to: URL)] = []
                var inverse: [(from: URL, to: URL)] = []
                for pair in pairs {
                    let current = actual.first { $0.from.path == pair.to.path }?.to ?? pair.to
                    if current.path == pair.from.path { inverse.append((pair.to, current)) }
                    else { pending.append((pair.from, current)) }
                }
                let remaining = FileChange.composite([.batchRenamed(pending), .created(failure.remaining.createdURLs)]
                    + failure.remaining.moveCleanups.map { .moveCleanupPending(source: $0.source, completeCopy: $0.completeCopy) })
                throw FileChange.Failure(cause: failure.cause, remaining: remaining, inverse: .batchRenamed(inverse))
            }
        case .composite(let changes):
            return try revertSteps(Array(changes.reversed()), fileManager: fm)
        }
    }

    /// Steps are in undo order; pending composite changes must retain the opposite order.
    private static func revertSteps(_ steps: [FileChange], fileManager: FileManager) throws -> FileChange {
        var inverse: [FileChange] = []
        for (index, step) in steps.enumerated() {
            do {
                inverse.append(try revert(step, fileManager: fileManager))
            } catch let failure as FileChange.Failure {
                let pending = [failure.remaining] + Array(steps.dropFirst(index + 1))
                throw FileChange.Failure(cause: failure.cause, remaining: .composite(Array(pending.reversed())), inverse: .composite(inverse + [failure.inverse]))
            } catch {
                throw FileChange.Failure(cause: error, remaining: .composite(Array(steps[index...].reversed())), inverse: .composite(inverse))
            }
        }
        return .composite(inverse)
    }
}
