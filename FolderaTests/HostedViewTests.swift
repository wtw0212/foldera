import AppKit
import SwiftUI
import Testing
@testable import Foldera

@MainActor
private final class TestHost<Content: View> {
    let view: NSHostingView<Content>
    let window: NSWindow

    init(_ content: Content) {
        view = NSHostingView(rootView: content)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
    }

    isolated deinit { window.close() }

    func descendants<T: NSView>(_ type: T.Type) -> [T] {
        func collect(_ view: NSView) -> [T] {
            ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap(collect)
        }
        return collect(view)
    }
}

@Suite(.serialized)
@MainActor
struct HostedViewTests {
    private func content(_ tab: BrowserTab, background: @escaping (URL) -> Void = { _ in }) -> FileViewContent {
        FileViewContent(tab: tab, items: tab.visibleItems, selection: tab.selection, showExtensions: true, cutURLs: [],
            renameRequest: tab.renameRequest, focusToken: tab.focusListToken, openInNewTab: { _ in }, openInBackgroundTab: background)
    }

    private func grid(_ tab: BrowserTab, mode: ViewMode, background: @escaping (URL) -> Void = { _ in }) -> FileGridView {
        FileGridView(content: content(tab, background: background), mode: mode)
    }

    private func list(_ tab: BrowserTab, search: Bool = false) -> FileListView {
        FileListView(content: content(tab), sort: tab.sort, rowHeight: 30, isSearchResults: search)
    }

    @Test func iconViewsCreateItemsSyncSelectionAndNavigateFolders() async throws {
        let directory = try TestDirectory()
        let folder = try directory.folder("nested"), text = try directory.file("note.txt")
        let tab = try await loadedTab(directory.url)
        var background: URL?
        let host = TestHost(grid(tab, mode: .largeIcons) { background = $0 })
        try await eventually { host.descendants(FileCollectionView.self).first?.numberOfItems(inSection: 0) == 2 }
        let collection = try #require(host.descendants(FileCollectionView.self).first)
        let coordinator = try #require(collection.delegate as? FileGridView.Coordinator)
        #expect(coordinator.collectionView(collection, numberOfItemsInSection: 0) == 2)
        let index = try #require(coordinator.items.firstIndex { $0.url == text })
        collection.selectionIndexPaths = [IndexPath(item: index, section: 0)]
        coordinator.collectionView(collection, didSelectItemsAt: collection.selectionIndexPaths)
        #expect(tab.selection == [text] && coordinator.hasSelection)
        #expect(coordinator.collectionView(collection, pasteboardWriterForItemAt: IndexPath(item: index, section: 0)) as? NSURL == text as NSURL)
        for mode in ViewMode.allCases where mode != .details {
            host.view.rootView = grid(tab, mode: mode) { background = $0 }
            host.view.layoutSubtreeIfNeeded()
            try await eventually { coordinator.presentation.mode == mode }
            #expect(collection.selectionIndexPaths == [IndexPath(item: index, section: 0)])
        }
        let folderIndex = try #require(coordinator.items.firstIndex { $0.url == folder })
        coordinator.openInBackgroundTab(index: folderIndex)
        #expect(background == folder)
        #expect(coordinator.contextMenu(forRow: -1) != nil && coordinator.contextMenu(forRow: index) != nil)
        coordinator.open(row: coordinator.items.count)
        #expect(tab.url == directory.url)
        coordinator.open(row: folderIndex)
        #expect(tab.url == folder)
        collection.selectionIndexPaths = []
        coordinator.collectionView(collection, didDeselectItemsAt: [])
        #expect(tab.selection.isEmpty)
    }

