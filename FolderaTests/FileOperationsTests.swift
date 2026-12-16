import Foundation
import Testing
@testable import Foldera

struct FileOperationsTests {
    private let directory: TestDirectory

    init() throws { directory = try TestDirectory() }

    @Test(arguments: ["", " ", ".", "..", "a/b", "a:b", "a\0b", "taken.txt"])
    func invalidRenamesPreserveSource(name: String) throws {
        let source = try directory.file("source.txt", contents: "original")
        try directory.file("taken.txt")
        #expect(throws: FileOperations.OperationError.self) { try FileOperations.rename(source, to: name) }
        #expect(try String(contentsOf: source, encoding: .utf8) == "original")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() == ["source.txt", "taken.txt"])
    }

    @Test func newFolderNamesFollowExplorer() throws {
        for name in ["New folder", "New folder (2)", "New folder (3)"] {
            #expect(try FileOperations.newFolder(in: directory.url) == directory.path(name))
        }
    }

    @Test func trimmedAndUnchangedRenamesKeepContents() throws {
        let source = try directory.file("source.txt")
        #expect(try FileOperations.rename(source, to: "source.txt") == source)
        let renamed = try FileOperations.rename(source, to: "  renamed.txt\n")
        #expect(renamed == directory.path("renamed.txt"))
        #expect(try String(contentsOf: renamed, encoding: .utf8) == "payload")
    }

    @Test func uniqueNamesHandleMultipleDotsAndExtensionlessFiles() throws {
        for name in ["report.final.txt", "report.final (2).txt", "README", "README - Copy"] {
            try directory.file(name)
        }
        #expect(FileOperations.uniqueURL(named: "report.final.txt", in: directory.url).lastPathComponent == "report.final (3).txt")
        #expect(FileOperations.uniqueURL(named: "README", in: directory.url, copySuffix: true).lastPathComponent == "README - Copy (2)")
        #expect(FileOperations.uniqueURL(named: "new.txt", in: directory.url, copySuffix: true) == directory.path("new.txt"))
    }

    @Test func danglingSymlinksCountAsExistingItems() throws {
        let link = directory.path("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory.path("missing"))
        #expect(FileOperations.exists(link) && !FileManager.default.fileExists(atPath: link.path))
        #expect(!FileOperations.exists(directory.path("missing")))
    }

    @Test func textCreationPreservesFilesDirectoriesAndDanglingLinks() throws {
        try directory.file("New Text Document.txt", contents: "KEEP")
        let link = directory.path("New Text Document (2).txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory.path("missing"))
        try directory.file("New Text Document (3).txt/keep", contents: "KEEP DIRECTORY")
        let created = try FileOperations.newTextDocument(in: directory.url)
        #expect(created.lastPathComponent == "New Text Document (4).txt")
        #expect(try Data(contentsOf: created).isEmpty)
        #expect(try directory.text("New Text Document.txt") == "KEEP")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == directory.path("missing").path)
        #expect(try directory.text("New Text Document (3).txt/keep") == "KEEP DIRECTORY")
        #expect((try FileManager.default.attributesOfItem(atPath: created.path))[.posixPermissions] as? Int == 0o600)
    }

    @Test func concurrentTextCreationNeverClaimsTheSameName() async throws {
        try directory.file("New Text Document.txt", contents: "KEEP")
        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<32 {
                group.addTask { try FileOperations.newTextDocument(in: directory.url) }
            }
            var urls = Set<URL>()
            for try await url in group { urls.insert(url) }
            return urls
        }
        #expect(try urls.count == 32 && directory.names().count == 33)
        #expect(try directory.text("New Text Document.txt") == "KEEP")
    }

    @Test func symlinkedSelfCopyIsRejectedAtTheMutationBoundary() throws {
        let source = try directory.folder("source"), child = try directory.folder("source/subdir")
        try directory.file("source/keep", contents: "KEEP")
        let link = directory.path("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: child)
        let destination = link.appendingPathComponent("source")
        #expect(FileOperations.contains(source, link) && RemoteTransfers.contains(source, link))
        #expect(throws: FileOperations.OperationError.invalidDestination(destination.path)) {
            try CopyEngine.copy(source, to: destination, progress: TransferProgress(), baseBytes: 0)
        }
        #expect(throws: FileOperations.OperationError.invalidDestination(destination.path)) {
            try FileOperations.moveItem(source, to: destination)
        }
        #expect(try directory.names(in: "source/subdir").isEmpty && directory.text("source/keep") == "KEEP")
    }

    @Test func unrelatedDirectoriesAreNotContained() throws {
        let source = try directory.folder("source"), other = try directory.folder("other")
        #expect(!FileOperations.contains(source, other))
        #expect(!FileOperations.contains(source, URL(fileURLWithPath: "/", isDirectory: true)))
        #expect(FileOperations.contains(directory.url, other))
    }

