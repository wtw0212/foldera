import Foundation
import Testing
@testable import Foldera

/// Checks rules that must hold for any input on many random ones. The seed is each test's argument, so a failure
/// names the case that repeats it.
@Suite(.serialized)
@MainActor
struct RandomizedTests {
    private struct Random: RandomNumberGenerator {
        private var state: UInt64
        init(_ seed: Int) { state = UInt64(seed) }

        mutating func next() -> UInt64 { // SplitMix64
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func pick<T>(_ values: [T]) -> T { values[Int.random(in: 0..<values.count, using: &self)] }
        mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &self) < percent }
    }

    /// Every file and folder under `root` with its contents, links as "-> target".
    private func snapshot(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
            let url = root.appendingPathComponent(path)
            let type = try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            result[path] = switch type {
            case .typeSymbolicLink: "-> " + (try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
            case .typeDirectory: "folder"
            default: try String(contentsOf: url, encoding: .utf8)
            }
        }
        return result
    }

    /// Nested folders, files with unique contents and, with `links`, links to files and folders outside.
    private func makeTree(in directory: TestDirectory, _ random: inout Random, links outside: URL? = nil) throws {
        var folders = [""]
        for index in 0..<Int.random(in: 1...25, using: &random) {
            let path = random.pick(folders) + random.pick(["a", "B b", "é", "-x", ".h", "it's"]) + "\(index)"
            if random.chance(30) {
                try directory.folder(path)
                folders.append(path + "/")
            } else if let outside, random.chance(20) {
                try FileManager.default.createSymbolicLink(at: directory.path(path), withDestinationURL: random.pick([outside, outside.appendingPathComponent("kept.txt")]))
            } else {
                try directory.file(path, contents: "contents \(index)")
            }
        }
    }

    @Test(arguments: 0..<200)
    func remotePathsStayInsideTheirFolder(seed: Int) {
        var random = Random(seed)
        let parts = ["a", "b c", ".", "..", "", "...", ".x", "é"]
        let path = "/" + (0..<Int.random(in: 0...8, using: &random)).map { _ in random.pick(parts) }.joined(separator: "/")
        let normal = RemotePath.normalize(path)
        #expect(normal.hasPrefix("/") && RemotePath.normalize(normal) == normal)
        #expect(!normal.split(separator: "/").contains { $0 == ".." || $0 == "." } && (normal == "/" || !normal.hasSuffix("/")))
        let name = random.pick(["a", "b c", "...", ".x", "é"])
        let child = RemotePath.join(normal, name)
        #expect(RemotePath.parent(of: child) == normal && RemotePath.name(of: child) == name && RemotePath.isWithin(child, normal))
    }

    @Test(arguments: 0..<60)
    func unpackedSizeCountsEveryChosenFileOnce(seed: Int) throws {
        var random = Random(seed)
        let directory = try TestDirectory()
        try makeTree(in: directory, &random)
        try directory.file("always")
        let top = try FileManager.default.contentsOfDirectory(at: directory.url, includingPropertiesForKeys: nil)
        let files = try snapshot(directory.url).filter { $0.value != "folder" }
        let outside = try TestDirectory()
        let archive = outside.path("a.zip")
        try Archives.compress(top, to: archive)
        let paths = (0..<3).map { _ in random.pick(Array(try! snapshot(directory.url).keys).sorted()) }
        let expected = files.filter { file in paths.contains { file.key == $0 || file.key.hasPrefix($0 + "/") } }
        #expect(ArchiveCatalog().unpackedSize(of: paths, in: archive) == Int64(expected.values.reduce(0) { $0 + $1.utf8.count }), "\(paths)")
        #expect(ArchiveCatalog().unpackedSize(of: [], in: archive) == Int64(files.values.reduce(0) { $0 + $1.utf8.count }))
    }

    /// Swaps, cycles, chains and changes of case: either a problem is reported, or every item gets exactly its new name.
    @Test(arguments: 0..<100)
    func bulkRenamesGiveEveryItemItsNameOrReportAProblem(seed: Int) throws {
        var random = Random(seed)
        let directory = try TestDirectory()
        let names = ["a.txt", "b.txt", "c.txt", "D.txt", "e", "f.tar.gz"]
        for name in names { try directory.file(name, contents: name) }
        let chosen = Array(names.shuffled(using: &random).prefix(Int.random(in: 1...names.count, using: &random)))
        let newNames = random.chance(50) ? chosen.shuffled(using: &random)
            : chosen.map { random.chance(60) ? random.pick(names + ["A.TXT", "d.txt", "new", "B.txt"]) : $0 }
        let items = chosen.map { BulkRename.Item(url: directory.path($0)) }
        let before = try snapshot(directory.url)
        guard BulkRename.problems(for: items, newNames: newNames).isEmpty else { return }

        let renames = zip(chosen, newNames).filter { $0 != $1 }.map { (directory.path($0), directory.path($1)) }
        let done = try BulkRename.apply(renames)
        var expected = before.filter { !chosen.contains($0.key) }
        for (name, newName) in zip(chosen, newNames) { expected[newName] = name }
        #expect(try snapshot(directory.url) == expected, "\(chosen) → \(newNames)")

        let undo = FileUndo()
        undo.record(.batchRenamed(done), name: "Rename")
        #expect(undo.undo() == nil)
        #expect(try snapshot(directory.url) == before, "\(chosen) → \(newNames) undone")
    }

    @Test(arguments: 0..<60)
    func undoingAndRedoingEverythingRestoresEveryFile(seed: Int) throws {
        var random = Random(seed)
        let directory = try TestDirectory()
        for folder in ["one", "two/deep"] { try directory.folder(folder) }
        for index in 0..<5 { try directory.file(random.pick(["one/", "two/", "two/deep/", ""]) + "f\(index).txt", contents: "\(index)") }
        let undo = FileUndo(), before = try snapshot(directory.url)
        var steps = 0
        for _ in 0..<10 {
            let files = try snapshot(directory.url).filter { $0.value != "folder" }.keys.sorted()
            let source = directory.path(random.pick(files))
            let name = source.lastPathComponent
            if random.chance(50) {
                let newName = random.pick([name.uppercased(), name.lowercased(), "r" + name])
                guard newName != name, let renamed = try? FileOperations.rename(source, to: newName) else { continue }
                undo.record(.renamed(from: source, to: renamed), name: "Rename")
            } else {
                let destination = directory.path(random.pick(["one", "two", "two/deep"])).appendingPathComponent(name)
                guard destination != source, !FileOperations.exists(destination) else { continue }
                try FileOperations.moveItem(source, to: destination)
                undo.record(.moved([(source, destination)]), name: "Move")
            }
            steps += 1
        }
        let after = try snapshot(directory.url)
        for _ in 0..<steps { #expect(undo.undo() == nil) }
        #expect(try snapshot(directory.url) == before)
        for _ in 0..<steps { #expect(undo.redo() == nil) }
        #expect(try snapshot(directory.url) == after)
    }

    /// Items with equal names (in any case) from several folders, copied or moved together: none is lost.
    @Test(arguments: 0..<40)
    func transfersKeepEveryItem(seed: Int) async throws {
        var random = Random(seed)
        let directory = try TestDirectory(), errors = ErrorCollector() // a failure would otherwise wait for a click on its alert
        let sources = try (0..<Int.random(in: 2...8, using: &random)).map {
            try directory.file("from\($0)/" + random.pick(["r.pdf", "R.pdf", "r (2).pdf", "x"]), contents: "\($0)")
        }
        let destination = try directory.folder("to"), kind = random.pick([FileTransfer.Kind.copy, .move])
        let result = await FileTransfers.shared.run(kind, sources, into: destination)
        #expect(result.error == nil && errors.errors.isEmpty)
        #expect(try snapshot(destination).values.sorted() == sources.indices.map(String.init).sorted())
        #expect(sources.allSatisfy { FileOperations.exists($0) == (kind == .copy) })
    }

    /// A round trip keeps everything but links to folders; deleting removes the tree, and nothing its links point to.
    @Test(arguments: 0..<40)
    func serverTreesRoundTripAndDeleteOnlyThemselves(seed: Int) async throws {
        var random = Random(seed)
        let endpoint = uniqueEndpoint(), errors = ErrorCollector()
        let server = installFakeServer(endpoint)
        let outside = try TestDirectory(), local = try TestDirectory(), remote = try TestDirectory(), back = try TestDirectory()
        try outside.file("kept.txt", contents: "kept")
        try makeTree(in: local, &random, links: outside.url)
        var expected = try snapshot(local.url)
        for (path, contents) in expected where contents.hasPrefix("-> ") {
            expected[path] = contents.hasSuffix("kept.txt") ? "kept" : nil
        }
        let up = await RemoteTransfers(transfers: .shared).run(.copy, [local.url], into: endpoint.url(path: remote.url.path))
        let name = local.url.lastPathComponent
        #expect(up.error == nil && errors.errors.isEmpty)
        #expect(try snapshot(remote.path(name)) == expected)
        let down = await RemoteTransfers(transfers: .shared).run(.copy, [endpoint.url(path: remote.path(name).path)], into: back.url)
        #expect(down.error == nil && errors.errors.isEmpty)
        #expect(try snapshot(back.path(name)) == expected)

        try FileManager.default.createSymbolicLink(at: remote.path(name).appendingPathComponent("link"), withDestinationURL: outside.url)
        let entry = try #require(try await server.unfollowedEntry(at: remote.path(name).path))
        try await server.removeRecursively(entry)
        #expect(try snapshot(remote.url).isEmpty && snapshot(outside.url) == ["kept.txt": "kept"])
    }

    /// Whatever is typed, sorted, hidden or selected, commands act only on items on screen, in the order shown.
    @Test(arguments: 0..<25)
    func selectionsAreAlwaysItemsOnScreen(seed: Int) async throws {
        var random = Random(seed)
        let directory = try TestDirectory(), preferences = try TestPreferences()
        for name in ["b.txt", "a10.txt", "a2.txt", ".hidden", ".h2", "c.pdf"] { try directory.file(name, contents: name) }
        try directory.folder("Z"); try directory.folder("y/inner")
        let settings = AppSettings(defaults: preferences.defaults)
        let tab = BrowserTab(url: directory.url, settings: settings)
        try await eventually { !tab.isLoading }
        for _ in 0..<12 {
            switch Int.random(in: 0..<6, using: &random) {
            case 0: tab.selectAll()
            case 1: tab.invertSelection()
            case 2: settings.showHiddenFiles.toggle()
            case 3: tab.setSort(random.pick([.name, .size, .kind, .dateModified]))
            case 4: tab.selection = Set(tab.visibleItems.map(\.url).filter { _ in random.chance(50) })
            default:
                try directory.file("new\(Int.random(in: 0..<3, using: &random)).txt")
                tab.reload()
                try await eventually { !tab.isLoading }
            }
            let shown = tab.visibleItems
            #expect(tab.selection.isSubset(of: shown.map(\.url)))
            #expect(tab.selectedItems == shown.filter { tab.selection.contains($0.url) })
            #expect(shown.map(\.isNavigable) == shown.map(\.isNavigable).sorted { $0 && !$1 }, "folders first")
            #expect(settings.showHiddenFiles || !shown.contains(where: \.isHidden))
        }
    }
}
