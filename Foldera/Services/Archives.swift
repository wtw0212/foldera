import Foundation

/// Zip, 7z and unzip for the context menu.
///
/// Extraction uses the bundled 7-Zip (`7zz`, see ThirdParty/7-Zip), which reads zip, 7z, rar (incl. RAR5),
/// split archives, iso, cab and more, including password-protected ones. tar-based archives
/// (tar.gz, tgz…) go through the system's bsdtar instead, which unpacks both layers in one step.
/// Both refuse absolute paths and ".." entries. Nothing is ever extracted over existing items:
/// archives unpack into a fresh folder, or a staging folder whose contents then move in under unique names.
nonisolated enum Archives {
    /// Longest first, so "x.tar.gz" matches "tar.gz" rather than "gz".
    private static let suffixes = [
        "tar.gz", "tar.bz2", "tar.xz", "7z.001", "zip.001",
        "zip", "7z", "rar", "tar", "tgz", "tbz", "tbz2", "txz", "gz", "bz2", "xz", "iso", "cab", "wim", "lzh", "arj",
    ]
    private static let tarSuffixes: Set<String> = ["tar.gz", "tar.bz2", "tar.xz", "tar", "tgz", "tbz", "tbz2", "txz"]

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The archive is encrypted: ask for a password (again, when `wasWrong`) and retry.
    struct PasswordRequired: Error {
        let archive: URL
        let wasWrong: Bool
    }

    enum Format: String, CaseIterable, Sendable { case zip, sevenZip

        var fileExtension: String { self == .zip ? "zip" : "7z" }
    }

    /// 7-Zip's compression levels (-mx).
    enum Level: Int, CaseIterable, Sendable { case store = 0, fastest = 1, normal = 5, maximum = 7, ultra = 9 }

    /// How a password-protected zip is encrypted: AES-256 is strong; ZipCrypto is weak but opens almost anywhere.
    enum ZipEncryption: String, CaseIterable, Sendable { case aes256, zipCrypto }

    /// The "Compress to…" choices. The defaults are what the plain Compress commands do.
    struct Options: Sendable {
        var format: Format = .zip
        var level: Level = .normal
        /// Nil or empty: no encryption.
        var password: String?
        var zipEncryption: ZipEncryption = .aes256
        /// 7z only: also hides the names of the items inside until the password is given.
        var encryptNames = true

        var hasPassword: Bool { password?.isEmpty == false }

        /// Zip passwords are bytes without a declared encoding, so 7-Zip only takes printable ASCII for them.
        static func isValidPassword(_ password: String, for format: Format) -> Bool {
            format == .sevenZip || password.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
        }
    }

    /// The bundled 7-Zip console program, in Foldera.app/Contents/MacOS.
    static var sevenZip: URL? { Bundle.main.url(forAuxiliaryExecutable: "7zz") }

    static var canCreate7z: Bool { sevenZip != nil }

    /// True for archives Foldera can extract. Later parts of split archives (".002", ".part2.rar")
    /// are left out: extracting the first part reads the rest.
    static func isArchive(_ url: URL) -> Bool {
        suffix(of: url) != nil && !isLaterVolume(url)
    }

    private static func isLaterVolume(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if let range = name.range(of: #"\.part0*(\d+)\.rar$"#, options: .regularExpression) {
            let digits = name[range].filter(\.isNumber)
            return Int(digits) != 1
        }
        if let range = name.range(of: #"\.(7z|zip)\.\d{3}$"#, options: .regularExpression) {
            return !name[range].hasSuffix(".001")
        }
        return false
    }

    /// "photos.tar.gz" → "photos", "movie.part1.rar" → "movie".
    static func baseName(of url: URL) -> String {
        let name = url.lastPathComponent
        guard let suffix = suffix(of: url) else { return (name as NSString).deletingPathExtension }
        var base = String(name.dropLast(suffix.count + 1))
        if let part = base.range(of: #"\.part\d+$"#, options: [.regularExpression, .caseInsensitive]) {
            base.removeSubrange(part)
        }
        return base.isEmpty ? name : base
    }

    private static func suffix(of url: URL) -> String? {
        let name = url.lastPathComponent.lowercased()
        return suffixes.first { name.hasSuffix("." + $0) }
    }

    // MARK: Extract

    /// Extracts into a new folder named after the archive, in `parent` (next to the archive by default). Returns that folder.
    static func extractToFolder(_ archive: URL, in parent: URL? = nil, password: String? = nil, progress: TransferProgress? = nil, totalBytes: Int64 = 0) throws -> URL {
        let folder = FileOperations.uniqueURL(named: baseName(of: archive), in: parent ?? archive.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try extract(archive, into: folder, password: password, progress: progress, totalBytes: totalBytes)
        } catch {
            try? FileManager.default.removeItem(at: folder) // ours, created above
            throw error
        }
        return folder
    }

    /// Extracts the archive's contents into `folder` itself, keeping both when names clash.
    /// Returns the items that were added.
    static func extractHere(_ archive: URL, into folder: URL, password: String? = nil, progress: TransferProgress? = nil, totalBytes: Int64 = 0) throws -> [URL] {
        let fm = FileManager.default
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        defer { try? fm.removeItem(at: staging) }
        try extract(archive, into: staging, password: password, progress: progress, totalBytes: totalBytes)
        return try publishExtractedItems(fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil), into: folder, progress: progress)
    }

    /// A later failure must retain the receipts for files already moved out of staging.
    static func publishExtractedItems(_ items: [URL], into folder: URL, progress: TransferProgress? = nil) throws -> [URL] {
        var added: [URL] = []
        do {
            for item in items {
                if progress?.isCancelled == true { throw CopyEngine.Cancelled() }
                let destination = FileOperations.uniqueURL(named: item.lastPathComponent, in: folder)
                try FileManager.default.moveItem(at: item, to: destination)
                added.append(destination)
            }
        } catch {
            if added.isEmpty { throw error }
            throw FileChange.Failure(cause: error, remaining: .created(added))
        }
        return added
    }

    /// Extracts the whole archive, or only `entries` (paths inside it, as `list` gives them, with their folders).
    /// `progress` gets 7-Zip's percentage of `totalBytes`, and cancelling it stops the extraction.
    static func extract(_ archive: URL, into directory: URL, password: String? = nil, entries: [String] = [],
                        progress: TransferProgress? = nil, totalBytes: Int64 = 0) throws {
        let useTar = suffix(of: archive).map(tarSuffixes.contains) ?? false
        // Progress is reported as a share of what 7-Zip unpacks, so the archive's growth isn't measured.
        let meter = progress.map { CompressionMeter(progress: $0, archive: directory, total: totalBytes, name: archive.lastPathComponent) }
        guard !useTar || !entries.isEmpty, let sevenZip else {
            try extractTar(archive, into: directory, meter: meter)
            meter?.complete()
            return
        }
        do {
            // The password goes in on stdin, so it never shows up in the process list. Without one,
            // 7-Zip reads an empty line and reports a wrong password for encrypted archives.
            // -aot: keep both of two names this disk can't tell apart ("a.txt" and "A.txt"), or the last would replace the first.
            var selection = ["-xr!__MACOSX"]
            // Names go in a file, as Process respells "é" in arguments and 7-Zip then finds no such item. Quotes keep spaces at
            // the ends. A line can't hold the "\r" in the name of a folder's custom icon, so that one is an argument.
            let listed = entries.filter { !$0.utf8.contains(UInt8(ascii: "\r")) }, unlisted = entries.filter { $0.utf8.contains(UInt8(ascii: "\r")) }
            let list = FileManager.default.temporaryDirectory.appendingPathComponent("Foldera-\(UUID().uuidString).txt")
            defer { try? FileManager.default.removeItem(at: list) }
            // -spd: entry names are matched literally, so "*" or "?" in a name isn't a wildcard.
            if !entries.isEmpty { selection = ["-spd"] }
            if !listed.isEmpty {
                try Data(listed.map { "\"\($0)\"\n" }.joined().utf8).write(to: list, options: .withoutOverwriting)
                selection += ["-scsUTF-8", "-i@" + list.path]
            }
            try run(sevenZip, ["x", "-y", "-aot", "-spod", "-bso0", meter == nil ? "-bsp0" : "-bsp1"] + selection + ["-o" + directory.path, "--", archive.path] + unlisted,
                    input: (password ?? "") + "\n", meter: meter, handleLine: percentLine(meter))
        } catch let failure as Failure where isPasswordFailure(failure) {
            throw PasswordRequired(archive: archive, wasWrong: password != nil)
        }
        meter?.complete()
    }

    /// On a disk that ignores case, tar lets "A.txt" replace "a.txt": the replaced ones are then taken out with 7-Zip and kept
    /// under another name. tar does the rest because it keeps Mac metadata and reads a .tar.gz in one step.
    private static func extractTar(_ archive: URL, into directory: URL, meter: CompressionMeter?) throws {
        var names: Set<String> = [], clash = false
        // __MACOSX holds Finder metadata copies that only clutter the result.
        // Without a UTF-8 locale, tar prints letters other than A-Z as octal codes.
        try run(URL(fileURLWithPath: "/usr/bin/tar"), ["-x", "-v", "-f", archive.path, "-C", directory.path, "--exclude", "__MACOSX"],
                environment: ["LC_ALL": "en_US.UTF-8"], meter: meter) { line in
            guard line.hasPrefix("x ") else { return false }
            if !line.hasSuffix("/"), !names.insert(FileOperations.nameKey(line)).inserted { clash = true }
            return !line.contains(": ") // "x name: why it failed"
        }
        guard clash, let sevenZip, try directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames != true else { return }
        let fm = FileManager.default
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: directory, create: true)
        defer { try? fm.removeItem(at: staging) }
        var tar = archive
        if suffix(of: archive) != "tar" {
            try run(sevenZip, ["x", "-y", "-bso0", "-bsp0", "-o" + staging.path, "--", archive.path], meter: meter)
            tar = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil).first ?? archive
        }
        let files = try list(tar).filter { !$0.isDirectory && !$0.path.pathParts.contains("__MACOSX") }
        var replaced: [[ArchiveEntry]] = Dictionary(grouping: files) { FileOperations.nameKey($0.path) }.values.filter { $0.count > 1 }
            .map { same in
                // Of one name listed twice only the last counts, as in any tar; the last of all is the one on the disk.
                Array(same.indices.filter { index in !same[(index + 1)...].contains { $0.path.utf8.elementsEqual(same[index].path.utf8) } }.map { same[$0] }.dropLast())
            }
        while case let round = replaced.compactMap(\.first), !round.isEmpty {
            let folder = staging.appendingPathComponent(UUID().uuidString)
            try extract(tar, into: folder, entries: round.map(\.rawPath))
            for entry in round {
                let parent = directory.appendingPathComponent(entry.parent)
                try fm.moveItem(at: folder.appendingPathComponent(entry.path), to: FileOperations.uniqueURL(named: entry.name, in: parent))
            }
            replaced = replaced.map { Array($0.dropFirst()) }
        }
    }

    /// "-bsp1" redraws "  42% 12 - name" in place.
    private static func percentLine(_ meter: CompressionMeter?) -> (String) -> Bool {
        { line in
            guard let match = line.firstMatch(of: #/^\s*(\d+)%/#), let percent = Int(match.1) else { return false }
            meter?.reached(percent: percent)
            return true
        }
    }

    /// Matches 7-Zip's own wording where it prints it, because its errors also contain the archive's path and item names.
    private static func isPasswordFailure(_ failure: Failure) -> Bool {
        failure.message.contains(#/(?m)^ERROR: ([\w ]+ in encrypted \w+\. )?Wrong password|^(ERROR: /.* : )?Cannot open encrypted archive\. Wrong password\?$/#)
    }

    // MARK: Browse

    /// True for archives whose folders Foldera can show without extracting them first. tar.gz and the like
    /// are two layers (7-Zip would only show the .tar inside), so they're extracted instead.
    static func isBrowsable(_ url: URL) -> Bool {
        guard sevenZip != nil, isArchive(url), let suffix = suffix(of: url) else { return false }
        return suffix == "tar" || !tarSuffixes.contains(suffix)
    }

    /// Every item in the archive, read from its directory without extracting anything. An archive whose
    /// names are encrypted needs its password for this; one with only encrypted contents doesn't.
    static func list(_ archive: URL, password: String? = nil) throws -> [ArchiveEntry] {
        guard let sevenZip else { throw Failure(message: "7-Zip isn’t available.") }
        // Read line by line: the whole text is several times the size of what is kept of it.
        var listing = ListingReader()
        do {
            try run(sevenZip, ["l", "-slt", "-ba", "--", archive.path], input: (password ?? "") + "\n") { listing.read($0) }
        } catch let failure as Failure where isPasswordFailure(failure) {
            throw PasswordRequired(archive: archive, wasWrong: password != nil)
        }
        listing.finishItem()
        return listing.entries
    }

    /// Reads `7zz l -slt` blocks ("Path = …", "Size = …", one blank line between items). A block has some 17 lines and a large
    /// archive 100,000 blocks, so the lines that don't matter here are only compared with the start of those that do.
    struct ListingReader {
        private struct Item {
            let path: String
            var isDirectory = false
            var isSymlink = false
            var size: Int64?
            var modified: Date?
        }

        private(set) var entries: [ArchiveEntry] = []
        private var item: Item?

        /// False for lines that aren't about an item, such as error messages.
        mutating func read(_ line: String) -> Bool {
            if line.isEmpty { finishItem(); return true }
            func value(after key: String) -> String? {
                line.utf8.starts(with: key.utf8) ? String(line[line.utf8.index(line.startIndex, offsetBy: key.utf8.count)...]) : nil
            }
            // Path is first in each block; a second one starts the next item even without a blank line.
            if let path = value(after: "Path = ") {
                finishItem()
                item = Item(path: path)
            } else if item == nil {
                return false
            } else if let folder = value(after: "Folder = ") {
                if folder == "+" { item?.isDirectory = true }
            } else if let size = value(after: "Size = ") {
                item?.size = Int64(size)
            } else if let date = value(after: "Modified = ") {
                item?.modified = parseDate(date)
            } else if let attributes = value(after: "Attributes = ") {
                // Like "D drwxr-xr-x", "A -rw-r--r--" or "A lrwxr-xr-x".
                if attributes.hasPrefix("D") { item?.isDirectory = true }
                item?.isSymlink = attributes.utf8.split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false).dropFirst().contains { $0.first == UInt8(ascii: "l") }
            }
            return true
        }

        mutating func finishItem() {
            defer { item = nil }
            guard let item, let path = ArchiveEntry.cleanPath(item.path) else { return }
            entries.append(ArchiveEntry(rawPath: item.path, path: path, isDirectory: item.isDirectory, isSymlink: item.isSymlink,
                                        size: item.isDirectory ? nil : item.size, modified: item.modified))
        }
    }

    /// "2026-10-05 18:21:56.9865070", in local time.
    private static func parseDate(_ text: String) -> Date? {
        // Not a DateFormatter: at some 30 µs a date, those of a large archive would take seconds.
        text.withCString { text in // `rest` points into it
            var parts = tm()
            guard let rest = strptime(text, "%Y-%m-%d %H:%M:%S", &parts) else { return nil }
            let fraction = strtod(rest, nil)
            parts.tm_isdst = -1
            return Date(timeIntervalSince1970: Double(mktime(&parts)) + fraction)
        }
    }

    // MARK: Compress

    /// Where Compress puts the archive: next to the items, or in `fallback` when they're in different folders.
    static func folder(for items: [URL], fallback: URL) -> URL {
        let parents = Set(items.map { $0.deletingLastPathComponent().path })
        return parents.count == 1 ? items[0].deletingLastPathComponent() : fallback
    }

    /// The archive's name without its extension: the item's own name for one item, "Archive" for several.
    static func defaultName(for items: [URL]) -> String {
        items.count == 1 ? items[0].lastPathComponent : "Archive"
    }

    /// "Report" → "Report.zip". A name that already ends in the format's extension keeps it as typed.
    static func fileName(_ name: String, format: Format) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.lowercased().hasSuffix("." + format.fileExtension) ? name : "\(name).\(format.fileExtension)"
    }

    /// Compresses `items` into "<name>.<ext>" in `folder`, keeping both if that name is taken, also by a job that finishes first.
    /// `progress` gets bytes read from the items. Symbolic links are stored as links and never followed, so an archive holds
    /// only what was selected. The archive is made in a private folder, the only thing cleaned up after a failure.
    static func compress(_ items: [URL], options: Options, named name: String, in folder: URL, progress: TransferProgress? = nil) throws -> URL {
        if options.hasPassword, !Options.isValidPassword(options.password!, for: options.format) {
            throw Failure(message: L10n.text("ZIP passwords can only use English letters, digits and symbols.", language: .saved))
        }
        guard let first = items.first else { throw Failure(message: "Nothing to compress.") }
        // An archive inside a folder it compresses would end up holding part of itself.
        let name = fileName(name, format: options.format)
        for item in items { try FileOperations.rejectCopyIntoSource(item, to: folder.appendingPathComponent(name)) }
        if progress?.isCancelled == true { throw CopyEngine.Cancelled() }
        let fm = FileManager.default
        // Keep staging beside the destination, outside every selected directory, even when archiving the system temp folder.
        let staging = folder.appendingPathComponent(".foldera-compress-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(staging.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? fm.removeItem(at: staging) }
        let output = staging.appendingPathComponent("archive." + options.format.fileExtension)
        let parent = first.deletingLastPathComponent()
        let sameParent = items.allSatisfy { $0.deletingLastPathComponent().path == parent.path }
        let meter = try progress.map { progress in
            CompressionMeter(progress: progress, archive: output, total: try items.reduce(0) { try $0 + CopyEngine.size(of: $1, progress: progress) }, name: name)
        }
        if sameParent {
            try compress(items.map(\.lastPathComponent), in: parent, options: options, to: output, meter: meter)
        } else {
            // Search results from several folders: each item is copied (cloned on APFS, links kept as links)
            // into a staging folder under its own unique name, and archived from there.
            let sources = staging.appendingPathComponent("Items", isDirectory: true)
            try fm.createDirectory(at: sources, withIntermediateDirectories: false)
            var names: [String] = []
            for item in items {
                let copy = FileOperations.uniqueURL(named: item.lastPathComponent, in: sources)
                try CopyEngine.copy(item, to: copy, progress: TransferProgress(cancellationSource: progress), baseBytes: 0)
                names.append(copy.lastPathComponent)
            }
            try compress(names, in: sources, options: options, to: output, meter: meter)
        }
        while true {
            if progress?.isCancelled == true { throw CopyEngine.Cancelled() }
            let destination = FileOperations.uniqueURL(named: name, in: folder)
            do {
                if try !FileOperations.renameExclusively(output, to: destination) {
                    try CopyEngine.copy(output, to: destination, progress: TransferProgress(cancellationSource: progress), baseBytes: 0)
                }
                meter?.complete() // 7-Zip skips its last percentages when it finishes quickly
                progress?.setCurrentName(destination.lastPathComponent)
                return destination
            } catch where (error as? POSIXError)?.code == .EEXIST || (error as? CocoaError)?.code == .fileWriteFileExists {
                continue
            }
        }
    }

    /// Archives the items `names` in `directory`, each under its own name.
    private static func compress(_ names: [String], in directory: URL, options: Options, to archive: URL, meter: CompressionMeter?) throws {
        let items = names.map { directory.appendingPathComponent($0) }
        // A plain zip goes through ditto or zip, like Finder; anything else needs 7-Zip.
        let plainZip = options.format == .zip && options.level == .normal && !options.hasPassword
        if !plainZip {
            guard let sevenZip else { throw Failure(message: "7-Zip isn’t available.") }
            var arguments = ["a", options.format == .zip ? "-tzip" : "-t7z", "-mx=\(options.level.rawValue)"]
            if options.hasPassword {
                // A bare -p reads the password from stdin, so it never shows up in the process list.
                arguments.append("-p")
                switch options.format {
                case .zip: arguments.append(options.zipEncryption == .aes256 ? "-mem=AES256" : "-mem=ZipCrypto")
                case .sevenZip: if options.encryptNames { arguments.append("-mhe=on") }
                }
            }
            // Given full paths, 7-Zip stores each item under its own name (no parent folders). -snl keeps links.
            arguments += ["-spd", "-snl", "-y", "-bso0", meter == nil ? "-bsp0" : "-bsp1", "-xr!.DS_Store", "--", archive.path]
            try run(sevenZip, arguments + items.map(\.path), input: options.hasPassword ? options.password! + "\n" : nil,
                    meter: meter, handleLine: percentLine(meter))
        } else if items.count == 1 && !isSymbolicLink(items[0]) {
            // ditto keeps macOS metadata (resource forks, extended attributes) the way Finder does. It follows
            // a link given as its source, so a selected link goes to zip below; links inside a folder stay links.
            // For a file, --keepParent includes its containing directory instead of just the file.
            var arguments = ["-c", "-k", "--sequesterRsrc"]
            if try items[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                arguments.append("--keepParent")
            }
            if meter != nil { arguments.append("-V") }
            try run(URL(fileURLWithPath: "/usr/bin/ditto"), arguments + [items[0].path, archive.path], meter: meter) { line in
                // -V prints "copying file ./x ... " before and "1234 bytes for ./x" after each file.
                if let match = line.firstMatch(of: #/^(\d+) bytes for /#), let bytes = Int64(match.1) {
                    meter?.finished(bytes: bytes)
                    return true
                }
                return line.hasPrefix(">>> Copying ") || line.hasPrefix("copying file ")
            }
        } else {
            // -y stores links as links.
            // Relative operands start with ./ so names beginning with '-' cannot become zip options.
            try run(URL(fileURLWithPath: "/usr/bin/zip"), ["-r", "-y"] + (meter == nil ? ["-q"] : []) + [archive.path] + names.map { "./" + $0 } + ["-x", "*.DS_Store"],
                    in: directory, meter: meter) { zipLine($0, in: directory, meter: meter) }
        }
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    /// zip prints "  adding: name (deflated 12%)" once a file is in the archive.
    private static func zipLine(_ line: String, in directory: URL, meter: CompressionMeter?) -> Bool {
        guard let start = line.range(of: "adding: "), let end = line.range(of: " (", options: .backwards), start.upperBound <= end.lowerBound else {
            return false
        }
        let name = String(line[start.upperBound..<end.lowerBound])
        let item = directory.appendingPathComponent(name)
        let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) // a link's own size, not its target's
        meter?.finished(bytes: values?.isDirectory == true ? 0 : Int64(values?.fileSize ?? 0))
        return true
    }

    /// Turns a compressor's output into byte progress. Between files it counts the archive's growth,
    /// up to what is left, so a single large file still moves the bar.
    private final class CompressionMeter: @unchecked Sendable {
        private let lock = NSLock()
        private let progress: TransferProgress
        private let archive: URL
        private let total: Int64
        private var completed: Int64 = 0
        private var archiveAtLastFile: Int64 = 0
        private var byPercent = false

        init(progress: TransferProgress, archive: URL, total: Int64, name: String? = nil) {
            self.progress = progress
            self.archive = archive
            self.total = total
            progress.setCurrentName(name ?? archive.lastPathComponent)
        }

        var isCancelled: Bool { progress.isCancelled }

        func finished(bytes: Int64) {
            let size = archiveSize
            lock.withLock {
                completed = min(total, completed + bytes)
                archiveAtLastFile = size
            }
            update()
        }

        func reached(percent: Int) {
            lock.withLock {
                byPercent = true
                completed = max(completed, total * Int64(min(100, percent)) / 100)
            }
            update()
        }

        func complete() {
            lock.withLock { completed = total; byPercent = true }
            update()
        }

        func update() {
            let size = archiveSize
            let value = lock.withLock {
                byPercent ? completed : completed + min(total - completed, max(0, size - archiveAtLastFile))
            }
            progress.setCompleted(value)
        }

        private var archiveSize: Int64 {
            Int64((try? archive.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    // MARK: Process

    /// Runs a tool and waits. `handleLine` sees each output line (with a `meter` also split at "\r" and backspaces, which
    /// redraw progress) and returns true for lines that don't belong in error messages. Cancelling the `meter` stops the tool.
    private static func run(_ tool: URL, _ arguments: [String], in directory: URL? = nil, environment: [String: String]? = nil, input: String? = nil,
                            meter: CompressionMeter? = nil, handleLine: ((String) -> Bool)? = nil) throws {
        if meter?.isCancelled == true { throw CopyEngine.Cancelled() }
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        if let environment { process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
        if let directory { process.currentDirectoryURL = directory }
        let output = Pipe()
        process.standardError = output
        process.standardOutput = output
        let stdin = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        try process.run()
        if let input {
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
        if let meter {
            // Output can pause for a long time on a large file, so cancelling and the growth estimate run on their own.
            nonisolated(unsafe) let running = process
            Thread.detachNewThread {
                while running.isRunning {
                    if meter.isCancelled { running.terminate() }
                    meter.update()
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
        }
        var kept = Data(), pending = Data()
        // Without the pool, every chunk read would stay in memory until the end.
        while case let chunk = autoreleasepool(invoking: { output.fileHandleForReading.availableData }), !chunk.isEmpty {
            guard let handleLine else { kept.append(chunk); continue }
            pending.append(chunk)
            let lines = pending.split(omittingEmptySubsequences: false) { $0 == 0x0A || meter != nil && ($0 == 0x0D || $0 == 0x08) }
            pending = lines.last.map { Data($0) } ?? Data()
            for line in lines.dropLast() {
                let text = String(decoding: line, as: UTF8.self)
                if !handleLine(text), !text.trimmingCharacters(in: .whitespaces).isEmpty { kept.append(line + [0x0A]) }
            }
        }
        if handleLine?(String(decoding: pending, as: UTF8.self)) != true { kept.append(pending) }
        process.waitUntilExit()
        if meter?.isCancelled == true { throw CopyEngine.Cancelled() }
        guard process.terminationStatus == 0 else {
            let message = String(data: kept, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "tar: ", with: "")
                .replacingOccurrences(of: "(?m)^x ", with: "", options: .regularExpression)
            throw Failure(message: message?.isEmpty == false ? message! : "\(tool.lastPathComponent) failed (\(process.terminationStatus)).")
        }
    }
}
