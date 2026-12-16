import Foundation
import Testing
@testable import Foldera

struct FileSearchTests {
    private let directory: TestDirectory
    private var root: URL { directory.url }

    init() throws {
        directory = try TestDirectory()
        for path in ["top report.pdf", "a/notes.txt", "a/b/c/deep Report.pdf", "a/.hidden report.pdf",
                     "Demo.app/inside report.txt", ".hidden/secret report.txt"] { try directory.file(path) }
    }

    /// The names of the items found in `root`.
    private func names(_ query: String, hidden: Bool = false) async -> Set<String> {
        Set(await find(query, in: root, includeHidden: hidden).map(\.name))
    }

    private func find(_ query: String, in folder: URL, includeHidden: Bool = false, scope: FileSearch.Scope = .subfolders,
                      filters: FileSearch.Filters = .init()) async -> [FileItem] {
        var found: [FileItem] = []
        for await batch in FileSearch.run(in: folder, query: query, includeHidden: includeHidden, scope: scope, filters: filters) { found += batch }
        return found
    }

    @Test(arguments: [
        (" report ", "Trip REPORT.pdf", true),
        ("cafe", "Café.txt", true),
        ("*.PDF", "report.pdf", true),
        ("*.pdf", "report.pdf.bak", false),
        ("file?.txt", "file1.txt", true),
        ("file?.txt", "file10.txt", false),
        ("[draft]", "report [draft].txt", true),
        ("100%", "100% complete.txt", true),
        ("no-match", "report.pdf", false),
    ])
    func plainTextAndWildcardMatching(query: String, name: String, matches: Bool) {
        #expect(FileSearch.Matcher(query).matches(name) == matches)
    }

    @Test func findsMatchesInNestedFolders() async {
        #expect(await names("report") == ["top report.pdf", "deep Report.pdf"])
    }

    @Test func includesHiddenItemsWhenAsked() async {
        #expect(await names("report", hidden: true) == ["top report.pdf", "deep Report.pdf", ".hidden report.pdf", "secret report.txt"])
    }

    @Test func supportsWildcards() async {
        #expect(await names("*.txt") == ["notes.txt"])
        #expect(await names("?") == ["a", "b", "c"])
    }

    @Test func folderScopeAndCombinedFilters() async throws {
        let directory = try TestDirectory()
        let image = try directory.file("recent.png")
        let old = try directory.file("old.png")
        try directory.file("notes.txt")
        try directory.file("nested/other.png")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: old.path)
        let filters = FileSearch.Filters(kind: .images, modified: .week, size: .small)
        #expect(await find("*.png", in: directory.url, scope: .folder, filters: filters).map(\.url) == [image])
        #expect(!filters.matches(FileItem(url: old)))
    }

    @Test func sizeBoundariesAndMissingMetadata() throws {
        let endpoint = try #require(URL(string: "sftp://user@host/")?.remoteEndpoint)
        func item(_ size: Int64?) -> FileItem {
            FileItem(remote: RemoteEntry(path: "/file.txt", isDirectory: false, isSymlink: false, size: size, modified: nil, permissions: nil), endpoint: endpoint)
        }
        #expect(FileSearch.Filters(size: .small).matches(item(999_999)))
        #expect(!FileSearch.Filters(size: .small).matches(item(1_000_000)))
        #expect(FileSearch.Filters(size: .medium).matches(item(1_000_000)))
        #expect(!FileSearch.Filters(size: .medium).matches(item(100_000_000)))
        #expect(FileSearch.Filters(size: .large).matches(item(100_000_000)))
        #expect(!FileSearch.Filters(size: .large).matches(item(nil)))
        #expect(!FileSearch.Filters(modified: .today).matches(item(0)))
    }

    @Test func resultLimitAppliesAfterMetadataFilters() async throws {
        let directory = try TestDirectory()
        for index in 0...FileSearch.maxResults {
            try directory.file("\(index).txt", contents: "")
        }
        try directory.file("only.png")
        #expect(await find("", in: directory.url).count == FileSearch.maxResults)
        #expect(await find("", in: directory.url, filters: FileSearch.Filters(kind: .images)).map(\.name) == ["only.png"])
    }

    @Test func largeSearchStreamsEveryMatchAndMissingRootFinishes() async throws {
        let directory = try TestDirectory()
        for index in 0..<2_150 { try directory.file("match\(index).txt", contents: "") }
        var urls = Set<URL>(), batches: [Int] = []
        for await batch in FileSearch.run(in: directory.url, query: "match", includeHidden: false) {
            batches.append(batch.count)
            urls.formUnion(batch.map(\.url))
        }
        // Results stream in batches of at most 1,000 (or whatever arrived in the last 200 ms).
        #expect(urls.count == 2_150 && batches.count >= 3 && batches.allSatisfy { $0 <= 1_000 })
        #expect(await find("*", in: directory.path("missing"), includeHidden: true).isEmpty)
    }
}
