import AppKit
import Observation

enum SortField: String, CaseIterable, Identifiable, Codable {
    case name, dateModified, kind, size

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: L10n.text("Name")
        case .dateModified: L10n.text("Date modified")
        case .kind: L10n.text("Type")
        case .size: L10n.text("Size")
        }
    }
}

struct SortOrder: Equatable, Codable {
    var field: SortField = .name
    var ascending = true
}

/// One explorer tab: its location, history, listing and selection.
@Observable
final class BrowserTab: Identifiable {
    struct RenameRequest: Equatable {
        let url: URL
        let id = UUID()
    }

    /// The "This Mac" page (drives and their free space), like Explorer's This PC.
    static let thisMacURL = URL(string: "foldera:this-mac")!
    /// The "Network" page: network drives, SFTP sites and servers found on the local network.
    static let networkURL = URL(string: "foldera:network")!
    /// Every recently opened folder and file, newest first.
    static let recentURL = URL(string: "foldera:recent")!

    let id = UUID()
    private(set) var url: URL
    private(set) var items: [FileItem] = []
    private(set) var isLoading = false
    private var lastLoadError: NSError?
    var loadError: String? { lastLoadError.map(Self.describe) }
    var selection: Set<URL> = [] {
        // An explicit selection supersedes the selection saved by an in-flight load.
        didSet { selectAfterLoad = [] }
    }
    var sort = SortOrder() {
        didSet {
            if sort != oldValue, !isRestoringView {
                if isRecent { keepsRecentOrder = false }
                saveDetailsView()
            }
        }
    }
    var columns = DetailColumns() { didSet { if columns != oldValue, !isRestoringView { saveDetailsView() } } }
    @ObservationIgnored private var isRestoringView = false
    /// Recent lists newest first until a sort is chosen.
    private var keepsRecentOrder = true
    /// Layout for this folder; remembered per folder.
    var viewMode: ViewMode {
        didSet { if viewMode != oldValue, !isRestoringView { FolderViewModes.set(viewMode, for: url, defaults: settings.defaults) } }
    }
    var searchText = "" { didSet { if searchText != oldValue { scheduleSearch() } } }
    var searchScope: FileSearch.Scope = .subfolders { didSet { if searchScope != oldValue { scheduleSearch() } } }
    var searchFilters = FileSearch.Filters() { didSet { if searchFilters != oldValue { scheduleSearch() } } }
    /// Matches from the recursive search while the search box has text.
    private(set) var searchResults: [FileItem] = []
    private(set) var isSearching = false
    /// Set to start inline rename of an item once it appears in the list.
    var renameRequest: RenameRequest?
    /// Items for the "Rename N items" sheet, set when renaming a multiple selection.
    var bulkRenameItems: [FileItem]?
    /// Opens a folder in a new tab of this window, selecting items in it; set by the window.
    @ObservationIgnored var openInNewTab: ((URL, Set<URL>) -> Void)?
    /// Items for the "Compress to…" sheet.
    var compressItems: [URL]?
    /// Bumped to move keyboard focus to the file list.
    private(set) var focusListToken = 0

    private var backStack: [URL] = []
    private var forwardStack: [URL] = []
    @ObservationIgnored private var watcher: DirectoryWatcher?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Keeps the listing of the archive shown here in memory.
    @ObservationIgnored private var archiveListing: ArchiveCatalog.Listing? {
        didSet { if let oldValue, oldValue !== archiveListing { ArchiveCatalog.shared.keep(oldValue) } }
    }
    @ObservationIgnored private var visibleCache: (key: VisibleKey, items: [FileItem])?
    /// Each item's row in `visibleCache`, built when first needed.
    @ObservationIgnored private var visibleRows: [URL: Int]?
    private var itemsVersion = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchRefreshTask: Task<Void, Never>?
    let settings: AppSettings