    @MainActor
    @Test(arguments: [FileTransfer.Kind.copy, .move])
    func aSourceSymlinkCanBeTransferredIntoItsTarget(_ kind: FileTransfer.Kind) async throws {
        let fm = FileManager.default
        let target = try directory.folder("real/folder"), child = try directory.folder("real/folder/subdir")
        try directory.file("real/folder/keep", contents: "KEEP")
        let source = directory.path("link"), destination = child.appendingPathComponent("link")
        try fm.createSymbolicLink(at: source, withDestinationURL: target)
        #expect(!FileOperations.contains(source, child) && !RemoteTransfers.contains(source, child))

        let result = await FileTransfers.shared.run(kind, [source], into: child)
        #expect(result.error == nil && result.results == [destination])
        #expect((try fm.attributesOfItem(atPath: destination.path))[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try fm.destinationOfSymbolicLink(atPath: destination.path) == target.path)
        #expect(FileOperations.exists(source) == (kind == .copy))
        #expect(try directory.text("real/folder/keep") == "KEEP" && directory.names(in: "real/folder/subdir") == ["link"])
    }
}

struct CopyEngineTests {
    private let directory: TestDirectory, fm = FileManager.default
    private var source: URL { directory.path("source") }
    private var destination: URL { directory.path("destination") }

    init() throws { directory = try TestDirectory() }

    @Test @MainActor func fallbackFailureJournalsOnlyItsOwnedRoot() throws {
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let blocked = source.appendingPathComponent("blocked")
        try Data("must survive".utf8).write(to: blocked)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blocked.path)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blocked.path)
        }
        do {
            try CopyEngine.copyExclusively(source, to: destination, progress: TransferProgress(), baseBytes: 0)
            Issue.record("Expected unreadable child to fail")
        } catch let failure as FileChange.Failure {
            #expect(failure.remaining.createdURLs == [destination])
            #expect(failure.remaining.moveCleanups.isEmpty)
            #expect(FileOperations.exists(blocked) && FileOperations.exists(destination))
            let undo = FileUndo()
            undo.record(failure.remaining, name: "Copy")
            #expect(undo.undo() == nil)
            #expect(FileOperations.exists(blocked) && !FileOperations.exists(destination))
        }
    }

    @Test func fallbackPreservesSymbolicLinksAndReadOnlyDirectoryMetadata() throws {
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "missing-target")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: source.path)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
        }
        try CopyEngine.copyExclusively(source, to: destination, progress: TransferProgress(), baseBytes: 0)
        #expect(try fm.destinationOfSymbolicLink(atPath: destination.appendingPathComponent("link").path) == "missing-target")
        #expect((try fm.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber)?.intValue == 0o555)
    }

    @Test func copiesFolderTreeAndReportsBytes() throws {
        let source = try directory.folder("src/inner")
        try Data(repeating: 7, count: 10_000).write(to: source.appendingPathComponent("a.bin"))
        try Data(repeating: 1, count: 2_000).write(to: directory.path("src/b.bin"))

        let progress = TransferProgress()
        let destination = directory.path("dst")
        #expect(try CopyEngine.size(of: directory.path("src")) == 12_000)
        try CopyEngine.copy(directory.path("src"), to: destination, progress: progress, baseBytes: 0)
        #expect(fm.fileExists(atPath: destination.appendingPathComponent("inner/a.bin").path))
        #expect(fm.fileExists(atPath: destination.appendingPathComponent("b.bin").path))
    }

    @Test func refusesToOverwriteAndKeepsExistingItem() throws {
        let a = try directory.file("a.txt", contents: "a"), b = try directory.file("b.txt", contents: "b")
        #expect(throws: (any Error).self) { try CopyEngine.copy(a, to: b, progress: TransferProgress(), baseBytes: 0) }
        #expect(try String(contentsOf: b, encoding: .utf8) == "b")
    }

    @Test func cancellationDoesNotRemoveDanglingDestination() throws {
        try Data("source".utf8).write(to: source)
        try fm.createSymbolicLink(atPath: destination.path, withDestinationPath: "missing-target")
        let progress = TransferProgress()
        progress.cancel()
        #expect(throws: (any Error).self) { try CopyEngine.copy(source, to: destination, progress: progress, baseBytes: 0) }
        #expect(try fm.destinationOfSymbolicLink(atPath: destination.path) == "missing-target")
    }

    @Test func atomicCommitNeverReplacesExistingItems() throws {
        let staged = directory.path("staged")
        try Data("copy".utf8).write(to: staged)
        try Data("unrelated".utf8).write(to: destination)
        #expect(throws: (any Error).self) { try FileOperations.moveItem(staged, to: destination) }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "unrelated")
        #expect(FileOperations.exists(staged))
        try fm.removeItem(at: destination)
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try FileOperations.moveItem(staged, to: destination) }
        #expect(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        #expect(FileOperations.exists(staged))
    }

    @Test func nativePathsRejectNullInsteadOfUsingTruncatedName() throws {
        let destination = directory.url.appendingPathComponent("destination\0suffix") // `path` would leave out the rest
        try Data("source".utf8).write(to: source)
        #expect(throws: FileOperations.OperationError.self) { try FileOperations.moveItem(source, to: destination) }
        #expect(throws: FileOperations.OperationError.self) { try CopyEngine.copy(source, to: destination, progress: TransferProgress(), baseBytes: 0) }
        #expect(try fm.contentsOfDirectory(atPath: directory.url.path) == ["source"])
    }
}
