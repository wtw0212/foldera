import SwiftUI

/// Back / Forward / Up / Refresh, the breadcrumb address bar and the search box.
struct AddressRow: View {
    @Bindable var model: ExplorerWindowModel
    let tab: BrowserTab

    var body: some View {
        HStack(spacing: 4) {
            IconButton(symbol: "arrow_left_regular", help: L10n.text("Back (⌘[)")) { tab.goBack() }
                .accessibilityIdentifier("navigate-back")
                .disabled(!tab.canGoBack)
                .contextMenu { historyMenu(tab.backHistory, back: true) }
            IconButton(symbol: "arrow_right_regular", help: L10n.text("Forward (⌘])")) { tab.goForward() }
                .accessibilityIdentifier("navigate-forward")
                .disabled(!tab.canGoForward)
                .contextMenu { historyMenu(tab.forwardHistory, back: false) }
            IconButton(symbol: "arrow_up_regular", help: L10n.format("Up to “%@” (⌘↑)", BrowserTab.pathName(of: tab.parentURL ?? tab.url))) {
                tab.goUp()
            }
            .disabled(!tab.canGoUp)
            .accessibilityIdentifier("navigate-up")
            IconButton(symbol: "arrow_clockwise_regular", help: L10n.text("Refresh (⌘R)")) { tab.reload() }
                .padding(.trailing, 4)

            AddressBar(model: model, tab: tab)
            SearchBox(model: model, tab: tab)
                .frame(width: 260)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func historyMenu(_ urls: [URL], back: Bool) -> some View {
        ForEach(Array(urls.prefix(15).enumerated()), id: \.offset) { offset, url in
            Button(BrowserTab.pathName(of: url)) { tab.jump(steps: offset + 1, back: back) }
        }
    }
}

// MARK: - Address bar

private struct AddressBar: View {
    @Bindable var model: ExplorerWindowModel
    let tab: BrowserTab

    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            if model.isEditingAddress {
                TextField("", text: $text)
                    .accessibilityIdentifier("address-field")
                    .textFieldStyle(.plain)
                    .font(Theme.font)
                    .focused($isFocused)
                    .padding(.horizontal, 8)
                    .onSubmit(commit)
                    .onExitCommand(perform: cancel)
                    .onChange(of: isFocused) { _, focused in
                        if !focused { cancel() }
                    }
                    .onAppear {
                        text = BrowserTab.editableAddress(of: tab.url)
                        // Focus once the field is in the window; setting it during onAppear can lose to
                        // the search box. Then select the whole path, like Explorer.
                        DispatchQueue.main.async {
                            isFocused = true
                            DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
                        }
                    }
            } else {
                // Finding out which folders fit is slow. The reader accepts any size without asking, so it happens when the
                // path or the width changes, not each time something else in the window (a selection) changes the layout.
                GeometryReader { area in
                    Breadcrumbs(model: model, tab: tab)
                        .padding(.leading, 6)
                        .frame(width: area.size.width, height: area.size.height, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Theme.controlFill.swiftUI)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(model.isEditingAddress ? Theme.accent.swiftUI : Theme.controlStroke.swiftUI, lineWidth: 1)
        )
        .overlay(alignment: .bottom) {
            if model.isEditingAddress {
                Rectangle().fill(Theme.accent.swiftUI).frame(height: 2).padding(.horizontal, 1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { model.isEditingAddress = true }
    }

    /// Like Explorer's address bar: a path (absolute, ~, or relative to this folder), a web address,
    /// a server address, or a command (see `AddressCommand`).
    private func commit() {
        let input = text.trimmingCharacters(in: .whitespaces)
        model.isEditingAddress = false
        guard !input.isEmpty else { return }
        if let page = BrowserTab.pageNames.first(where: { input.lowercased() == $0.value.lowercased() || input == L10n.text($0.value) }) {
            tab.navigate(to: page.key)
            return
        }
        if input.contains("://") || input.lowercased().hasPrefix("mailto:"), let url = URL(string: input) {
            // sftp:// opens here, smb://, afp:// and nfs:// mount; https://… and mailto: open in their apps.
            if model.openServerAddress(input, in: tab) { return }
            NSWorkspace.shared.open(url)
            return
        }
        if let endpoint = tab.url.remoteEndpoint {
            // On a server, paths are the server's: absolute, or relative to this folder.
            let path = input.hasPrefix("/") ? input : RemotePath.join(tab.url.remotePath, input)
            tab.navigate(to: endpoint.url(path: path))
            tab.requestListFocus()
            return
        }
        let expanded = (input as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            if !openPath(expanded) { notFound(input) }
            return
        }
        if let location = tab.url.archiveLocation {
            // Inside an archive, relative paths start from this folder in it; ".." past its top leaves it.
            let path = ((location.displayPath + "/" + expanded) as NSString).standardizingPath
            if openPath(path) { return }
        }
        // This Mac, Network and Recent aren't folders; neither is the inside of an archive.
        let folder = tab.url.isFileURL ? tab.url
            : tab.url.archiveLocation?.archive.deletingLastPathComponent() ?? FileManager.default.homeDirectoryForCurrentUser
        if AddressCommand.runBuiltIn(input, in: folder) { return }
        if openPath(folder.appendingPathComponent(expanded).standardizedFileURL.path) { return }
        if AddressCommand.runFallback(input, in: folder) { return }
        notFound(input)
    }

    /// Opens a folder here, or a file in its app. An archive, or a path through one ("…/Wine.7z/Wine"),
    /// opens its folder here. False when nothing is at `path`.
    private func openPath(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            guard let location = ArchiveLocation.resolve(path) else { return false }
            if let entry = ArchiveCatalog.shared.entry(location.path, in: location.archive), !entry.isDirectory {
                tab.open(FileItem(archiveEntry: entry, in: location.archive))
            } else {
                // Not read yet (or a folder): the listing reports it if nothing is there.
                tab.navigate(to: location.url)
            }
            tab.requestListFocus()
            return true
        }
        let url = URL(fileURLWithPath: path)
        if isDirectory.boolValue {
            tab.navigate(to: url)
        } else if Archives.isBrowsable(url) {
            tab.navigate(to: ArchiveLocation(archive: url).url)
        } else {
            NSWorkspace.shared.open(url)
        }
        tab.requestListFocus()
        return true
    }

    private func notFound(_ input: String) {
        let alert = NSAlert()
        alert.messageText = L10n.format("Foldera can’t find “%@”.", input)
        alert.informativeText = L10n.text("Check the spelling and try again.")
        alert.alertStyle = .warning
        alert.runModal()
    }

    private func cancel() {
        model.isEditingAddress = false
    }
}

struct Breadcrumbs: View {
    let model: ExplorerWindowModel
    let tab: BrowserTab

    var body: some View {
        let segments = Self.segments(for: tab.url)
        HStack(spacing: 0) {
            Image(nsImage: FileIcons.icon(forPath: tab.url))
                .resizable()
                .frame(width: 16, height: 16)
                .padding(.trailing, 2)
            ViewThatFits(in: .horizontal) {
                ForEach(0..<segments.count, id: \.self) { dropped in
                    HStack(spacing: 0) {
                        if dropped > 0 {
                            OverflowButton(hidden: Array(segments.prefix(dropped)), tab: tab)
                        }
                        ForEach(segments.dropFirst(dropped), id: \.self) { url in
                            Segment(model: model, url: url, tab: tab)
                        }
                    }
                    .fixedSize()
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// The location's folders from This Mac down, e.g. This Mac › Macintosh HD › Users › me › Documents.
    static func segments(for url: URL) -> [URL] {
        guard BrowserTab.pageNames[url] == nil else { return [url] }
        if let location = url.archiveLocation {
            // The archive's folders on disk, then the archive and the folders inside it.
            return segments(for: location.archive.deletingLastPathComponent()) + location.ancestors.map(\.url)
        }
        if let endpoint = url.remoteEndpoint {
            var result = [endpoint.root]
            var path = ""
            for component in url.remotePath.pathParts {
                path += "/" + component
                result.append(endpoint.url(path: path))
            }
            return [BrowserTab.networkURL] + result
        }
        let volume = (try? url.resourceValues(forKeys: [.volumeURLKey]).volume) ?? URL(fileURLWithPath: "/")
        var result: [URL] = []
        var current = url.standardizedFileURL
        while true {
            result.append(current)
            if current.path == volume.standardizedFileURL.path || current.path == "/" { break }
            current = current.deletingLastPathComponent()
        }
        return [BrowserTab.thisMacURL] + result.reversed().map(\.normalizedFileURL)
    }
}

private struct Segment: View {
    let model: ExplorerWindowModel
    let url: URL
    let tab: BrowserTab

    var body: some View {
        HStack(spacing: 0) {
            Button(BrowserTab.pathName(of: url)) {
                tab.navigate(to: url)
            }
            .buttonStyle(SubtleButtonStyle(padding: EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)))
            .onMiddleClick { model.newTab(url: url, activate: false) }

            Button {
                if url.isRemote || url == BrowserTab.networkURL {
                    Task { popUpMenu(await SubfolderMenu.make(forServerLocation: url, model: model, tab: tab)) }
                } else {
                    popUpMenu(SubfolderMenu.make(for: url, tab: tab))
                }
            } label: {
                AppIcon(name: "chevron_right_regular", size: 12)
                    .foregroundStyle(Theme.secondaryText.swiftUI)
            }
            .buttonStyle(SubtleButtonStyle(padding: EdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4)))
            .hint(L10n.format("Show folders in “%@”", BrowserTab.pathName(of: url)))
        }
        // The chevron counts too, so the path has no dead spots between folder names.
        .folderDropTarget(url)
    }
}

private struct OverflowButton: View {
    let hidden: [URL]
    let tab: BrowserTab

    var body: some View {
        Button {
            let menu = NSMenu()
            for url in hidden.reversed() {
                let item = ClosureMenuItem(BrowserTab.pathName(of: url), image: FileIcons.folder) { tab.navigate(to: url) }
                menu.addItem(item)
            }
            popUpMenu(menu)
        } label: {
            Image(systemName: "chevron.left.2")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.secondaryText.swiftUI)
        }
        .buttonStyle(SubtleButtonStyle(padding: EdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4)))
        .hint(L10n.text("Show the rest of the path"))
    }
}

/// Lists the subfolders of a folder, built when the chevron is clicked.
enum SubfolderMenu {
    /// Network lists sites and network drives; a server folder lists its subfolders (fetched from the server).
    static func make(forServerLocation url: URL, model: ExplorerWindowModel, tab: BrowserTab,
                     sites: SFTPSites = .shared, connections: RemoteConnections = .shared) async -> NSMenu {
        let menu = NSMenu()
        let icon = FileIcons.network.copy() as? NSImage
        icon?.size = NSSize(width: 16, height: 16)
        if url == BrowserTab.networkURL {
            for site in sites.sites {
                menu.addItem(ClosureMenuItem(site.title, image: icon) { model.openSite(site, in: tab) })
            }
            for volume in VolumeMonitor.shared.networkVolumes {
                menu.addItem(ClosureMenuItem(volume.title, image: icon) { tab.navigate(to: volume.url) })
            }
        } else if let endpoint = url.remoteEndpoint {
            let showHidden = AppSettings.shared.showHiddenFiles
            let entries = (try? await connections.read(endpoint) { try await $0.list(url.remotePath) }) ?? []
            let folders = entries
                .filter { $0.isDirectory && (showHidden || !$0.name.hasPrefix(".")) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            add(folders.map { endpoint.url(path: $0.path) }, to: menu, tab: tab)
        }
        if menu.items.isEmpty { addNote(url == BrowserTab.networkURL ? L10n.text("No servers") : L10n.text("No subfolders"), to: menu) }
        return menu
    }

    static func make(for url: URL, tab: BrowserTab) -> NSMenu {
        let menu = NSMenu()
        if url == BrowserTab.thisMacURL {
            for volume in VolumeMonitor.shared.volumes {
                let icon = FileIcons.icon(forPath: volume.url).copy() as? NSImage
                icon?.size = NSSize(width: 16, height: 16)
                menu.addItem(ClosureMenuItem(BrowserTab.pathName(of: volume.url), image: icon) { tab.navigate(to: volume.url) })
            }
            return menu
        }
        if let location = url.archiveLocation {
            let folders = ((try? ArchiveCatalog.shared.children(of: location)) ?? [])
                .filter(\.isDirectory)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            add(folders.map { location.child($0).url }, to: menu, tab: tab)
        } else {
            add(FolderTree.subfolders(of: url), to: menu, tab: tab)
        }
        if menu.items.isEmpty { addNote(L10n.text("No subfolders"), to: menu) }
        return menu
    }

    /// The folder that leads to the one on screen is bold.
    private static func add(_ folders: [URL], to menu: NSMenu, tab: BrowserTab) {
        let shown = Set(Breadcrumbs.segments(for: tab.url))
        for folder in folders {
            let item = ClosureMenuItem(BrowserTab.pathName(of: folder), image: FileIcons.folder) { tab.navigate(to: folder) }
            if shown.contains(folder) {
                let bold = NSFontManager.shared.convert(.menuFont(ofSize: 0), toHaveTrait: .boldFontMask)
                item.attributedTitle = NSAttributedString(string: item.title, attributes: [.font: bold])
            }
            menu.addItem(item)
        }
    }

    private static func addNote(_ text: String, to menu: NSMenu) {
        let note = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        note.isEnabled = false
        menu.addItem(note)
    }
}

// MARK: - Search

private struct SearchBox: View {
    let model: ExplorerWindowModel
    @Bindable var tab: BrowserTab
    @FocusState private var isFocused: Bool
    @State private var showsOptions = false

    var body: some View {
        HStack(spacing: 6) {
            TextField(L10n.format("Search %@", tab.title), text: $tab.searchText)
                .accessibilityIdentifier("search-field")
                .textFieldStyle(.plain)
                .font(Theme.font)
                .focused($isFocused)
                .disabled(tab.isPage) // nothing to search on the drives and network pages
                .onExitCommand {
                    tab.clearSearch()
                    tab.requestListFocus()
                }
                .onSubmit { tab.requestListFocus() }
            if !tab.isSearchActive {
                AppIcon(name: "search_regular", size: 14)
                    .foregroundStyle(Theme.secondaryText.swiftUI)
            } else {
                Button {
                    tab.clearSearch()
                } label: {
                    AppIcon(name: "dismiss_regular", size: 12)
                }
                .buttonStyle(SubtleButtonStyle(padding: EdgeInsets(top: 3, leading: 3, bottom: 3, trailing: 3)))
                .hint(L10n.text("Clear search"))
            }
            Button {
                showsOptions.toggle()
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(tab.searchFilters.isEmpty ? Theme.secondaryText.swiftUI : Theme.accent.swiftUI)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(tab.isPage)
            .accessibilityIdentifier("search-options")
            .accessibilityLabel(L10n.text("Search options"))
            .hint(L10n.text("Search options"))
            .popover(isPresented: $showsOptions, arrowEdge: .bottom) {
                VStack(alignment: .trailing, spacing: 12) {
                    Form {
                        if tab.canSearchRecursively {
                            Picker(L10n.text("Search scope"), selection: $tab.searchScope) {
                                ForEach(FileSearch.Scope.allCases, id: \.rawValue) { Text($0.title).tag($0) }
                            }
                            .accessibilityIdentifier("search-scope")
                        }
                        Picker(L10n.text("Type"), selection: $tab.searchFilters.kind) {
                            ForEach(FileSearch.Filters.Kind.allCases, id: \.rawValue) { Text($0.title).tag($0) }
                        }
                        .accessibilityIdentifier("search-kind")
                        Picker(L10n.text("Date modified"), selection: $tab.searchFilters.modified) {
                            ForEach(FileSearch.Filters.Modified.allCases, id: \.rawValue) { Text($0.title).tag($0) }
                        }
                        .accessibilityIdentifier("search-modified")
                        Picker(L10n.text("Size"), selection: $tab.searchFilters.size) {
                            ForEach(FileSearch.Filters.Size.allCases, id: \.rawValue) { Text($0.title).tag($0) }
                        }
                        .accessibilityIdentifier("search-size")
                    }
                    .formStyle(.columns)
                    .pickerStyle(.menu)
                    Divider()
                    Button(L10n.text("Clear filters")) { tab.searchFilters = FileSearch.Filters() }
                        .disabled(tab.searchFilters.isEmpty)
                        .accessibilityIdentifier("clear-search-filters")
                }
                .padding(16)
                .frame(width: 340)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.controlFill.swiftUI))
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(isFocused ? Theme.accent.swiftUI : Theme.controlStroke.swiftUI, lineWidth: 1)
        )
        .onChange(of: model.focusSearchToken) { isFocused = true }
    }
}