    /// Reloads when a transfer changes the server folder shown here (servers aren't watched).
    @ObservationIgnored nonisolated(unsafe) private var remoteChangeObserver: NSObjectProtocol?
    /// Leaves a server's folders for the Network page when the user disconnects from it.
    @ObservationIgnored nonisolated(unsafe) private var disconnectObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var hiddenFilesObserver: NSObjectProtocol?

    deinit {
        // A search would otherwise walk the rest of its tree for a tab that's gone.
        searchTask?.cancel()
        loadTask?.cancel()
        if let archiveListing { ArchiveCatalog.shared.keep(archiveListing) }
        if let remoteChangeObserver { NotificationCenter.default.removeObserver(remoteChangeObserver) }
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
        if let hiddenFilesObserver { NotificationCenter.default.removeObserver(hiddenFilesObserver) }
    }

    init(url: URL, settings: AppSettings = .shared) {
        self.settings = settings
        let url = url.normalizedFileURL
        self.url = url
        self.viewMode = FolderViewModes.mode(for: url, defaults: settings.defaults)
        let details = FolderViewModes.details(for: url, defaults: settings.defaults)
        self.sort = details.sort
        self.columns = details.columns
        if url.isRemote || url.isInArchive || url == Self.recentURL { searchScope = .folder }
        load(selecting: [])
        remoteChangeObserver = NotificationCenter.default.addObserver(forName: .remoteFolderChanged, object: nil, queue: .main) { [weak self] note in
            let changed = note.userInfo?["url"] as? URL
            MainActor.assumeIsolated {
                guard let self, self.isRemote, changed?.normalizedFileURL == self.url else { return }
                self.reload()
            }
        }
        disconnectObserver = NotificationCenter.default.addObserver(forName: .remoteServerDisconnected, object: nil, queue: .main) { [weak self] note in
            let endpoint = note.userInfo?["endpoint"] as? RemoteEndpoint
            MainActor.assumeIsolated {
                guard let self, let endpoint, self.url.remoteEndpoint == endpoint else { return }
                self.navigate(to: Self.networkURL)
            }
        }
        hiddenFilesObserver = NotificationCenter.default.addObserver(forName: .hiddenFilesChanged, object: nil, queue: .main) { [weak self] note in
            let changed = note.object as? AppSettings
            MainActor.assumeIsolated {
                guard let self, changed === self.settings else { return }
                if self.isSearchActive {
                    self.scheduleSearch()
                } else if !self.selection.isEmpty {
                    self.selection.formIntersection(self.visibleItems.map(\.url)) // commands never act on items out of sight
                }
            }
        }
    }

    // MARK: Derived state

    /// Tab and window title; folders inside an archive say so, so its window can't be mistaken for a folder's.
    var title: String {
        guard let location = url.archiveLocation else { return Self.displayName(of: url) }
        return L10n.format("%@ (archive)", location.name)
    }
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var isThisMac: Bool { url == Self.thisMacURL }
    var isNetwork: Bool { url == Self.networkURL }
    /// This Mac or Network: pages that aren't folders, so folder commands don't apply.
    var isPage: Bool { isThisMac || isNetwork }
    var isRecent: Bool { url == Self.recentURL }
    /// A real folder: new items, paste and drops can go here (not This Mac, Network, Recent or inside an archive).
    var acceptsItems: Bool { !isPage && !isRecent && !isInsideArchive }
    var isRemote: Bool { url.isRemote }
    /// A folder inside an archive: read-only, browsed without extracting it.
    var isInsideArchive: Bool { url.isInArchive }
    var canGoUp: Bool { parentURL != nil }

