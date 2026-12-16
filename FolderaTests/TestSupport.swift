import Foundation
import Testing
@testable import Foldera

/// Each test owns its files; cleanup also runs when an expectation throws.
nonisolated final class TestDirectory: Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderaTests-\(UUID())").normalizedFileURL
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func path(_ name: String) -> URL { url.appendingPathComponent(name).normalizedFileURL }

    @discardableResult
    func folder(_ name: String) throws -> URL {
        let target = path(name)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        return target
    }

    @discardableResult
    func file(_ name: String, contents: String = "payload") throws -> URL {
        let target = path(name)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: target)
        return target
    }

    func text(_ name: String) throws -> String { try String(contentsOf: path(name), encoding: .utf8) }

    /// The names of the items in the folder, or in one inside it, sorted.
    func names(in folder: String = "") throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: path(folder).path).sorted() }
}

@MainActor
final class TestPreferences {
    let name = "FolderaTests.\(UUID())"
    let defaults: UserDefaults

    init() throws { defaults = try #require(UserDefaults(suiteName: name)) }

    deinit { UserDefaults.standard.removePersistentDomain(forName: name) }
}

/// A deadline reports the failed condition instead of silently continuing after a fixed sleep.
@MainActor
func eventually(timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(condition())
}

/// A tab that has finished reading its folder.
@MainActor
func loadedTab(_ url: URL, settings: AppSettings = .shared) async throws -> BrowserTab {
    let tab = BrowserTab(url: url, settings: settings)
    try await eventually { !tab.isLoading }
    return tab
}

extension Archives {
    /// Compresses into `archive`, or beside it under a free name.
    @discardableResult
    nonisolated static func compress(_ items: [URL], format: Format = .zip, options: Options? = nil, to archive: URL, progress: TransferProgress? = nil) throws -> URL {
        try compress(items, options: options ?? Options(format: format), named: archive.lastPathComponent, in: archive.deletingLastPathComponent(), progress: progress)
    }
}

/// Runs a command-line tool and returns what it prints. A tool that fails fails the test, with that as the message.
@discardableResult
nonisolated func runTool(_ tool: String, _ arguments: [String], in directory: URL? = nil, environment: [String: String]? = nil) throws -> String {
    let process = Process(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    if let directory { process.currentDirectoryURL = directory }
    if let environment { process.environment = environment }
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: tool, code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: text])
    }
    return text
}
