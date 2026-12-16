import Foundation
import Testing
@testable import Foldera

struct ArchivesTests {
    @Test func namesAndDetection() {
        #expect(Archives.baseName(of: URL(fileURLWithPath: "/x/photos.tar.gz")) == "photos")
        #expect(Archives.baseName(of: URL(fileURLWithPath: "/x/Report.ZIP")) == "Report")
        #expect(Archives.isArchive(URL(fileURLWithPath: "/x/a.7z")))
        #expect(!Archives.isArchive(URL(fileURLWithPath: "/x/a.txt")))
        // Split archives: only the first part is offered; the rest are read through it.
        #expect(Archives.isArchive(URL(fileURLWithPath: "/x/movie.part1.rar")))
        #expect(!Archives.isArchive(URL(fileURLWithPath: "/x/movie.part2.rar")))
        #expect(Archives.isArchive(URL(fileURLWithPath: "/x/big.7z.001")))
        #expect(!Archives.isArchive(URL(fileURLWithPath: "/x/big.7z.002")))
        #expect(Archives.baseName(of: URL(fileURLWithPath: "/x/movie.part01.rar")) == "movie")
        #expect(Archives.baseName(of: URL(fileURLWithPath: "/x/big.7z.001")) == "big")
    }

    @Test func compressThenExtractRoundTrips() throws {
        let directory = try TestDirectory()
        let folder = try directory.folder("docs")
        try "hello".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "world".write(to: directory.path("b.txt"), atomically: true, encoding: .utf8)

        let single = try Archives.compress([folder], to: directory.path("docs.zip"))
        let multi = try Archives.compress([folder, directory.path("b.txt")], to: directory.path("Archive.zip"))

        // Extract to its own folder: "docs" exists, so the new folder is "docs (2)".
        let extracted = try Archives.extractToFolder(single)
        #expect(extracted.lastPathComponent == "docs (2)")
        #expect(try String(contentsOf: extracted.appendingPathComponent("docs/a.txt"), encoding: .utf8) == "hello")

        // Extract here never overwrites: both names already exist, so both get kept as copies.
        let added = try Archives.extractHere(multi, into: directory.url).map(\.lastPathComponent).sorted()
        #expect(added == ["b (2).txt", "docs (3)"])
        #expect(try String(contentsOf: directory.path("b.txt"), encoding: .utf8) == "world")
    }