    /// The enclosing folder; a drive's root goes up to This Mac, a server's root to Network.
    var parentURL: URL? {
        if isPage || isRecent { return nil }
        if let location = url.archiveLocation {
            return location.parent?.url ?? location.archive.deletingLastPathComponent()
        }
        if let endpoint = url.remoteEndpoint {
            return url.remotePath == "/" ? Self.networkURL : endpoint.url(path: RemotePath.parent(of: url.remotePath))
        }
        if url.path == "/" || (try? url.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true { return Self.thisMacURL }
        return url.deletingLastPathComponent()
    }
    var backHistory: [URL] { backStack.reversed() }
    var forwardHistory: [URL] { forwardStack.reversed() }

    var isSearchActive: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty || !searchFilters.isEmpty }
    var canSearchRecursively: Bool { !isPage && !isRemote && !isRecent && !isInsideArchive }
    var searchReachedLimit: Bool { canSearchRecursively && searchResults.count >= FileSearch.maxResults }

    var selectedItems: [FileItem] {
        let items = visibleItems
        return rows(of: selection, in: items).map { items[$0] }
    }

    /// The rows of `urls` in `items`, the list a view shows. Several views ask on every click, so look the URLs up
    /// instead of checking every item.
    func rows(of urls: Set<URL>, in items: [FileItem]) -> IndexSet {
        guard !urls.isEmpty else { return [] }
        guard items == visibleItems else { return IndexSet(items.indices.filter { urls.contains(items[$0].url) }) }
        let rows = cachedRows()
        return IndexSet(urls.compactMap { rows[$0] }.sorted())
    }

    private func cachedRows() -> [URL: Int] {
        if let visibleRows { return visibleRows }
        let rows = Dictionary((visibleCache?.items ?? []).enumerated().map { ($1.url, $0) }, uniquingKeysWith: { first, _ in first })
        visibleRows = rows
        return rows
    }

    private struct VisibleKey: Equatable {
        let version: Int
        let recentOrder: Bool
        let sort: SortOrder
        let search: String
        let showHidden: Bool
    }

    /// The filtered and sorted listing shown in the file list. Folders always come first, like Explorer.
    var visibleItems: [FileItem] {
        let key = VisibleKey(version: itemsVersion, recentOrder: keepsRecentOrder, sort: sort, search: searchText, showHidden: settings.showHiddenFiles)
        if let visibleCache, visibleCache.key == key { return visibleCache.items }

        let source = isSearchActive ? searchResults : items
        var result = key.showHidden ? source : source.filter { !$0.isHidden }
        if !(isRecent && keepsRecentOrder) {
            if visibleCache?.key.sort.field == sort.field { result = inShownOrder(result) }
            result = Self.sorted(result, by: sort)
        }
        visibleCache = (key, result)
        visibleRows = nil
        return result
    }

    /// Puts items already listed in their current order, with new ones at the end. After a small change the list is then
    /// nearly sorted, which takes a fraction of the comparisons.
    private func inShownOrder(_ items: [FileItem]) -> [FileItem] {
        guard let visibleCache, !visibleCache.items.isEmpty else { return items }
        let rows = cachedRows()
        var shown = [FileItem?](repeating: nil, count: visibleCache.items.count), added: [FileItem] = []
        for item in items {
            if let row = rows[item.url], shown[row] == nil { shown[row] = item } else { added.append(item) }
        }
        return shown.compactMap { $0 } + added
    }

    /// Sorts row numbers rather than items, which are costly to move around.
    private static func sorted(_ items: [FileItem], by sort: SortOrder) -> [FileItem] {
        items.indices.sorted { a, b in
            if items[a].isNavigable != items[b].isNavigable { return items[a].isNavigable }
            let order: ComparisonResult = switch sort.field {
            case .name: .orderedSame
            case .dateModified: compare(items[a].dateModified ?? .distantPast, items[b].dateModified ?? .distantPast)
            case .kind: items[a].kind == items[b].kind ? .orderedSame : items[a].kind.localizedStandardCompare(items[b].kind)
            case .size: compare(items[a].size ?? -1, items[b].size ?? -1)
            }
            let resolved = order == .orderedSame ? items[a].name.localizedStandardCompare(items[b].name) : order
            return sort.ascending ? resolved == .orderedAscending : resolved == .orderedDescending
        }.map { items[$0] }
    }

    // MARK: Navigation

