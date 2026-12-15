import Foundation
import Testing
@testable import Foldera

@MainActor
struct BrowserTabTests {
    private let directory: TestDirectory
    private let preferences: TestPreferences

    init() throws {
        directory = try TestDirectory()
        preferences = try TestPreferences()
    }

    private func loadedTab(at url: URL? = nil) async throws -> BrowserTab {
        let tab = BrowserTab(url: url ?? directory.url, settings: AppSettings(defaults: preferences.defaults))
        try await eventually { !tab.isLoading }
        try #require(tab.loadError == nil)
        return tab
    }

    @Test func pagesWithoutFoldersDontTurnOffSearchingSubfoldersForGood() async throws {
        let directory = try TestDirectory(), preferences = try TestPreferences()
        let tab = BrowserTab(url: directory.url, settings: AppSettings(defaults: preferences.defaults))
        #expect(tab.searchScope == .subfolders)
        tab.navigate(to: BrowserTab.thisMacURL)
        #expect(tab.searchScope == .folder)
        tab.goBack()
        #expect(tab.searchScope == .subfolders)
        tab.searchScope = .folder
        tab.navigate(to: directory.url.deletingLastPathComponent())
        #expect(tab.searchScope == .folder, "a choice made in a folder stays")
    }

    @Test func hidingHiddenFilesDeselectsThem() async throws {
        let directory = try TestDirectory(), preferences = try TestPreferences()
        let settings = AppSettings(defaults: preferences.defaults)
        settings.showHiddenFiles = true
        let shown = try directory.file("a.txt"), hidden = try directory.file(".b")
        let tab = BrowserTab(url: directory.url, settings: settings)
        try await eventually { !tab.isLoading }
        tab.selection = [shown, hidden]
        settings.showHiddenFiles = false
        #expect(tab.selection == [shown])
    }

    @Test func navigationHistoryBackForwardAndBranching() throws {
        let a = try directory.folder("a"), b = try directory.folder("b"), c = try directory.folder("c")
        let tab = BrowserTab(url: directory.url)
        #expect(!tab.canGoBack && !tab.canGoForward)
        tab.navigate(to: a)
        tab.navigate(to: a.appendingPathComponent(".", isDirectory: true))
        #expect(tab.backHistory == [directory.url])
        tab.navigate(to: b)
        #expect(tab.backHistory == [a, directory.url])
        tab.goBack()
        #expect(tab.url == a && tab.forwardHistory == [b])
        tab.goForward()
        #expect(tab.url == b && !tab.canGoForward)
        tab.goBack()
        tab.navigate(to: c)
        #expect(tab.url == c && !tab.canGoForward && tab.backHistory == [a, directory.url])
    }

    @Test func historyMenuJumpsMaintainBothStacks() throws {
        let a = try directory.folder("a"), b = try directory.folder("b"), c = try directory.folder("c")
        let tab = BrowserTab(url: directory.url)
        [a, b, c].forEach(tab.navigate)
        tab.jump(toHistory: a, back: true)
        #expect(tab.url == a && tab.backHistory == [directory.url] && tab.forwardHistory == [b, c])
        tab.jump(toHistory: c, back: false)
        #expect(tab.url == c && tab.backHistory == [b, a, directory.url] && !tab.canGoForward)
    }

    @Test func goUpAndBackSelectTheChildFolder() async throws {
        let child = try directory.folder("child")
        let tab = try await loadedTab(at: child)
        tab.goUp()
        try await eventually { !tab.isLoading }
        #expect(tab.url == directory.url && tab.selection == [child])
        tab.navigate(to: child)
        try await eventually { !tab.isLoading }
        tab.goBack()
        try await eventually { !tab.isLoading }
        #expect(tab.selection == [child])
    }