    @Test func partialPublicationRetainsUndoReceipts() throws {
        let source = try TestDirectory(), destination = try TestDirectory()
        let first = try source.file("first.txt", contents: "KEEP")
        let partial = try #require(#expect(throws: FileChange.Failure.self) {
            try Archives.publishExtractedItems([first, source.path("missing.txt")], into: destination.url)
        })
        let published = destination.path("first.txt")
        #expect(partial.remaining.createdURLs == [published])
        #expect(try String(contentsOf: published, encoding: .utf8) == "KEEP")
        let undo = FileUndo()
        undo.record(partial.remaining, name: "Extract")
        #expect(undo.undo() == nil && !FileOperations.exists(published))
    }

    @Test(arguments: [(Archives.Format.zip, 1), (.zip, 2), (.sevenZip, 2)])
    func compressingReportsProgress(format: Archives.Format, itemCount: Int) throws {
        let directory = try TestDirectory()
        var items: [URL] = []
        for index in 0..<itemCount {
            let folder = directory.path("folder \(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for file in 0..<3 { try Data(repeating: UInt8(file), count: 200_000).write(to: folder.appendingPathComponent("\(file).bin")) }
            items.append(folder)
        }
        let progress = TransferProgress()
        let archive = try Archives.compress(items, format: format, to: directory.path("Archive"), progress: progress)
        #expect(FileManager.default.fileExists(atPath: archive.path))
        #expect(progress.completedBytes == Int64(itemCount * 600_000), "progress reaches the full size")
    }

    @Test func cancellingCompressionRemovesThePartialArchive() throws {
        let directory = try TestDirectory()
        let file = directory.path("big.bin")
        try Data(repeating: 7, count: 1_000_000).write(to: file)
        let progress = TransferProgress()
        progress.cancel()
        #expect(throws: CopyEngine.Cancelled.self) { try Archives.compress([file], to: directory.path("big.bin.zip"), progress: progress) }
        #expect(!FileManager.default.fileExists(atPath: directory.path("big.bin.zip").path))
    }

    @Test(arguments: [Archives.Format.zip, .sevenZip])
    func concurrentCompressionsKeepSeparateArchives(format: Archives.Format) async throws {
        let directory = try TestDirectory()
        let sources = try (0..<4).map { try directory.file("\($0).txt", contents: String(repeating: "\($0)", count: 1_000_000)) }
        let jobs = sources.map { source in
            Task.detached {
                try Archives.compress([source], options: Archives.Options(format: format), named: "Archive", in: directory.url)
            }
        }
        var archives: [URL] = []
        for job in jobs { archives.append(try await job.value) }
        #expect(Set(archives).count == sources.count)
        for (source, archive) in zip(sources, archives) {
            #expect(try entries(of: archive) == [source.lastPathComponent])
            let extracted = try Archives.extractToFolder(archive)
            #expect(try Data(contentsOf: extracted.appendingPathComponent(source.lastPathComponent)) == Data(contentsOf: source))
        }
    }

    @Test(arguments: ["file", "directory", "symlink", "dangling symlink"])
    func compressionNeverChangesAnExistingDestination(kind: String) throws {
        let directory = try TestDirectory()
        let source = try directory.file("note.txt", contents: "new")
        let target = try directory.file("target", contents: "KEEP")
        let archive = directory.path("existing.7z")
        switch kind {
        case "file": try Data("KEEP".utf8).write(to: archive)
        case "directory": try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
        default: try FileManager.default.createSymbolicLink(atPath: archive.path, withDestinationPath: kind == "symlink" ? target.path : directory.path("missing").path)
        }
        #expect(try Archives.compress([source], format: .sevenZip, to: archive) == directory.path("existing (2).7z"))
        #expect(FileOperations.exists(archive))
        if kind == "file" { #expect(try String(contentsOf: archive, encoding: .utf8) == "KEEP") }
        if kind.contains("symlink") { #expect(try FileManager.default.destinationOfSymbolicLink(atPath: archive.path) == (kind == "symlink" ? target.path : directory.path("missing").path)) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "KEEP")
        // A failed job under the same name must also leave the existing item alone.
        #expect(throws: (any Error).self) { try Archives.compress([directory.path("missing-source")], format: .sevenZip, to: archive) }
        #expect(FileOperations.exists(archive))
        let failed = directory.path("failed.7z")
        #expect(throws: (any Error).self) { try Archives.compress([directory.path("missing-source")], format: .sevenZip, to: failed) }
        #expect(!FileOperations.exists(failed))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).allSatisfy { !$0.hasPrefix(".foldera-compress-") })
    }

    @Test(arguments: [Archives.Format.zip, .sevenZip])
    func compressionAndExtractionTreatWildcardCharactersLiterally(format: Archives.Format) throws {
        let directory = try TestDirectory()
        let selected = try directory.file("a?.txt", contents: "selected")
        _ = try directory.file("ab.txt", contents: "unselected")
        var options = Archives.Options(format: format, level: .fastest)
        options.password = UUID().uuidString
        options.encryptNames = false
        let archive = directory.path("selection." + format.fileExtension)
        try Archives.compress([selected], options: options, to: archive)
        #expect(try entries(of: archive) == ["a?.txt"])
        let output = try directory.folder("Extract * Here")
        try Archives.extract(archive, into: output, password: options.password)
        #expect(try String(contentsOf: output.appendingPathComponent("a?.txt"), encoding: .utf8) == "selected")
        #expect(!FileOperations.exists(directory.path("Extract selection Here")))
    }

    @Test(arguments: [Archives.Format.zip, .sevenZip])
    func cancellingMultiFolderCompressionStopsBeforeCopying(format: Archives.Format) throws {
        let directory = try TestDirectory()
        let first = try directory.file("a/first.txt", contents: "KEEP")
        let missing = directory.path("b/missing.txt")
        let progress = TransferProgress()
        progress.cancel()
        let archive = directory.path("cancelled.zip")
        #expect(throws: CopyEngine.Cancelled.self) {
            try Archives.compress([first, missing], format: format, to: archive, progress: progress)
        }
        #expect(!FileOperations.exists(archive))
        #expect(try String(contentsOf: first, encoding: .utf8) == "KEEP")
    }

    /// Staging has its own byte counter, but cancellation must still propagate from the compression job.
    @Test func stagingCopiesShareCancellationWithoutAdvancingCompressionProgress() throws {
        let directory = try TestDirectory()
        let source = try directory.file("source.txt", contents: "KEEP")
        let job = TransferProgress(), staging = TransferProgress(cancellationSource: job)
        try CopyEngine.copy(source, to: directory.path("first.txt"), progress: staging, baseBytes: 0)
        #expect(job.completedBytes == 0 && !staging.isCancelled)
        job.cancel()
        #expect(throws: CopyEngine.Cancelled.self) {
            try CopyEngine.copy(source, to: directory.path("second.txt"), progress: staging, baseBytes: 0)
        }
        #expect(!FileOperations.exists(directory.path("second.txt")))
        #expect(try String(contentsOf: source, encoding: .utf8) == "KEEP")
    }

    @Test(arguments: ["-notes", "-m", "-@"])
    func selectedLinksBeginningWithADashAreLiteralZipOperands(name: String) throws {
        let directory = try TestDirectory()
        let target = try directory.file("private.txt", contents: "SECRET")
        let link = directory.path(name)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.lastPathComponent)
        let archive = directory.path("selection.zip")
        try Archives.compress([link], to: archive)
        #expect(try entries(of: archive) == [name])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.lastPathComponent)
        #expect(try String(contentsOf: target, encoding: .utf8) == "SECRET")
    }

    /// Paths stored in `archive`, as 7-Zip lists them (macOS metadata left out).
    private func entries(of archive: URL) throws -> [String] {
        let output = try runTool(#require(Archives.sevenZip).path, ["l", "-slt", "-ba", archive.path])
        return output.split(separator: "\n").compactMap { line in
            line.hasPrefix("Path = ") ? String(line.dropFirst(7)) : nil
        }.filter { !$0.hasPrefix("__MACOSX") }.sorted()
    }

    /// Selected links and links inside selected folders are archived as links: their targets (here outside the
    /// selection) never end up in the archive, whichever way it is made.
    @Test(arguments: [Archives.Format.zip, .sevenZip], ["link", "folder", "same parent", "several folders"])
    func compressingStoresSymbolicLinksAsLinks(format: Archives.Format, selection: String) throws {
        let directory = try TestDirectory()
        let fm = FileManager.default
        try directory.file("private/secret.txt", contents: "SECRET")
        for folder in ["a/docs", "b/docs"] { try directory.file("\(folder)/note.txt", contents: "doc") }
        try fm.createSymbolicLink(atPath: directory.path("a/docs/inner").path, withDestinationPath: "../../private")
        try fm.createSymbolicLink(atPath: directory.path("a/top").path, withDestinationPath: "../private")
        let a = directory.path("a"), b = directory.path("b")
        let items: [URL] = switch selection {
        case "link": [a.appendingPathComponent("top")]
        case "folder": [a.appendingPathComponent("docs")]
        case "same parent": [a.appendingPathComponent("docs"), a.appendingPathComponent("top")]
        default: [a.appendingPathComponent("docs"), b.appendingPathComponent("docs"), a.appendingPathComponent("top")]
        }

        let archive = try Archives.compress(items, format: format, to: directory.path("Archive"))
        let stored = try entries(of: archive)
        #expect(!stored.contains { $0.hasSuffix("secret.txt") }, "a link's target is never archived: \(stored)")
        if selection != "folder" { #expect(stored.contains("top")) }
        if selection != "link" { #expect(stored.contains("docs/inner") && stored.contains("docs/note.txt")) }
        if selection == "several folders" {
            #expect(stored.filter { $0.hasSuffix("/note.txt") }.count == 2, "same-named items from different folders are both kept")
        }
        // Compressing several folders' items never touches the originals.
        #expect(try fm.destinationOfSymbolicLink(atPath: a.appendingPathComponent("top").path) == "../private")
    }

    @Test func sevenZipIsBundled() {
        #expect(Archives.sevenZip != nil)
        #expect(Bundle.main.url(forResource: "7-Zip-License", withExtension: "txt") != nil)
    }

    @Test func sevenZipRoundTripAndTarGz() throws {
        let directory = try TestDirectory()
        let folder = try directory.folder("photos")
        try "jpg".write(to: folder.appendingPathComponent("1.jpg"), atomically: true, encoding: .utf8)

        let archive = try Archives.compress([folder], format: .sevenZip, to: directory.path("photos"))
        #expect(archive.lastPathComponent == "photos.7z")
        let out = try Archives.extractToFolder(archive)
        #expect(try String(contentsOf: out.appendingPathComponent("photos/1.jpg"), encoding: .utf8) == "jpg")

        // tar.gz unpacks both layers in one go (bsdtar), not just to a .tar.
        let tgz = directory.path("photos.tar.gz")
        try runTool("/usr/bin/tar", ["-czf", tgz.path, "photos"], in: directory.url)
        let fromTar = try Archives.extractToFolder(tgz)
        #expect(FileManager.default.fileExists(atPath: fromTar.appendingPathComponent("photos/1.jpg").path))
    }

    @Test func encryptedArchiveAsksForPasswordAndRejectsWrongOne() throws {
        let directory = try TestDirectory()
        let source = try directory.file("secret.txt", contents: "s3cret")
        let archive = directory.path("locked.7z")
        try runTool(#require(Archives.sevenZip).path, ["a", "-bso0", "-bsp0", "-pletmein", "-mhe=on", archive.path, source.path])

        for password in [nil, "nope"] {
            let needed = #expect(throws: Archives.PasswordRequired.self) { try Archives.extractToFolder(archive, password: password) }
            #expect(needed?.wasWrong == (password != nil))
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path("locked").path))
        let out = try Archives.extractToFolder(archive, password: "letmein")
        #expect(try String(contentsOf: out.appendingPathComponent("secret.txt"), encoding: .utf8) == "s3cret")
    }

    /// Which characters a throwaway passphrase uses; it is generated per run, never written in the source.
    enum Phrase { case none, ascii, unicode }

    @Test(arguments: [
        (Archives.Options(format: .zip, level: .maximum, zipEncryption: .aes256), Phrase.ascii),
        (Archives.Options(format: .zip, level: .store, zipEncryption: .zipCrypto), .ascii),
        (Archives.Options(format: .zip, level: .fastest), .none),
        (Archives.Options(format: .sevenZip, level: .ultra, encryptNames: true), .unicode),
        (Archives.Options(format: .sevenZip, level: .store, encryptNames: false), .ascii),
    ])
    func compressingWithOptionsRoundTrips(options: Archives.Options, phrase: Phrase) throws {
        var options = options
        switch phrase {
        case .none: break
        case .ascii: options.password = UUID().uuidString + " !~"
        case .unicode: options.password = UUID().uuidString + " äö 中文"
        }
        let directory = try TestDirectory()
        let folder = try directory.folder("docs")
        try "hello".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "a.txt")

        let archive = directory.path(Archives.fileName("My Docs", format: options.format))
        try Archives.compress([folder], options: options, to: archive, progress: TransferProgress())

        if options.hasPassword {
            // With progress, as the app extracts: 7-Zip then prints its errors between percentages.
            for password in [nil, "nope"] {
                let needed = #expect(throws: Archives.PasswordRequired.self) {
                    try Archives.extractToFolder(archive, password: password, progress: TransferProgress())
                }
                #expect(needed?.wasWrong == (password != nil))
            }
        }
        let out = try Archives.extractToFolder(archive, password: options.password)
        #expect(out.lastPathComponent == "My Docs")
        #expect(try String(contentsOf: out.appendingPathComponent("docs/a.txt"), encoding: .utf8) == "hello")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: out.appendingPathComponent("docs/link").path) == "a.txt")
    }

    @Test func compressOptionsValidateNamesPasswordsAndDestinations() throws {
        #expect(Archives.fileName("Report", format: .zip) == "Report.zip")
        #expect(Archives.fileName(" Report.ZIP ", format: .zip) == "Report.ZIP")
        #expect(Archives.fileName("Report.zip", format: .sevenZip) == "Report.zip.7z")
        #expect(Archives.Options.isValidPassword("Ab1 !~", for: .zip))
        #expect(!Archives.Options.isValidPassword("密碼", for: .zip))
        #expect(Archives.Options.isValidPassword("密碼", for: .sevenZip))

        let directory = try TestDirectory()
        let file = try directory.file("a.txt", contents: "a")
        let zip = directory.path("a.zip")
        #expect(throws: Archives.Failure.self) {
            try Archives.compress([file], options: Archives.Options(format: .zip, password: "密碼"), to: zip)
        }
        #expect(!FileManager.default.fileExists(atPath: zip.path))
        // An archive inside a folder it compresses would contain itself.
        #expect(throws: FileOperations.OperationError.self) {
            try Archives.compress([directory.url], options: Archives.Options(format: .sevenZip), to: directory.path("self.7z"))
        }
    }

    private func parseListing(_ output: String) -> [ArchiveEntry] {
        var listing = Archives.ListingReader()
        for line in output.components(separatedBy: "\n") { _ = listing.read(line) }
        listing.finishItem()
        return listing.entries
    }

    @Test func listingLeavesErrorsForTheMessage() {
        var listing = Archives.ListingReader()
        let lines = ["ERROR: /a/Path = b.7z : Cannot open encrypted archive. Wrong password?", "", "Path = a", "Comment = one", "two", "", "Warnings: 1"]
        #expect(lines.map { listing.read($0) } == [false, true, true, true, true, true, false])
        #expect(listing.entries.map(\.path) == ["a"])
    }

    @Test func listedDatesKeepTheirFractionInLocalTime() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        for (text, fraction) in [("2026-10-05 18:21:56.9865070", 0.986507), ("2020-07-01 12:00:00.5", 0.5), ("1980-01-01 00:00:00", 0)] {
            let expected = try #require(formatter.date(from: String(text.prefix(19)))).addingTimeInterval(fraction)
            let listed = try #require(parseListing("Path = a\nModified = \(text)\n").first?.modified)
            #expect(abs(listed.timeIntervalSince(expected)) < 0.000_01, "\(text)")
        }
        for text in ["garbage", "", "2026-10"] { #expect(parseListing("Path = a\nModified = \(text)\n").first?.modified == nil) }
    }

    @Test func listingReadsEntriesAndImpliedFolders() throws {
        let output = """
        Path = docs/a b.txt
        Folder = -
        Size = 12
        Modified = 2026-10-05 18:21:56.5
        Attributes =  -rw-r--r--

        Path = docs/link
        Size = 5
        Attributes =  lrwxr-xr-x

        Path = ../escape.txt
        Size = 1

        Path = top
        Attributes = D drwxr-xr-x
        """
        let entries = parseListing(output)
        #expect(entries.map(\.path) == ["docs/a b.txt", "docs/link", "top"])
        #expect(entries[0].size == 12 && entries[0].modified != nil && !entries[0].isDirectory)
        #expect(entries[1].isSymlink && entries[2].isDirectory && entries[2].size == nil)

        let location = ArchiveLocation(archive: URL(fileURLWithPath: "/tmp/My #1 100%.7z"), path: "/docs//中文/./")
        #expect(location.path == "docs/中文" && location.name == "中文")
        #expect(location.url.archiveLocation == location && location.url.isInArchive && !location.url.isFileURL)
        #expect(location.parent == ArchiveLocation(archive: location.archive, path: "docs"))
        #expect(location.ancestors.map(\.name) == ["My #1 100%.7z", "docs", "中文"])
        #expect(ArchiveLocation(archive: location.archive).parent == nil)
        #expect(FileKind.of(ArchiveLocation(archive: location.archive, path: "x/photo.png").url, type: nil) == .image)
    }

    @Test func catalogListsFoldersOfARealArchive() throws {
        let directory = try TestDirectory()
        try directory.file("docs/sub/a.txt", contents: "a")
        // zip -D leaves folders out, so "docs" and "docs/sub" exist only in the files' paths.
        let archive = directory.path("docs.zip")
        try runTool("/usr/bin/zip", ["-q", "-r", "-D", archive.path, "docs"], in: directory.url)

        let catalog = ArchiveCatalog()
        let top = try catalog.children(of: ArchiveLocation(archive: archive))
        #expect(top.map(\.name) == ["docs"] && top[0].isDirectory)
        #expect(try catalog.children(of: ArchiveLocation(archive: archive, path: "docs")).map(\.name) == ["sub"])
        #expect(try catalog.children(of: ArchiveLocation(archive: archive, path: "docs/sub")).map(\.name) == ["a.txt"])
        #expect(throws: CocoaError.self) { try catalog.children(of: ArchiveLocation(archive: archive, path: "nope")) }
        let out = try directory.folder("out")
        let landed = try ArchiveDirectory.extract([ArchiveLocation(archive: archive, path: "docs/sub")], from: archive, into: out, catalog: catalog)
        #expect(landed.count == 1 && landed[0].path.hasSuffix("/docs/sub"))
        #expect(try String(contentsOf: landed[0].appendingPathComponent("a.txt"), encoding: .utf8) == "a")
        #expect(Archives.isBrowsable(archive) && !Archives.isBrowsable(directory.path("x.tar.gz")))
    }

    @Test func listingsAreFreedOnceNothingShowsThem() async throws {
        let directory = try TestDirectory()
        let archive = directory.path("a.zip"), catalog = ArchiveCatalog(keepTime: 0.2)
        try Archives.compress([directory.file("a.txt")], to: archive)
        let names = try Set(catalog.children(of: ArchiveLocation(archive: archive)).map(\.name))
        #expect(catalog.entry("a.txt", in: archive) != nil, "kept for a moment after its last use")
        var held = catalog.listing(of: archive)
        try await Task.sleep(for: .milliseconds(500))
        #expect(held != nil && catalog.entry("a.txt", in: archive) != nil, "kept while a tab holds it")
        catalog.keep(try #require(held))
        held = nil
        #expect(catalog.entry("a.txt", in: archive) != nil, "and for a moment after the tab leaves")
        try await eventually { catalog.entry("a.txt", in: archive) == nil }
        #expect(try Set(catalog.children(of: ArchiveLocation(archive: archive)).map(\.name)) == names, "and read again when needed")
        try await eventually { catalog.listing(of: archive) == nil }
    }

    private func contents(of folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map { try String(contentsOf: $0, encoding: .utf8) }.sorted()
    }

    /// `tar -r` adds a newer copy of a file after the old one.
    @Test func theLastOfAFilesCopiesInATarIsExtracted() throws {
        let directory = try TestDirectory()
        let file = try directory.file("a.txt", contents: "old"), archive = directory.path("a.tar")
        try runTool("/usr/bin/tar", ["-c", "-f", archive.path, "a.txt"], in: directory.url)
        try "new".write(to: file, atomically: true, encoding: .utf8)
        try runTool("/usr/bin/tar", ["-r", "-f", archive.path, "a.txt"], in: directory.url)
        #expect(try contents(of: Archives.extractToFolder(archive)) == ["new"])
        let items = try ArchiveDirectory.extractKeepingBoth([ArchiveLocation(archive: archive, path: "a.txt")], from: archive, into: directory.folder("out"), catalog: ArchiveCatalog())
        #expect(try items.map { try String(contentsOf: $0, encoding: .utf8) } == ["new"])
    }

    @Test func tarFailuresNameTheItem() throws {
        let directory = try TestDirectory()
        try directory.file("dir/a.txt")
        let archive = directory.path("a.tar"), out = try directory.folder("out/dir")
        try runTool("/usr/bin/tar", ["-c", "-f", archive.path, "dir/a.txt"], in: directory.url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: out.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: out.path) }
        let failure = #expect(throws: Archives.Failure.self) { try Archives.extract(archive, into: out.deletingLastPathComponent()) }
        #expect(failure?.message.hasPrefix("dir/a.txt: ") == true, "\(failure?.message ?? "")")
    }

    @Test func brokenArchiveReportsErrorAndLeavesNoFolder() throws {
        let directory = try TestDirectory()
        let bad = try directory.file("bad.zip", contents: "not a zip")
        #expect(throws: Archives.Failure.self) { try Archives.extractToFolder(bad) }
        #expect(!FileManager.default.fileExists(atPath: directory.path("bad").path))
    }
}

struct FileKindTests {
    @Test func classifiesCommonFiles() {
        func kind(_ name: String) -> FileKind { FileKind.of(URL(fileURLWithPath: "/x/" + name), type: nil) }
        #expect(kind("a.jpg") == .image)
        #expect(kind("a.mp4") == .video)
        #expect(kind("a.mp3") == .audio)
        #expect(kind("a.zip") == .archive)
        #expect(kind("a.7z") == .archive)
        #expect(kind("a.rar") == .archive)
        #expect(kind("a.dmg") == .diskImage)
        #expect(kind("a.bin") != .archive)
        #expect(kind("a.pdf") == .pdf)
        #expect(kind("a.docx") == .document)
        #expect(kind("a.xlsx") == .spreadsheet)
        #expect(kind("a.pptx") == .presentation)
        #expect(kind("a.swift") == .code)
        #expect(kind("a.sh") == .script)
        #expect(kind("a.txt") == .text)
    }
}