    func navigate(to destination: URL) {
        navigate(to: destination, selecting: [])
    }

    func navigate(to destination: URL, selecting: Set<URL>) {
        let destination = destination.normalizedFileURL
        guard destination != url else { return }
        settings.recents.record(destination, isFolder: true)
        backStack.append(url)
        forwardStack.removeAll()
        move(to: destination, selecting: selecting)
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(url)
        move(to: previous, selecting: [Self.itemURL(for: url)])
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(url)
        move(to: next, selecting: [])
    }

    /// Jumps to an entry from the back/forward history menus.
    func jump(toHistory target: URL, back: Bool) {
        if back {
            while let previous = backStack.popLast() {
                forwardStack.append(url)
                url = previous
                if previous == target { break }
            }
        } else {
            while let next = forwardStack.popLast() {
                backStack.append(url)
                url = next
                if next == target { break }
            }
        }
        move(to: url, selecting: [])
    }

    func goUp() {
        guard let parentURL else { return }
        navigate(to: parentURL, selecting: [Self.itemURL(for: url)])
    }

    /// How a folder appears in its parent's listing: the top of an archive is the archive file.
    private static func itemURL(for folder: URL) -> URL {
        guard let location = folder.archiveLocation, location.isRoot else { return folder }
        return location.archive
    }

    func reload() {
        // A reload while a navigation is loading (a watcher firing at once) keeps the selection it asked for.
        load(selecting: selection.union(selectAfterLoad))
        if isSearchActive { scheduleSearch(quiet: true) }
    }

    /// The folder itself changed. A log or a download can change it many times a second, and listing a large folder is
    /// slow, so wait for the listing in progress and then rest for 30 times as long as it took, up to 5 seconds.
    func folderChanged() {
        guard refreshTask == nil else { return } // it hasn't listed yet, so it will see this change too
        refreshTask = Task { [weak self] in
            await self?.loadTask?.value
            if let next = self?.nextRefresh { try? await Task.sleep(until: next) }
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            self.load(selecting: self.selection.union(self.selectAfterLoad), quiet: true)
            if self.searchScope == .subfolders { self.searchTreeChanged() } else if self.isSearchActive { self.scheduleSearch(quiet: true) }
        }
    }

