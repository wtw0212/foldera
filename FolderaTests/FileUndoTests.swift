import Foundation
import Testing
@testable import Foldera

@MainActor
struct FileUndoTests {
    private let directory: TestDirectory
    private var root: URL { directory.url }
    private let fm = FileManager.default

    init() throws {
        directory = try TestDirectory()
        try directory.folder("dest")
        try directory.file("a.txt", contents: "x")
    }

    private func exists(_ path: String) -> Bool { fm.fileExists(atPath: directory.path(path).path) }

    @Test func renameUndoAndRedo() throws {
        let a = directory.path("a.txt")
        let b = try FileOperations.rename(a, to: "b.txt")
        let redo = try FileUndo.revert(.renamed(from: a, to: b))
        #expect(exists("a.txt") && !exists("b.txt"))
        _ = try FileUndo.revert(redo)
        #expect(exists("b.txt") && !exists("a.txt"))
    }

    @Test func caseOnlyRenameUndoAndRedo() throws {
        let a = directory.path("a.txt")
        let b = try FileOperations.rename(a, to: "A.txt")
        let undo = FileUndo()
        undo.record(.renamed(from: a, to: b), name: "Rename")
        #expect(undo.undo() == nil)
        #expect(try fm.contentsOfDirectory(atPath: root.path).contains("a.txt"))
        #expect(undo.redo() == nil)
        #expect(try fm.contentsOfDirectory(atPath: root.path).contains("A.txt"))
    }

    @Test func moveUndoPutsItemBack() async throws {
        let result = await FileTransfers.shared.run(.move, [directory.path("a.txt")], into: directory.path("dest"))
        #expect(exists("dest/a.txt"))
        _ = try FileUndo.revert(FileChange(result, kind: .move))
        #expect(exists("a.txt") && !exists("dest/a.txt"))
    }

    @Test func deleteUndoRestoresFromTrash() throws {
        let pairs = try FileOperations.trash([directory.path("a.txt")])
        #expect(!exists("a.txt"))
        _ = try FileUndo.revert(.trashed(pairs))
        #expect(exists("a.txt"))
    }

    @Test func copyUndoTrashesTheCopy() async throws {
        let result = await FileTransfers.shared.run(.copy, [directory.path("a.txt")], into: directory.path("dest"))
        let redo = try FileUndo.revert(FileChange(result, kind: .copy))
        #expect(!exists("dest/a.txt") && exists("a.txt"))
        _ = try FileUndo.revert(redo)
        #expect(exists("dest/a.txt"))
    }

    @Test func partialUndoKeepsPendingAndCompletedEntriesRecoverable() throws {
        let a = directory.path("a.txt"), b = directory.path("b.txt")
        let x = directory.path("dest/x"), y = directory.path("dest/y")
        try Data("A".utf8).write(to: x)
        try Data("B".utf8).write(to: y)
        let undo = FileUndo()
        undo.record(.moved([(a, x), (b, y)]), name: "Move")
        #expect(undo.undo() != nil)
        #expect(undo.canUndo && undo.canRedo)
        #expect(exists("b.txt") && !exists("dest/y") && exists("dest/x"))
        try fm.removeItem(at: a)
        #expect(undo.undo() == nil)
        #expect(!undo.canUndo && undo.canRedo)
        #expect(undo.redo() == nil)
        #expect(undo.redo() == nil)
        #expect(try String(contentsOf: x, encoding: .utf8) == "A")
        #expect(try String(contentsOf: y, encoding: .utf8) == "B")
        #expect(!exists("a.txt") && !exists("b.txt"))
    }

    @Test func partialRedoKeepsBothDirectionsRecoverable() throws {
        let a = directory.path("a.txt"), b = directory.path("b.txt")
        let x = directory.path("dest/x"), y = directory.path("dest/y")
        try fm.removeItem(at: a)
        try Data("A".utf8).write(to: x)
        try Data("B".utf8).write(to: y)
        let undo = FileUndo()
        undo.record(.moved([(a, x), (b, y)]), name: "Move")
        #expect(undo.undo() == nil)
        try Data("blocker".utf8).write(to: y)
        #expect(undo.redo() != nil)
        #expect(undo.canUndo && undo.canRedo)
        #expect(exists("dest/x") && exists("b.txt") && !exists("a.txt"))
        try fm.removeItem(at: y)
        #expect(undo.redo() == nil)
        #expect(undo.undo() == nil)
        #expect(undo.undo() == nil)
        #expect(try String(contentsOf: a, encoding: .utf8) == "A")
        #expect(try String(contentsOf: b, encoding: .utf8) == "B")
    }

    @Test func failedBatchUndoRollsBackAndRetainsEntry() throws {
        let a = directory.path("a.txt"), b = directory.path("b.txt")
        let x = directory.path("dest/x"), y = directory.path("dest/y")
        try fm.removeItem(at: a)
        try Data("blocker".utf8).write(to: b)
        try Data("A".utf8).write(to: x)
        try Data("B".utf8).write(to: y)
        let undo = FileUndo()
        undo.record(.batchRenamed([(a, x), (b, y)]), name: "Rename")
        #expect(undo.undo() != nil)
        #expect(undo.canUndo && !undo.canRedo)
        #expect(try String(contentsOf: x, encoding: .utf8) == "A")
        #expect(try String(contentsOf: y, encoding: .utf8) == "B")
        #expect(!exists("a.txt"))
        try fm.removeItem(at: b)
        #expect(undo.undo() == nil)
        #expect(undo.redo() == nil)
    }

    @Test func partialDeleteReturnsUndoForSuccessfulTrashItems() throws {
        let locked = directory.path("locked")
        try fm.createDirectory(at: locked, withIntermediateDirectories: false)
        let a = directory.path("a.txt"), b = locked.appendingPathComponent("b")
        try Data("B".utf8).write(to: b)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        }
        do {
            try FileOperations.trash([a, b])
            Issue.record("Expected second Trash operation to fail")
        } catch let failure as FileChange.Failure {
            #expect(!FileOperations.exists(a) && FileOperations.exists(b))
            let undo = FileUndo()
            undo.record(failure.remaining, name: "Delete")
            #expect(undo.canUndo)
            #expect(undo.undo() == nil)
            #expect(FileOperations.exists(a) && FileOperations.exists(b))
        }
    }
}
