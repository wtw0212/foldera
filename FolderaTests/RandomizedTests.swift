import AppKit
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

    /// Names that confuse text comparison: Swift sees "/" and an accent after it as one character, and both spellings of "é" as equal.
    private static let oddNames = ["a", "b c", "...", ".x", "é", "e\u{301}", "\u{301}x", "\u{301}"]

    private func isSame(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    @Test(arguments: 0..<200)
    func remotePathsStayInsideTheirFolder(seed: Int) {
        var random = Random(seed)
        let path = "/" + (0..<Int.random(in: 0...8, using: &random)).map { _ in random.pick(Self.oddNames + [".", "..", ""]) }.joined(separator: "/")
        let normal = RemotePath.normalize(path)
        #expect(normal.utf8.first == UInt8(ascii: "/") && isSame(RemotePath.normalize(normal), normal))
        let parts = normal.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).dropFirst().map { String($0)! }
        #expect(normal == "/" || !parts.contains { ["", ".", ".."].contains($0) }, "\(path)")
        let name = random.pick(Self.oddNames)
        let child = RemotePath.join(normal, name)
        #expect(isSame(RemotePath.parent(of: child), normal) && isSame(RemotePath.name(of: child), name) && RemotePath.isWithin(child, normal), "\(child)")
        #expect(!RemotePath.isWithin(normal, child) && !RemotePath.isWithin(child + "x", child))
    }

    /// A saved site can hold any text as its host, and a server any name. The address bar shows both, and takes what it shows.
    @Test(arguments: 0..<200)
    func serverAddressesCanBeTypedBack(seed: Int) throws {
        var random = Random(seed)
        let host = random.pick(["::1", "2001:db8::1", "fe80::1%en0", "my nas", "a/b", "host:22", "x?y#z", "100%", "a@b", "nas.local", "nas_1"])
        let user = random.pick(["me", "joe@example.com", "a b", "a:b", "ü", "50%25"])
        let endpoint = RemoteEndpoint(host: host, port: random.pick([22, 2222]), username: user)
        let path = "/" + (0..<Int.random(in: 0...4, using: &random)).map { _ in random.pick(Self.oddNames + ["C#", "what?", "100%", "100%25", "a;b&c", "x y"]) }.joined(separator: "/")
        let url = endpoint.url(path: path)
        #expect(url.remoteEndpoint == endpoint && isSame(url.remotePath, path) && url.normalizedFileURL == url)
        #expect(RemoteEndpoint(host: "[\(host)]", port: endpoint.port, username: user) == endpoint)
        let address = BrowserTab.editableAddress(of: url)
        #expect(URL(string: address)?.normalizedFileURL == url, "\(address)")
    }

    /// Whatever a server calls an item, it's either refused or stays directly in its folder.
    @Test(arguments: 0..<200)
    func serverNamesNeverLeaveTheirFolder(seed: Int) {
        var random = Random(seed)
        let name = (0..<Int.random(in: 0...5, using: &random)).map { _ in random.pick([".", "..", "/", "\0", "a", "\u{301}"]) }.joined()
        guard name.isItemName else { return }
        let child = RemotePath.join("/home/me", name)
        #expect(child.utf8.filter { $0 == UInt8(ascii: "/") }.count == 3 && isSame(RemotePath.name(of: child), name), "\(Array(name.utf8))")
    }

    @Test(arguments: 0..<200)
    func archivePathsKeepTheirPartsAndNeverClimbOut(seed: Int) {
        var random = Random(seed)
        let parts = (0..<Int.random(in: 0...6, using: &random)).map { _ in random.chance(5) ? ".." : random.pick(Self.oddNames + [".", ""]) }
        let kept = parts.filter { $0 != "." && !$0.isEmpty }
        guard let path = ArchiveEntry.cleanPath(parts.joined(separator: "/")) else {
            #expect(kept.isEmpty || kept.contains(".."))
            return
        }
        #expect(isSame(path, kept.joined(separator: "/")) && !kept.contains(".."))
        #expect(isSame(path.lastPathPart, kept.last!) && isSame(path.parentPath, kept.dropLast().joined(separator: "/")))
        let location = ArchiveLocation(archive: URL(fileURLWithPath: "/a.zip"), path: path)
        #expect(location.ancestors.count == kept.count + 1 && location.ancestors.last == location)
        #expect(location.url.archiveLocation.map { isSame($0.path, path) } == true)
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

    /// Links are stored as links, whatever makes the archive. Only relative ones come back the same: 7-Zip makes absolute ones
    /// point into the folder it extracts to, so that an archive can't reach the rest of the disk.
    @Test(arguments: 0..<40)
    func compressedItemsExtractToTheSameItems(seed: Int) throws {
        var random = Random(seed)
        let source = try TestDirectory(), outside = try TestDirectory()
        try makeTree(in: source, &random)
        for path in try snapshot(source.url).keys.sorted() where random.chance(30) {
            let target = random.chance(20) ? "missing" : path.lastPathPart
            try FileManager.default.createSymbolicLink(atPath: source.path(path + " link").path, withDestinationPath: target)
        }
        var options = Archives.Options(format: random.pick(Archives.Format.allCases), level: random.pick([.store, .fastest, .normal]))
        if random.chance(40) { options.password = UUID().uuidString }
        options.encryptNames = random.chance(50)
        let items = try FileManager.default.contentsOfDirectory(at: source.url, includingPropertiesForKeys: nil)
        let archive = try Archives.compress(items, options: options, named: "Archive", in: outside.url)
        let extracted = try Archives.extractToFolder(archive, password: options.password)
        #expect(try snapshot(extracted) == snapshot(source.url))
    }

    /// 7-Zip's errors contain the archive's path and the items' names, which must not pass for its own words about a password.
    @Test(arguments: 0..<20)
    func damagedArchivesNeverAskForAPassword(seed: Int) throws {
        var random = Random(seed)
        let words = ["Encrypted", "wrong password", "ERROR: Wrong password", "Cannot open encrypted archive. Wrong password?", "Data Error in encrypted file. Wrong password", "notes", "\n"]
        func name() -> String { (0..<3).map { _ in random.pick(words) }.joined(separator: random.pick(["", " ", " : "])) }
        let directory = try TestDirectory(), folder = try directory.folder(name())
        let item = folder.appendingPathComponent(name() + ".txt")
        try Data("some plain text".utf8).write(to: item)
        let archive = try Archives.compress([item], options: Archives.Options(format: .zip, level: .store), named: name(), in: folder)
        var data = try Data(contentsOf: archive)
        data.replaceSubrange(try #require(data.range(of: Data("plain".utf8))), with: Data("XXXXX".utf8))
        try data.write(to: archive)
        let failure = #expect(throws: Archives.Failure.self) { try Archives.extractToFolder(archive) }
        #expect(failure?.message.hasPrefix("ERROR: CRC Failed : ") == true)
        try Data(repeating: 0x42, count: 512).write(to: archive)
        #expect(throws: Archives.Failure.self) { try Archives.list(archive) }
        #expect(throws: Archives.Failure.self) { try Archives.extractToFolder(archive) }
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
            : chosen.map { random.chance(60) ? random.pick(names + ["A.TXT", "d.txt", "new", "B.txt", "ß", "SS", "ss"]) : $0 }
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

    /// An archive made on Linux can hold names this disk takes for one: differing only in case, or in how "é" is spelled.
    @Test(arguments: 0..<30)
    func namesTheDiskTakesForOneAreAllExtracted(seed: Int) throws {
        var random = Random(seed)
        let directory = try TestDirectory()
        let names = ["ж.txt", "Ж.txt", "AB.txt", "Ab.txt", "ab.txt", "other.txt", "é.txt", "e\u{301}.txt", "É.txt", "ß", "ss", "\u{301}x",
                     "Icon\r", " a ", "*", "\"b\"", "-c", "@d"]
            .shuffled(using: &random).prefix(Int.random(in: 1...18, using: &random))
        let format = random.pick(["zip", "tar", "tar.gz"]), archive = directory.path("names.\(format)")
        // The disk can't hold all these files, so tar takes their names, in octal, from a list.
        var list = "#mtree\ndir type=dir mode=755\n"
        for (index, name) in names.enumerated() {
            try directory.file("\(index)", contents: "\(index)")
            list += "dir/" + name.utf8.map { String(format: "\\%03o", $0) }.joined() + " type=file mode=644 contents=\(index)\n"
        }
        try directory.file("names.mtree", contents: list)
        try runTool("/usr/bin/tar", ["-c", "-a", "-f", archive.path, "@names.mtree"], in: directory.url, environment: ["LC_ALL": "en_US.UTF-8"])

        func contents(_ folder: URL) throws -> [String] { try snapshot(folder).values.filter { $0 != "folder" }.sorted() }
        let all = names.indices.map(String.init).sorted()
        #expect(try contents(Archives.extractToFolder(archive)) == all, "\(format) \(names)")

        guard Archives.isBrowsable(archive) else { return }
        let catalog = ArchiveCatalog()
        let locations = try catalog.children(of: ArchiveLocation(archive: archive, path: "dir")).map { ArchiveLocation(archive: archive, path: $0.path) }
        #expect(locations.count == names.count && catalog.unpackedSize(of: ["dir"], in: archive) == Int64(all.joined().count))
        _ = try ArchiveDirectory.extractKeepingBoth([ArchiveLocation(archive: archive, path: "dir")], from: archive, into: directory.folder("folder"), catalog: catalog)
        #expect(try contents(directory.path("folder")) == all)
        _ = try ArchiveDirectory.extractKeepingBoth(locations, from: archive, into: directory.folder("chosen"), catalog: catalog)
        #expect(try contents(directory.path("chosen")) == all)
        // Each copy is the item it was asked for.
        let copies = try ArchiveDirectory.extractToTemporaryFolder(locations.map(\.url), catalog: catalog)
        defer { copies.forEach { try? FileManager.default.removeItem(at: $0) } }
        for (copy, location) in zip(copies, locations) {
            let index = names.firstIndex { isSame($0, location.name) }
            #expect(try String(contentsOf: copy, encoding: .utf8) == index.map(String.init), "\(format) \(location.name)")
        }
    }

    /// Items with equal names (in any case) from several folders, copied or moved together: none is lost.
    @Test(arguments: 0..<40)
    func transfersKeepEveryItem(seed: Int) async throws {
        var random = Random(seed)
        let directory = try TestDirectory(), errors = ErrorCollector() // a failure would otherwise wait for a click on its alert
        let sources = try (0..<Int.random(in: 2...8, using: &random)).map {
            try directory.file("from\($0)/" + random.pick(["r.pdf", "R.pdf", "r (2).pdf", "x", "ß", "SS", "ς", "Σ", "é", "e\u{301}"]), contents: "\($0)")
        }
        let destination = try directory.folder("to"), kind = random.pick([FileTransfer.Kind.copy, .move])
        let result = await FileTransfers.shared.run(kind, sources, into: destination)
        #expect(result.error == nil && errors.errors.isEmpty)
        #expect(try snapshot(destination).values.sorted() == sources.indices.map(String.init).sorted())
        #expect(sources.allSatisfy { FileOperations.exists($0) == (kind == .copy) })
    }

    /// Whatever the folder holds, is chosen (also things in it already) and is answered, on this Mac and on a server: every item
    /// gets a name of its own, and only what the user agreed to is replaced, never an item that is chosen itself.
    @Test(arguments: 0..<300)
    func plannedTransfersNeverClash(seed: Int) async throws {
        var random = Random(seed), answers = Random(seed + 1_000)
        let directory = try TestDirectory(), folder = try directory.folder("to"), endpoint = uniqueEndpoint()
        try FileManager.default.createSymbolicLink(at: directory.path("link"), withDestinationURL: folder)
        let isRemote = random.chance(50), kind = random.pick([FileTransfer.Kind.copy, .move])
        func location(_ path: String) -> URL { isRemote ? endpoint.url(path: directory.path(path).path) : directory.path(path) }
        let names = ["r.pdf", "R.pdf", "r (2).pdf", "r - Copy.pdf", "x", "é", "e\u{301}"]
        for name in names where random.chance(40) { try directory.file("to/" + name) }
        let inside = try directory.names(in: "to").map { location("to/" + $0) }.filter { _ in random.chance(40) }
        let outside = (0..<Int.random(in: 0...5, using: &random)).map { location("from\($0)/" + random.pick(names)) }
        let sources = (inside + outside).shuffled(using: &random)
        // The folder can be reached through a link too. On a server that isn't looked into.
        let destination = location(isRemote ? "to" : random.pick(["to", "link"]))

        var answer: ConflictResolver.Choice?, alerts = 0
        let conflicts = ConflictResolver(kind: kind, destination: destination)
        conflicts.ask = { _ in
            let choices: [(NSApplication.ModalResponse, ConflictResolver.Choice)] = [
                (.alertFirstButtonReturn, .replace), (.alertSecondButtonReturn, .keepBoth), (.alertThirdButtonReturn, .skip), (.cancel, .cancel),
            ]
            let choice = answers.pick(choices)
            answer = choice.1
            return choice.0
        }
        func planner(_ sources: [URL]) -> TransferPlanner? {
            TransferPlanner(kind, sources, into: destination, conflicts: conflicts, alert: { _, _ in alerts += 1 }, uniqueURL: {
                RemoteTransfers.child(destination, FileOperations.uniqueURL(named: $0, in: folder, copySuffix: $1, reserved: $2).lastPathComponent)
            })
        }
        #expect(planner(sources + [location("")]) == nil && alerts == 1, "a folder can't go into itself")

        var plan = try #require(planner(sources)), taken: Set<String> = []
        for source in sources {
            let name = RemoteTransfers.name(of: source), isInside = inside.contains(source)
            answer = nil
            let place: (destination: URL, replacesExisting: Bool)?
            do {
                place = try await plan.place(source, isTaken: FileOperations.exists(folder.appendingPathComponent(name)))
            } catch is CopyEngine.Cancelled {
                #expect(answer == .cancel)
                return
            }
            #expect((place == nil) == (isInside && kind == .move || answer == .skip) && answer != .cancel)
            guard let place else { continue }
            let chosen = RemoteTransfers.name(of: place.destination), key = FileOperations.nameKey(chosen)
            #expect(RemoteTransfers.parent(of: place.destination) == destination && taken.insert(key).inserted, "\(chosen) is used twice")
            #expect(place.replacesExisting == (answer == .replace) && FileOperations.exists(folder.appendingPathComponent(chosen)) == place.replacesExisting)
            let isChosenItself = inside.contains { FileOperations.nameKey(RemoteTransfers.name(of: $0)) == key }
            #expect(!place.replacesExisting || !isChosenItself, "\(chosen) would be gone before its own turn")
        }
        #expect(alerts == 1)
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

    /// A replacement on a server whose connection drops at any step, also while recovering, ends with the old item or the new
    /// one in place, never neither, and nothing of it left behind.
    @Test(arguments: 0..<120)
    func replacementsSurviveDroppedConnections(seed: Int) async throws {
        var random = Random(seed)
        let local = try TestDirectory(), remote = try TestDirectory(), errors = ErrorCollector(), endpoint = uniqueEndpoint()
        let target = try remote.file("data.txt", contents: "old"), server = FakeRemoteFileSystem()
        let steps = ["list", "makeDirectory", "upload", "rename", "rename", "removeFile", "removeDirectory"]
        var drops = (0..<Int.random(in: 1...3, using: &random)).map { _ in
            (step: random.pick(steps), after: Int.random(in: 0...3, using: &random), applied: random.chance(50))
        }
        // A folder the server made without saying so might be someone else's, so it's left alone.
        let mayLeaveFolder = drops.contains { $0.step == "makeDirectory" && $0.applied }
        func dropLater() {
            if let drop = drops.popLast() { server.simulateConnectionDrop(drop.step, afterCalls: drop.after, applied: drop.applied) }
        }
        let connections = RemoteConnections { _ in
            defer { dropLater() }
            return server.reconnect()
        }
        dropLater()
        connections.install(server, for: endpoint)

        var transfers = RemoteTransfers(transfers: .shared)
        transfers.connections = connections
        transfers.conflicts = { kind, destination in
            let resolver = ConflictResolver(kind: kind, destination: destination)
            resolver.ask = { _ in .alertFirstButtonReturn } // Replace
            return resolver
        }
        let failed: Bool
        let source: URL
        switch Int.random(in: 0..<3, using: &random) {
        case 0:
            source = try local.file("data.txt", contents: "new")
            failed = await transfers.run(.copy, [source], into: endpoint.url(path: remote.url.path)).error != nil
        case 1:
            source = try remote.file("other/data.txt", contents: "new")
            failed = await transfers.run(.move, [endpoint.url(path: source.path)], into: endpoint.url(path: remote.url.path)).error != nil
        default:
            source = try local.file("data.txt", contents: "new")
            failed = await (try? connections.upload(source, replacing: target.path, on: endpoint) { _ in }) == nil
        }
        // Later use of the server finishes what a drop left undone.
        for _ in 0..<5 { _ = try? await connections.fileSystem(for: endpoint) }

        let found = try String(contentsOf: target, encoding: .utf8)
        #expect(found == "new" || failed && found == "old" && FileOperations.exists(source))
        #expect(connections.journal.swaps.isEmpty && (failed || errors.errors.isEmpty))
        let left = try snapshot(remote.url).filter { $0.key.contains(".foldera-") }
        #expect(left.isEmpty || mayLeaveFolder && left.values.allSatisfy { $0 == "folder" }, "\(left)")
    }

    /// A replacement found half done in any state, also by connections that drop while they settle it: the item in place stays, or
    /// else the old one returns. While it isn't clear which of the two to keep, nothing changes.
    @Test(arguments: 0..<200)
    func interruptedReplacementsAreSettledSafely(seed: Int) async throws {
        var random = Random(seed)
        let remote = try TestDirectory(), preferences = try TestPreferences(), endpoint = uniqueEndpoint(), server = FakeRemoteFileSystem()
        let isUpload = random.chance(50), source = isUpload ? "to/.foldera-NEW.part/payload" : "from/data.txt"
        let swap = PendingSwap(endpoint: endpoint, path: remote.path("to/data.txt").path, source: remote.path(source).path,
                               backupDirectory: remote.path("to/.foldera-OLD.old").path, stagingDirectory: isUpload ? remote.path("to/.foldera-NEW.part").path : nil)
        // Another client may have removed any part of it, or the whole folder.
        let hasFolder = random.chance(85), hasTarget = hasFolder && random.chance(50), hasBackup = hasFolder && random.chance(60)
        let hasSource = (hasFolder || !isUpload) && random.chance(50)
        for (path, contents, exists) in [("to/data.txt", "in place", hasTarget), ("to/.foldera-OLD.old/payload", "old", hasBackup), (source, "new", hasSource)] {
            if exists {
                try remote.file(path, contents: contents)
            } else if hasFolder, random.chance(50) {
                try remote.folder((path as NSString).deletingLastPathComponent)
            }
        }
        let before = try snapshot(remote.url)
        SwapJournal(defaults: preferences.defaults).add(swap)

        var drops = (0..<Int.random(in: 0...3, using: &random)).map { _ in
            (step: random.pick(["list", "rename", "removeFile", "removeDirectory"]), after: Int.random(in: 0...3, using: &random), applied: random.chance(50))
        }
        let connections = RemoteConnections(connector: { _ in
            if let drop = drops.popLast() { server.simulateConnectionDrop(drop.step, afterCalls: drop.after, applied: drop.applied) }
            return server.reconnect()
        }, journal: SwapJournal(defaults: preferences.defaults))
        for _ in 0..<5 { _ = try? await connections.fileSystem(for: endpoint) }

        let after = try snapshot(remote.url), left = SwapJournal(defaults: preferences.defaults).swaps
        if hasTarget, hasBackup, hasSource {
            #expect(after == before && left == [swap])
            await #expect(throws: RemoteError.replacementConflict(swap.path, swap.backup)) { try await connections.perform(endpoint) { _ in } }
        } else {
            #expect(after["to/data.txt"] == (hasTarget ? "in place" : hasBackup ? "old" : nil) && left.isEmpty)
            #expect(isUpload || after[source] == (hasSource ? "new" : nil), "what is moved belongs to the user")
            #expect(!after.keys.contains { $0.contains(".foldera-") })
        }
    }

    /// Whatever is typed, sorted, hidden or selected, commands act only on items on screen, in the order shown.
    @Test(arguments: 0..<25)
    func selectionsAreAlwaysItemsOnScreen(seed: Int) async throws {
        var random = Random(seed)
        let directory = try TestDirectory(), preferences = try TestPreferences()
        for name in ["b.txt", "a10.txt", "a2.txt", ".hidden", ".h2", "c.pdf"] { try directory.file(name, contents: name) }
        try directory.folder("Z"); try directory.folder("y/inner")
        let settings = AppSettings(defaults: preferences.defaults)
        let tab = try await loadedTab(directory.url, settings: settings)
        for _ in 0..<12 {
            switch Int.random(in: 0..<6, using: &random) {
            case 0: tab.selectAll()
            case 1: tab.invertSelection()
            case 2: settings.showHiddenFiles.toggle()
            case 3: tab.sort = SortOrder(field: random.pick(SortField.allCases), ascending: random.chance(50))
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

    /// Back, Forward and the history menus against a plain list of the folders visited, where the same folder comes up often.
    @Test(arguments: 0..<60)
    func historyIsAListWithAPositionInIt(seed: Int) throws {
        var random = Random(seed)
        let directory = try TestDirectory()
        let folders = try ["a", "b", "c"].map { try directory.folder($0) }
        let tab = BrowserTab(url: folders[0])
        var visited = [folders[0]], position = 0
        for _ in 0..<30 {
            switch Int.random(in: 0..<5, using: &random) {
            case 0, 1:
                let folder = random.pick(folders)
                tab.navigate(to: folder)
                guard folder != visited[position] else { break }
                visited = visited[...position] + [folder]
                position += 1
            case 2:
                tab.goBack()
                position = max(position - 1, 0)
            case 3:
                tab.goForward()
                position = min(position + 1, visited.count - 1)
            default:
                let steps = Int.random(in: 0...4, using: &random), back = random.chance(50)
                tab.jump(steps: steps, back: back)
                let target = position + (back ? -steps : steps)
                if visited.indices.contains(target) { position = target }
            }
            #expect(tab.url == visited[position])
            #expect(tab.backHistory == visited[..<position].reversed() && tab.forwardHistory == Array(visited[(position + 1)...]))
        }
    }

    /// The disk decides: two names are one item exactly when their keys are equal.
    @Test(arguments: 0..<300)
    func nameKeysAgreeWithTheDisk(seed: Int) throws {
        var random = Random(seed)
        let directory = try TestDirectory()
        let letters = ["a", "A", "ß", "ẞ", "s", "S", "σ", "ς", "Σ", "ı", "I", "i", "İ", "ﬁ", "f", "é", "e\u{301}", "É", "µ", "μ", "K"]
        let first = (0..<Int.random(in: 1...2, using: &random)).map { _ in random.pick(letters) }.joined()
        // Often another spelling of the same name, as two unrelated ones are seldom equal.
        let second = random.chance(30) ? random.pick(letters) : random.pick([
            first.uppercased(), first.lowercased(), first.capitalized, first.decomposedStringWithCanonicalMapping,
            first.precomposedStringWithCanonicalMapping, first.replacingOccurrences(of: "ß", with: "ss"),
        ])
        try directory.file(first)
        let areOne = FileOperations.exists(directory.path(second))
        #expect(FileOperations.uniqueURL(named: second, in: directory.url).lastPathComponent == second || areOne)
        #expect((FileOperations.nameKey(first) == FileOperations.nameKey(second)) == areOne, "\(first) \(second)")
        // Changing only the case is a rename, not a clash with itself.
        if areOne { #expect(throws: Never.self) { try FileOperations.rename(directory.path(first), to: second) } }
    }

    /// Search results can hold a folder and things inside it; Delete and Move must reach all of them, however their paths are
    /// spelled, and Undo bring all back.
    @Test(arguments: 0..<40)
    func itemsChosenWithTheirFolderAreDeletedAndMoved(seed: Int) async throws {
        var random = Random(seed)
        let directory = try TestDirectory(), destination = try TestDirectory(), outside = try TestDirectory(), errors = ErrorCollector()
        try outside.file("kept.txt")
        try makeTree(in: directory, &random, links: outside.url)
        let before = try snapshot(directory.url)
        let top = directory.url.path, spellings = [top, "/private" + top, top + "/../" + directory.url.lastPathComponent]
        let chosen = before.keys.sorted().filter { _ in random.chance(60) }.shuffled(using: &random)
            .map { URL(fileURLWithPath: random.pick(spellings) + "/" + $0) }
        let undo = FileUndo()
        if random.chance(50) {
            undo.record(.trashed(try FileOperations.trash(chosen)), name: "Delete")
        } else {
            let result = await FileTransfers.shared.run(.move, chosen, into: destination.url)
            #expect(result.error == nil && errors.errors.isEmpty)
            #expect(Set(result.results.map(\.lastPathComponent)) == Set(chosen.map(\.lastPathComponent)))
            undo.record(FileChange(result, kind: .move), name: "Move")
        }
        #expect(!chosen.contains(where: FileOperations.exists))
        #expect(try snapshot(outside.url) == ["kept.txt": "payload"], "only the links to it were chosen")
        #expect(undo.undo() == nil)
        #expect(try snapshot(directory.url) == before && snapshot(destination.url).isEmpty)
    }

    /// Items only the server tells apart are each found, downloaded and deleted as themselves.
    @Test(arguments: 0..<40)
    func serverItemsAreToldApartByTheirBytes(seed: Int) async throws {
        var random = Random(seed)
        let disk = try TestDirectory(), local = try TestDirectory(), preferences = try TestPreferences(), errors = ErrorCollector()
        let server = ByteExactServer(root: disk.url), endpoint = uniqueEndpoint()
        RemoteConnections.shared.install(server, for: endpoint)
        let names = ["a.txt", "A.txt", "a (2).txt", "é", "e\u{301}", "É", "\u{301}x", "ß", "ss"].shuffled(using: &random).prefix(Int.random(in: 1...9, using: &random))
        try await server.makeDirectory("/top")
        for (index, name) in names.enumerated() {
            if random.chance(30) {
                try await server.makeDirectory("/top/" + name)
                try server.write("\(index)", to: "/top/" + name + "/inside")
            } else {
                try server.write("\(index)", to: "/top/" + name)
            }
        }
        let entries = try await server.list("/top")
        #expect(Set(entries.map { Array($0.name.utf8) }) == Set(names.map { Array($0.utf8) }))
        for entry in entries {
            #expect(try await server.unfollowedEntry(at: entry.path).map { isSame($0.path, entry.path) } == true, "\(entry.path)")
        }

        func files(_ folder: URL) throws -> [String] { try snapshot(folder).values.filter { $0 != "folder" }.sorted() }
        let everything = names.indices.map(String.init).sorted(), transfers = RemoteTransfers(transfers: .shared)
        _ = try await transfers.run(.copy, [endpoint.url(path: "/top")], into: local.folder("whole"))
        #expect(try files(local.path("whole")) == everything, "\(names)")
        _ = try await transfers.run(.copy, entries.map { endpoint.url(path: $0.path) }, into: local.folder("each"))
        #expect(try files(local.path("each")) == everything, "\(names)")
        #expect(errors.errors.isEmpty)

        let tab = try await loadedTab(endpoint.url(path: "/top"), settings: AppSettings(defaults: preferences.defaults))
        let chosen = tab.visibleItems.filter { _ in random.chance(50) }
        BrowserTab.confirmRemoteDelete = { _ in true }
        defer { BrowserTab.confirmRemoteDelete = { _ in false } }
        tab.selection = Set(chosen.map(\.url))
        tab.trashSelection()
        try await eventually { tab.visibleItems.count == names.count - chosen.count && !tab.isLoading }
        #expect(Set(tab.visibleItems.map(\.url)).isDisjoint(with: chosen.map(\.url)))
    }
}