    @Test func thisMacIsNotADirectoryAndRootGoesUpToDrives() {
        let tab = BrowserTab(url: BrowserTab.thisMacURL)
        #expect(tab.isThisMac && !tab.isLoading && tab.items.isEmpty && tab.loadError == nil)
        #expect(!tab.canGoUp && tab.parentURL == nil)
        tab.goUp()
        #expect(tab.url == BrowserTab.thisMacURL && !tab.canGoBack)
        let root = BrowserTab(url: URL(fileURLWithPath: "/"))
        #expect(root.parentURL == BrowserTab.thisMacURL)
        root.goUp()
        #expect(root.isThisMac && !root.isLoading)
    }

    @Test func naturalSortingAlwaysKeepsFoldersFirst() async throws {
        try directory.folder("z-folder")
        try directory.file("file10.txt")
        try directory.file("file2.txt")
        try directory.file("file1.txt")
        let tab = try await loadedTab()
        #expect(tab.visibleItems.map(\.name) == ["z-folder", "file1.txt", "file2.txt", "file10.txt"])
        tab.sort.ascending = false
        #expect(tab.visibleItems.map(\.name) == ["z-folder", "file10.txt", "file2.txt", "file1.txt"])
    }

    @Test func sizeDateAndKindSortingInvalidateCachedListing() async throws {
        try directory.folder("folder")
        let a = try directory.file("a.txt", contents: "1234")
        let b = try directory.file("b.txt", contents: "12")
        let c = try directory.file("c.txt", contents: "12")
        for (url, seconds) in [(a, 3.0), (b, 1.0), (c, 2.0)] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: url.path)
        }
        let tab = try await loadedTab()
        tab.sort = SortOrder(field: .size)
        #expect(tab.visibleItems.map(\.name) == ["folder", "b.txt", "c.txt", "a.txt"])
        tab.sort.ascending = false
        #expect(tab.visibleItems.map(\.name) == ["folder", "a.txt", "c.txt", "b.txt"])
        tab.sort = SortOrder(field: .dateModified)
        #expect(tab.visibleItems.map(\.name) == ["folder", "b.txt", "c.txt", "a.txt"])
        tab.sort = SortOrder(field: .kind)
        #expect(tab.visibleItems.map(\.name) == ["folder", "a.txt", "b.txt", "c.txt"])
    }

    /// A changed folder is sorted from the order already shown, and the selection is looked up by row.
    @Test func aChangedFolderStaysSortedAndKeepsItsSelectionInOrder() async throws {
        let c = try directory.file("c.txt"), a = try directory.file("a.txt"), e = try directory.file("e.txt")
        let tab = try await loadedTab()
        tab.selection = [e, a]
        #expect(tab.selectedItems.map(\.name) == ["a.txt", "e.txt"])
        try FileManager.default.removeItem(at: c)
        let b = try directory.file("b.txt"), d = try directory.file("d.txt")
        tab.reload()
        try await eventually { !tab.isLoading }
        #expect(tab.visibleItems.map(\.name) == ["a.txt", "b.txt", "d.txt", "e.txt"])
        #expect(tab.selectedItems.map(\.name) == ["a.txt", "e.txt"])
        tab.sort.ascending = false
        #expect(tab.visibleItems.map(\.name) == ["e.txt", "d.txt", "b.txt", "a.txt"])
        #expect(tab.selectedItems.map(\.name) == ["e.txt", "a.txt"])
        #expect(tab.rows(of: [b, d, c], in: tab.visibleItems) == [1, 2])
        #expect(tab.rows(of: [b, d], in: tab.visibleItems.reversed()) == [1, 2], "a list the tab no longer shows")
        #expect(tab.rows(of: [a], in: tab.visibleItems.reversed()) == [0])
    }

    @Test func folderChangesRefreshWithoutShowingProgressOrLosingTheSelection() async throws {
        let a = try directory.file("a.txt")
        let tab = try await loadedTab()
        tab.selection = [a]
        try directory.file("b.txt")
        for _ in 0..<50 { tab.folderChanged() }
        #expect(!tab.isLoading)
        try await eventually { tab.items.count == 2 }
        // This change comes while the tab rests after the last listing.
        try directory.file("c.txt")
        tab.folderChanged()
        try await eventually { tab.items.count == 3 }
        #expect(!tab.isLoading && tab.selection == [a])
    }

    @Test func watcherTellsTheFolderItselfFromWhatIsDeeper() async throws {
        let folder = try directory.folder("Café 文件")
        try directory.folder("Café 文件/inner")
        try await Task.sleep(for: .seconds(1)) // let the events for creating these pass
        var changes: [Bool] = []
        let watcher = DirectoryWatcher(directory: folder) { changes.append($0) }
        defer { watcher.stop() }
        try directory.file("Café 文件/inner/deep.txt")
        try await Task.sleep(for: .seconds(1))
        #expect(changes.isEmpty, "only a recursive search wants these")
        watcher.includesDescendants = true
        try directory.file("Café 文件/inner/deep2.txt")
        try await eventually { changes == [false] }
        try directory.file("Café 文件/direct.txt")
        try await eventually { changes.last == true }
    }

    @Test func hiddenFilteringAndSelectedItemsUseTheVisibleListing() async throws {
        let visible = try directory.file("visible.txt"), hidden = try directory.file(".hidden.txt")
        let settings = AppSettings(defaults: preferences.defaults)
        let tab = BrowserTab(url: directory.url, settings: settings)
        try await eventually { !tab.isLoading }
        tab.selection = [visible, hidden]
        #expect(Set(tab.items.map(\.url)) == [visible, hidden])
        #expect(tab.visibleItems.map(\.url) == [visible] && tab.selectedItems.map(\.url) == [visible])
        settings.showHiddenFiles = true
        #expect(Set(tab.visibleItems.map(\.url)) == [visible, hidden])
        #expect(Set(tab.selectedItems.map(\.url)) == [visible, hidden])
    }

    @Test func reloadPrunesDeletedSelectionsAndRecoversFromMissingDirectory() async throws {
        let file = try directory.file("note.txt")
        let tab = try await loadedTab()
        tab.selection = [file]
        try FileManager.default.removeItem(at: file)
        tab.reload()
        try await eventually { !tab.isLoading }
        #expect(tab.selection.isEmpty && tab.items.isEmpty)
        let missing = directory.path("missing")
        tab.navigate(to: missing)
        try await eventually { !tab.isLoading }
        #expect(tab.loadError != nil && tab.items.isEmpty)
        try directory.folder("missing")
        try directory.file("missing/restored.txt")
        tab.reload()
        try await eventually { !tab.isLoading }
        #expect(tab.loadError == nil && tab.items.map(\.name) == ["restored.txt"])
    }

    @Test func rapidNavigationCannotApplyAnOlderLoad() async throws {
        let first = try directory.folder("first"), second = try directory.folder("second")
        try directory.file("first/old.txt")
        try directory.file("second/current.txt")
        let tab = BrowserTab(url: first)
        tab.navigate(to: second)
        try await eventually { !tab.isLoading }
        #expect(tab.url == second && tab.items.map(\.name) == ["current.txt"])
    }

    @Test func searchDebouncesReplacesOldQueryAndClearsOnNavigation() async throws {
        try directory.file("alpha.txt")
        try directory.file("nested/beta.txt")
        let tab = try await loadedTab()
        tab.searchText = "alpha"
        tab.searchText = "beta"
        try await eventually { !tab.isSearching }
        #expect(tab.isSearchActive && tab.visibleItems.map(\.name) == ["beta.txt"])
        tab.searchText = "no-match"
        try await eventually { !tab.isSearching }
        #expect(tab.searchResults.isEmpty && tab.visibleItems.isEmpty)
        tab.searchText = "   "
        #expect(!tab.isSearchActive && tab.searchResults.isEmpty)
        tab.searchText = "alpha"
        tab.navigate(to: directory.path("nested"))
        try await eventually { !tab.isLoading && !tab.isSearching }
        #expect(tab.searchText.isEmpty && tab.selection.isEmpty && tab.visibleItems.map(\.name) == ["beta.txt"])
    }

    @Test func directoryWatcherRefreshesNewFiles() async throws {
        let tab = try await loadedTab()
        try directory.file("arrived.txt")
        try await eventually(timeout: .seconds(10)) { tab.items.contains { $0.name == "arrived.txt" } }
    }

    @Test func recursiveSearchKeepsDescendantSelectionAfterRefreshAndRename() async throws {
        let file = try directory.file("nested/report.txt")
        let tab = try await loadedTab()
        tab.searchText = "report"
        try await eventually { !tab.isSearching }
        tab.selection = [file]
        tab.reload()
        try await eventually { !tab.isLoading && !tab.isSearching }
        #expect(tab.selection == [file] && tab.selectedItems.map(\.url) == [file])
        tab.commitRename(of: file, to: "report renamed.txt")
        let renamed = directory.path("nested/report renamed.txt")
        try await eventually { !tab.isLoading && !tab.isSearching && tab.visibleItems.contains { $0.url == renamed } }
        #expect(tab.selection == [renamed] && tab.selectedItems.map(\.url) == [renamed])
    }

    @Test func reloadingDuringSearchKeepsResultsOnScreen() async throws {
        let file = try directory.file("nested/report.txt")
        let tab = try await loadedTab()
        tab.searchText = "report"
        try await eventually { !tab.isSearching && tab.visibleItems.map(\.url) == [file] }
        tab.reload()
        // A refresh searches in the background; the list must never empty or show the busy state meanwhile.
        for _ in 0..<25 {
            #expect(!tab.isSearching && tab.visibleItems.map(\.url) == [file])
            try await Task.sleep(for: .milliseconds(20))
        }
        let added = try directory.file("nested/report 2.txt")
        tab.reload()
        try await eventually { Set(tab.visibleItems.map(\.url)) == [file, added] }
    }

    @Test func hiddenSearchResultsUpdateInEveryTabSharingSettings() async throws {
        let visible = try directory.file("nested/report.txt")
        let hidden = try directory.file("nested/.report.txt")
        let settings = AppSettings(defaults: preferences.defaults)
        let tabs = (0..<2).map { _ in BrowserTab(url: directory.url, settings: settings) }
        try await eventually { tabs.allSatisfy { !$0.isLoading } }
        tabs.forEach { $0.searchText = "report" }
        try await eventually { tabs.allSatisfy { !$0.isSearching } }
        #expect(tabs.allSatisfy { $0.visibleItems.map(\.url) == [visible] })
        settings.showHiddenFiles = true
        try await eventually { tabs.allSatisfy { !$0.isSearching && Set($0.visibleItems.map(\.url)) == [visible, hidden] } }
        tabs.forEach { $0.selection = [hidden] }
        settings.showHiddenFiles = false
        try await eventually { tabs.allSatisfy { !$0.isSearching && $0.selection.isEmpty && $0.visibleItems.map(\.url) == [visible] } }
    }

    @Test func recursiveSearchWatchesNestedCreatesAndDeletes() async throws {
        try directory.folder("nested/deep")
        let tab = try await loadedTab()
        tab.searchText = "arrived"
        try await eventually { !tab.isSearching }
        let file = try directory.file("nested/deep/arrived.txt")
        try await eventually(timeout: .seconds(10)) { !tab.isSearching && tab.visibleItems.map(\.url) == [file] }
        tab.selection = [file]
        try FileManager.default.removeItem(at: file)
        try await eventually(timeout: .seconds(10)) { !tab.isSearching && tab.visibleItems.isEmpty && tab.selection.isEmpty }
    }

    @Test func filtersWorkWithoutTextAndScopeCanExcludeDescendants() async throws {
        let top = try directory.file("top.txt")
        try directory.file("nested/deep.txt")
        try directory.file("photo.png")
        let tab = try await loadedTab()
        tab.searchScope = .folder
        tab.searchFilters.kind = .documents
        try await eventually { !tab.isSearching }
        #expect(tab.isSearchActive && tab.visibleItems.map(\.url) == [top])
        tab.searchScope = .subfolders
        try await eventually { !tab.isSearching }
        #expect(Set(tab.visibleItems.map(\.name)) == ["top.txt", "deep.txt"])
        tab.clearSearch()
        #expect(!tab.isSearchActive && tab.searchFilters.isEmpty)
    }
}