    @Test func detailsViewAddsAndRemovesSearchColumnAndSynchronizesSort() async throws {
        let directory = try TestDirectory()
        try directory.file("note.txt"); try directory.folder("nested")
        let tab = try await loadedTab(directory.url)
        let host = TestHost(list(tab))
        try await eventually { host.descendants(FileTableView.self).first?.numberOfRows == 2 }
        let table = try #require(host.descendants(FileTableView.self).first)
        let coordinator = try #require(table.delegate as? FileListView.Coordinator)
        #expect(table.numberOfColumns == 4 && coordinator.numberOfRows(in: table) == 2)
        table.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        coordinator.tableView(table, sortDescriptorsDidChange: [])
        #expect(tab.sort.field == .size && !tab.sort.ascending)
        table.selectRowIndexes([1], byExtendingSelection: false)
        coordinator.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        #expect(tab.selection == [coordinator.items[1].url])
        host.view.rootView = list(tab, search: true)
        host.view.layoutSubtreeIfNeeded()
        try await eventually { table.numberOfColumns == 5 }
        for column in table.tableColumns {
            #expect(coordinator.tableView(table, viewFor: column, row: 1) != nil)
            #expect((coordinator.tableView(table, typeSelectStringFor: column, row: 1) != nil) == (column.identifier.rawValue == "name"))
        }
        #expect(coordinator.tableView(table, viewFor: NSTableColumn(identifier: .init("unknown")), row: 0) == nil)
        #expect(coordinator.tableView(table, viewFor: nil, row: 0) == nil)
        #expect(coordinator.tableView(table, pasteboardWriterForRow: 1) as? NSURL == coordinator.items[1].url as NSURL)
        #expect(coordinator.contextMenu(forRow: 1) != nil && coordinator.contextMenu(forRow: -1) != nil)
        host.view.rootView = list(tab)
        host.view.layoutSubtreeIfNeeded()
        try await eventually { table.numberOfColumns == 4 }
        #expect(table.itemRow(at: NSPoint(x: table.columnsMaxX + 1, y: 10)) == nil)
    }

    @Test func hidingTheLastColumnKeepsRowsClickable() async throws {
        let directory = try TestDirectory(), preferences = try TestPreferences()
        try directory.file("note.txt")
        let tab = try await loadedTab(directory.url, settings: AppSettings(defaults: preferences.defaults))
        tab.columns.toggle(.size)
        let host = TestHost(list(tab))
        try await eventually { host.descendants(FileTableView.self).first?.numberOfRows == 1 }
        let table = try #require(host.descendants(FileTableView.self).first)
        #expect(table.tableColumns.last?.isHidden == true)
        #expect(table.itemRow(at: NSPoint(x: 20, y: 10)) == 0)
        #expect(table.itemRow(at: NSPoint(x: table.columnsMaxX + 1, y: 10)) == nil)
    }