    /// Something below the searched folder changed. Busy trees (e.g. `~/Library/Containers`) change constantly, so
    /// search again at most every few seconds, once the search in progress is done, and without touching the list unless
    /// the results differ.
    private func searchTreeChanged() {
        guard isSearchActive, canSearchRecursively, searchScope == .subfolders, searchRefreshTask == nil else { return }
        searchRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.searchTask?.value
            guard let self, !Task.isCancelled else { return }
            self.searchRefreshTask = nil
            self.scheduleSearch(quiet: true)
        }
    }

    /// Restarts the recursive search (debounced) for the current query, or clears results when it is empty.
    /// A `quiet` search refreshes the results already shown: they stay put and are replaced once, when it finishes.
    private func scheduleSearch(quiet: Bool = false) {
        searchTask?.cancel()
        searchRefreshTask?.cancel()
        searchRefreshTask = nil
        let quiet = quiet && !isSearching && !searchResults.isEmpty
        watcher?.includesDescendants = isSearchActive && canSearchRecursively && searchScope == .subfolders
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard isSearchActive, !isPage else {
            searchTask = nil
            isSearching = false
            if !searchResults.isEmpty { searchResults = [] }
            itemsVersion += 1
            if !isLoading { selection.formIntersection(Set(items.map(\.url))) }
            return
        }
        if isRemote || isRecent || isInsideArchive {
            // Searching a server recursively would be slow and costly, and Recent and archives aren't folders on disk:
            // filter the listing instead.
            let matcher = FileSearch.Matcher(query)
            searchResults = items.filter { (settings.showHiddenFiles || !$0.isHidden) && matcher.matches($0.name) && searchFilters.matches($0) }
            itemsVersion += 1
            isSearching = false
            if !isLoading { selection.formIntersection(Set(searchResults.map(\.url))) }
            return
        }
        let root = url
        let includeHidden = settings.showHiddenFiles
        let scope = searchScope
        let filters = searchFilters
        isSearching = !quiet
        searchTask = Task { [weak self] in
            if !quiet {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            var found: [FileItem] = []
            for await batch in FileSearch.run(in: root, query: query, includeHidden: includeHidden, scope: scope, filters: filters) {
                guard let self, !Task.isCancelled else { return }
                found += batch
                if !quiet {
                    self.searchResults = found
                    self.itemsVersion += 1
                }
            }
            guard let self, !Task.isCancelled else { return }
            if quiet {
                guard found != self.searchResults else { return }
                self.searchResults = found
                self.itemsVersion += 1
            }
            if found.isEmpty, !quiet {
                self.searchResults = []
                self.itemsVersion += 1
            }
            self.isSearching = false
            self.selection.formIntersection(Set(found.map(\.url)))
        }
    }

    func requestListFocus() {
        focusListToken += 1
    }

    func clearSearch() {
        searchText = ""
        searchFilters = FileSearch.Filters()
    }

    private func saveDetailsView() {
        FolderViewModes.setDetails(FolderDetails(sort: sort, columns: columns), for: url, defaults: settings.defaults)
    }

    @ObservationIgnored private var selectAfterLoad: Set<URL> = []

    private func move(to destination: URL, selecting: Set<URL>) {
        isRestoringView = true
        let couldSearchRecursively = canSearchRecursively
        url = destination
        keepsRecentOrder = true
        let mode = FolderViewModes.mode(for: destination, defaults: settings.defaults)
        if viewMode != mode { viewMode = mode }
        let details = FolderViewModes.details(for: destination, defaults: settings.defaults)
        sort = details.sort
        columns = details.columns
        isRestoringView = false
        clearSearch()
        if !canSearchRecursively {
            searchScope = .folder
        } else if !couldSearchRecursively {
            searchScope = .subfolders
        }
        selection = []
        items = []
        itemsVersion += 1
        visibleCache = nil
        visibleRows = nil
        load(selecting: selecting)
    }

    /// A `quiet` load refreshes the list without showing progress.
    private func load(selecting: Set<URL>, quiet: Bool = false) {
        selectAfterLoad = selecting
        let target = url
        if !target.isInArchive { archiveListing = nil }
        if target != watcherURL {
            refreshTask?.cancel()
            refreshTask = nil
        }
        if isPage {
            // Not a folder: ThisMacView and NetworkView show their own content.
            loadTask?.cancel()
            watcher = nil
            watcherURL = nil
            lastLoadError = nil
            isLoading = false
            return
        }
        if isRecent {
            loadTask?.cancel()
            watcher = nil
            watcherURL = nil
            apply(Self.recentItems(settings.recents))
            return
        }
        if target.isRemote || target.isInArchive {
            // Servers can't be watched, and archive listings are read-only; Refresh reloads them.
            watcher = nil
            watcherURL = nil
        } else if watcher == nil || watcherURL != target {
            watcher = DirectoryWatcher(directory: target) { [weak self] direct in
                if direct { self?.folderChanged() } else { self?.searchTreeChanged() }
            }
            watcher?.includesDescendants = isSearchActive && searchScope == .subfolders
            watcherURL = target
        }
        loadTask?.cancel()
        if !quiet { isLoading = true }
        let started = ContinuousClock.now
        loadTask = Task { [weak self] in
            do {
                let loaded = target.isRemote ? try await RemoteDirectory.load(target)
                    : target.isInArchive ? try await ArchiveDirectory.load(target)
                    : try await DirectoryLoader.load(target)
                guard let self, !Task.isCancelled, self.url == target else { return }
                self.apply(loaded)
                self.nextRefresh = .now + min((ContinuousClock.now - started) * 30, .seconds(5))
            } catch let needed as Archives.PasswordRequired {
                guard let self, !Task.isCancelled, self.url == target else { return }
                // The names are encrypted: ask, then list again. Cancelling goes back where the user came from.
                if let password = Self.askPassword(for: needed.archive, wasWrong: needed.wasWrong, action: L10n.text("Open")) {
                    ArchiveCatalog.shared.setPassword(password, for: needed.archive)
                    self.load(selecting: selecting)
                } else if self.canGoBack {
                    self.goBack()
                } else {
                    self.navigate(to: needed.archive.deletingLastPathComponent(), selecting: [needed.archive])
                }
            } catch {
                guard let self, !Task.isCancelled, self.url == target else { return }
                self.items = []
                self.itemsVersion += 1
                self.lastLoadError = error as NSError
                self.isLoading = false
            }
        }
    }

    @ObservationIgnored private var watcherURL: URL?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var nextRefresh = ContinuousClock.now

    private func apply(_ loaded: [FileItem]) {
        archiveListing = url.archiveLocation.flatMap { ArchiveCatalog.shared.listing(of: $0.archive) }
        lastLoadError = nil
        isLoading = false
        if loaded != items {
            items = loaded
            itemsVersion += 1
        }
        let wanted = selectAfterLoad.isEmpty ? selection : selectAfterLoad
        let present = wanted.isEmpty ? [] : Set(loaded.map(\.url))
        selection = isSearchActive ? wanted : wanted.intersection(present)
        selectAfterLoad = []
        if (isRemote || isInsideArchive) && isSearchActive { scheduleSearch() }
    }

    // MARK: Helpers

    /// The Recent page's listing. Server items are listed from what was recorded, without connecting.
    static func recentItems(_ recents: RecentItems) -> [FileItem] {
        recents.visible(RecentItems.capacity).map { item in
            guard let endpoint = item.url.remoteEndpoint else { return FileItem(url: item.url) }
            let entry = RemoteEntry(path: item.url.remotePath, isDirectory: item.isFolder, isSymlink: false, size: nil, modified: nil, permissions: nil)
            return FileItem(remote: entry, endpoint: endpoint)
        }
    }

    /// What the address field shows when editing: a path, "This Mac", "Network" or an sftp:// address.
    static func editableAddress(of url: URL) -> String {
        if url == thisMacURL { return "This Mac" }
        if url == networkURL { return "Network" }
        if url == recentURL { return "Recent" }
        if let endpoint = url.remoteEndpoint {
            return "sftp://\(endpoint.displayName)\(url.remotePath)"
        }
        if let location = url.archiveLocation { return location.displayPath }
        return url.path
    }

    /// Address-bar labels keep the filesystem's names, independent of the interface language.
    static func pathName(of url: URL) -> String {
        if url == thisMacURL { return "This Mac" }
        if url == networkURL { return "Network" }
        if url == recentURL { return "Recent" }
        if url.isRemote { return RemoteDirectory.name(of: url) }
        if let location = url.archiveLocation { return location.name }
        if url.path == "/" {
            return (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? "/"
        }
        return url.lastPathComponent
    }

    static func displayName(of url: URL) -> String {
        if url == thisMacURL { return L10n.text("This Mac") }
        if url == networkURL { return L10n.text("Network") }
        if url == recentURL { return L10n.text("Recent") }
        if url.isRemote { return RemoteDirectory.name(of: url) }
        if let location = url.archiveLocation { return location.name }
        if url.path == "/" {
            return (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? "Macintosh HD"
        }
        if let standard = (StandardLocations.pinned + [StandardLocations.home]).first(where: { $0.url.normalizedFileURL == url.normalizedFileURL }) {
            return standard.title
        }
        return FileManager.default.displayName(atPath: url.path)
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }

    private static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError {
            return L10n.text("Access is denied. Grant Foldera Full Disk Access in System Settings › Privacy & Security to open this folder.")
        }
        return nsError.localizedDescription
    }
}