    private func itemsView(in host: TestHost<AnyView>, icons: Bool) -> (any FileItemsView)? {
        icons ? host.descendants(FileCollectionView.self).first : host.descendants(FileTableView.self).first
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, in view: NSView) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
    }

    @Test(arguments: [false, true])
    func onlyTheItemUnderThePointerIsHighlighted(icons: Bool) async throws {
        let directory = try TestDirectory()
        for name in ["a.txt", "b.txt"] { try directory.file(name) }
        let tab = try await loadedTab(directory.url)
        let host = TestHost(icons ? AnyView(grid(tab, mode: .largeIcons)) : AnyView(list(tab)))
        try await eventually { itemsView(in: host, icons: icons)?.nameCell(row: 1) != nil }
        let view = try #require(itemsView(in: host, icons: icons))
        func highlighted() -> [Int] {
            (0..<2).filter { row in
                if let table = view as? FileTableView { return (table.rowView(atRow: row, makeIfNecessary: false) as? FileRowView)?.isHovered == true }
                return (view.nameCell(row: row) as? FileGridCell)?.isHovered == true
            }
        }
        for row in [0, 1] {
            let frame = view.itemFrame(row: row)
            view.hover.mouseMoved(with: try mouseEvent(.mouseMoved, at: NSPoint(x: frame.minX + 20, y: frame.midY), in: view))
            #expect(highlighted() == [row] && view.hover.row == row)
        }
        view.hover.mouseExited(with: try mouseEvent(.mouseMoved, at: .zero, in: view))
        #expect(highlighted().isEmpty && view.trackingAreas.filter { $0.owner === view.hover }.count == 1)
    }

    /// Share in the context menu uses the row it was opened on, and the folder can lose items while the menu is open.
    @Test(arguments: [false, true])
    func rowsThatAreGoneHaveNoFrame(icons: Bool) async throws {
        let directory = try TestDirectory()
        try directory.file("a.txt")
        let tab = try await loadedTab(directory.url)
        let host = TestHost(icons ? AnyView(grid(tab, mode: .largeIcons)) : AnyView(list(tab)))
        try await eventually { itemsView(in: host, icons: icons)?.nameCell(row: 0) != nil }
        let view = try #require(itemsView(in: host, icons: icons))
        #expect(view.itemFrame(row: 0) != .zero)
        #expect(view.itemFrame(row: -1) == .zero && view.itemFrame(row: 1) == .zero)
    }

    /// The second slow click on a name renames it, unless the selection has changed before the rename starts.
    @Test(arguments: [false, true], [false, true])
    func slowClicksOnANameRenameIt(icons: Bool, selectingAnother: Bool) async throws {
        let directory = try TestDirectory(), first = try directory.file("a.txt")
        try directory.file("b.txt")
        let tab = try await loadedTab(directory.url)
        tab.selection = [first]
        let host = TestHost(icons ? AnyView(grid(tab, mode: .largeIcons)) : AnyView(list(tab)))
        // A new view takes the focus a moment later.
        try await eventually { (host.window.firstResponder as? any FileItemsView)?.nameCell(row: 1) != nil }
        let view = try #require(itemsView(in: host, icons: icons)), label = try #require(view.nameCell(row: 0)?.nameLabel)
        let point = label.convert(NSPoint(x: label.bounds.midX, y: label.bounds.midY), to: view)
        #expect(view.isOnName(point, row: 0) && !view.isOnName(point, row: 1) && !view.isOnName(view.itemFrame(row: 0).origin, row: 0))
        view.slowClick.mouseDown(try mouseEvent(.leftMouseDown, at: point, in: view), wasOnlySelection: true, onLabel: true, wasFocused: true)
        view.slowClickReleased(try mouseEvent(.leftMouseUp, at: point, in: view), row: 0)
        if selectingAnother { view.show([1]) }
        try await eventually { !view.slowClick.isPending }
        #expect((tab.renameRequest != nil || host.window.firstResponder is NSText) == !selectingAnother)
    }

    /// The view keeps its rows while a name is edited, so its data must not change under it either.
    @Test(arguments: [false, true])
    func aFolderChangingDuringARenameShowsUpOnceTheRenameEnds(icons: Bool) async throws {
        let directory = try TestDirectory()
        let a = try directory.file("a.txt"), b = try directory.file("b.txt"), c = try directory.file("c.txt")
        let tab = try await loadedTab(directory.url)
        tab.selection = [c]
        let content = { icons ? AnyView(self.grid(tab, mode: .largeIcons)) : AnyView(self.list(tab)) }
        let host = TestHost(content())
        let rows = {
            icons ? host.descendants(FileCollectionView.self).first.map { $0.numberOfItems(inSection: 0) }
                : host.descendants(FileTableView.self).first.map(\.numberOfRows)
        }
        try await eventually { rows() == 3 }
        let shown = {
            icons ? (host.descendants(FileCollectionView.self).first?.delegate as? FileGridView.Coordinator)?.items.count
                : (host.descendants(FileTableView.self).first?.delegate as? FileListView.Coordinator)?.items.count
        }
        // A new view takes the focus a moment later, which would end the edit.
        try await eventually { host.window.firstResponder is FileTableView || host.window.firstResponder is FileCollectionView }
        if icons { (host.descendants(FileCollectionView.self).first?.delegate as? FileGridView.Coordinator)?.beginEditing(row: 0) }
        else { (host.descendants(FileTableView.self).first?.delegate as? FileListView.Coordinator)?.beginEditing(row: 0) }
        #expect(host.window.firstResponder is NSText, "editing the first name")
        try FileManager.default.removeItem(at: a)
        try FileManager.default.removeItem(at: b)
        tab.reload()
        try await eventually { tab.items.count == 1 }
        host.view.rootView = content()
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(rows() == 3 && shown() == 3)
        host.window.makeFirstResponder(nil)
        try await eventually { rows() == 1 && shown() == 1 }
        let selected = icons ? host.descendants(FileCollectionView.self).first?.selectionIndexPaths.map(\.item)
            : host.descendants(FileTableView.self).first.map { Array($0.selectedRowIndexes) }
        #expect(selected == [0] && tab.selection == [c])
    }

    /// ⌘↑ and Back work while a name is edited.
    @Test(arguments: [false, true])
    func goingToAnotherFolderDuringARenameFinishesItAndShowsThatFolder(icons: Bool) async throws {
        let directory = try TestDirectory()
        let folder = try directory.folder("folder"), file = try directory.file("folder/a.txt")
        for name in ["x.txt", "y.txt"] { try directory.file(name) }
        let tab = try await loadedTab(folder)
        let content = { icons ? AnyView(self.grid(tab, mode: .largeIcons)) : AnyView(self.list(tab)) }
        let host = TestHost(content())
        let shown = {
            icons ? (host.descendants(FileCollectionView.self).first?.delegate as? FileGridView.Coordinator)?.items.count
                : (host.descendants(FileTableView.self).first?.delegate as? FileListView.Coordinator)?.items.count
        }
        try await eventually { shown() == 1 && (host.window.firstResponder is FileTableView || host.window.firstResponder is FileCollectionView) }
        if icons { (host.descendants(FileCollectionView.self).first?.delegate as? FileGridView.Coordinator)?.beginEditing(row: 0) }
        else { (host.descendants(FileTableView.self).first?.delegate as? FileListView.Coordinator)?.beginEditing(row: 0) }
        let editor = try #require(host.window.firstResponder as? NSText)
        editor.string = "renamed.txt"
        tab.goUp()
        host.view.rootView = content()
        host.view.layoutSubtreeIfNeeded()
        try await eventually { !tab.isLoading && tab.items.count == 3 && !(host.window.firstResponder is NSText) }
        host.view.rootView = content()
        try await eventually { shown() == 3 }
        #expect(!FileOperations.exists(file) && FileOperations.exists(directory.path("folder/renamed.txt")))
        #expect(tab.selection.map(\.lastPathComponent) == ["folder"], "the folder it came from")
    }

    @Test func reorderedColumnsKeepInlineRenameAndPersistTheirWidths() async throws {
        let directory = try TestDirectory(), preferences = try TestPreferences()
        let file = try directory.file("note.txt")
        let settings = AppSettings(defaults: preferences.defaults)
        let tab = try await loadedTab(directory.url, settings: settings)
        let host = TestHost(list(tab))
        try await eventually { host.descendants(FileTableView.self).first?.numberOfRows == 1 }
        let table = try #require(host.descendants(FileTableView.self).first)
        let coordinator = try #require(table.delegate as? FileListView.Coordinator)
        table.moveColumn(table.column(withIdentifier: .init("size")), toColumn: 0)
        coordinator.tableViewColumnDidMove(Notification(name: NSTableView.columnDidMoveNotification, object: table))
        let name = try #require(table.tableColumn(withIdentifier: .init("name")))
        name.width = 451
        coordinator.tableViewColumnDidResize(Notification(name: NSTableView.columnDidResizeNotification, object: table))
        #expect(tab.columns.ordered.first == .size && tab.columns.widths["name"] == 451)
        let reopened = BrowserTab(url: directory.url, settings: settings)
        #expect(reopened.columns == tab.columns)
        coordinator.beginEditing(row: 0)
        let cell = try #require(table.view(atColumn: table.column(withIdentifier: .init("name")), row: 0, makeIfNecessary: true) as? NameCellView)
        #expect(cell.nameLabel.isEditable && cell.nameLabel.currentEditor() != nil)
        #expect(cell.nameLabel.stringValue == file.lastPathComponent)
        cell.nameLabel.currentEditor()?.string = "renamed.txt"
        host.window.makeFirstResponder(table)
        try await eventually { FileOperations.exists(directory.path("renamed.txt")) }
        #expect(!FileOperations.exists(file))
        tab.columns.toggle(.kind)
        host.view.rootView = list(tab)
        host.view.layoutSubtreeIfNeeded()
        try await eventually { table.tableColumn(withIdentifier: .init("kind"))?.isHidden == true }
    }

    @Test func explorerSwitchesBetweenDetailsIconsDualPaneAndDrives() async throws {
        let directory = try TestDirectory(), preferences = try TestPreferences()
        let settings = AppSettings(defaults: preferences.defaults)
        settings.showNavigationPane = true
        settings.sidePane = .details
        let model = ExplorerWindowModel(settings: settings)
        model.primaryTab.navigate(to: directory.url)
        model.primaryTab.viewMode = .details
        try await eventually { !model.primaryTab.isLoading }
        let host = TestHost(ExplorerWindow(model: model, settings: settings))
        try await eventually { !host.descendants(FileTableView.self).isEmpty }
        model.primaryTab.viewMode = .tiles
        try await eventually { !host.descendants(FileCollectionView.self).isEmpty }
        model.toggleDualPane()
        try await eventually { host.descendants(NSSplitView.self).count >= 2 }
        model.focusedPane = .secondary
        model.activeTab.navigate(to: BrowserTab.thisMacURL)
        #expect(model.activeTab.isThisMac)
        try await Task.sleep(for: .milliseconds(100))
        #expect(host.view.fittingSize.width > 0 && VolumeMonitor.shared.volumes.count > 0)
        model.toggleDualPane()
        model.primaryTab.navigate(to: directory.path("missing"))
        try await eventually { model.primaryTab.loadError != nil }
        #expect(host.view.fittingSize.height > 0)
    }

    @Test func openingTheSecondPaneKeepsTheFocusInTheFirst() async throws {
        let directory = try TestDirectory(), preferences = try TestPreferences()
        let settings = AppSettings(defaults: preferences.defaults)
        let model = ExplorerWindowModel(url: directory.url, settings: settings)
        let host = TestHost(ExplorerWindow(model: model, settings: settings))
        try await eventually { host.window.firstResponder is FileTableView }
        model.toggleDualPane()
        try await eventually { host.descendants(FileTableView.self).count == 2 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.focusedPane == .primary)
        model.focusedPane = .secondary
        model.activeTab.requestListFocus()
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.focusedPane == .secondary)
    }

    @Test func swipeOverlayDrawsDirectionAndProgressAndClearsAfterAFlash() async throws {
        let feedback = SwipeFeedback()
        let host = TestHost(SwipeArrowOverlay(feedback: feedback))
        func pixels() throws -> Data {
            host.view.layoutSubtreeIfNeeded()
            let image = try #require(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: image)
            return try #require(image.tiffRepresentation)
        }
        let idle = try pixels()
        feedback.update(.back, progress: 0.1)
        try await Task.sleep(for: .milliseconds(100))
        let partial = try pixels()
        #expect(partial != idle && !feedback.isArmed)
        feedback.update(.forward, progress: 1)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try pixels() != partial && feedback.isArmed)
        feedback.flash(.back)
        try await eventually { !feedback.isActive }
        #expect(feedback.progress == 0)
    }

    @Test func dualPaneSwipeArrowAppearsOnlyInTheActivePane() async throws {
        let directory = try TestDirectory(), preferences = try TestPreferences()
        let settings = AppSettings(defaults: preferences.defaults)
        settings.showNavigationPane = false
        let model = ExplorerWindowModel(url: directory.url, settings: settings), swipe = SwipeFeedback()
        model.toggleDualPane()
        model.focusedPane = .secondary
        let host = TestHost(ExplorerWindow(model: model, settings: settings, swipe: swipe))
        try await eventually { host.descendants(NSSplitView.self).count >= 2 }
        try await Task.sleep(for: .milliseconds(200))
        func halves() throws -> (left: Data, right: Data) {
            host.view.layoutSubtreeIfNeeded()
            let bounds = host.view.bounds
            func capture(_ rect: NSRect) throws -> Data {
                let image = try #require(host.view.bitmapImageRepForCachingDisplay(in: rect))
                host.view.cacheDisplay(in: rect, to: image)
                return try #require(image.tiffRepresentation)
            }
            return (try capture(NSRect(x: 0, y: 0, width: bounds.midX - 2, height: bounds.height)),
                    try capture(NSRect(x: bounds.midX + 2, y: 0, width: bounds.midX - 2, height: bounds.height)))
        }
        // Wait for both panes to finish loading and drawing, so only the arrow can change what's captured.
        try await eventually { !model.primaryTab.isLoading && !(model.secondaryTab?.isLoading ?? true) }
        var idle = try halves()
        try await eventually {
            guard let next = try? halves() else { return false }
            defer { idle = next }
            return next == idle
        }
        // Back draws at the pane's left edge; across the whole window it would land in the left pane.
        swipe.update(.back, progress: 1)
        try await Task.sleep(for: .milliseconds(200))
        let swiping = try halves()
        #expect(swiping.left == idle.left)
        #expect(swiping.right != idle.right)
    }
}
