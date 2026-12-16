import AppKit
import SwiftUI

/// What a pane shows, whether as a list or as icons.
struct FileViewContent {
    let tab: BrowserTab
    let items: [FileItem]
    let selection: Set<URL>
    let showExtensions: Bool
    let cutURLs: Set<URL>
    let renameRequest: BrowserTab.RenameRequest?
    let focusToken: Int
    let openInNewTab: (URL) -> Void
    let openInBackgroundTab: (URL) -> Void
    var onFocus: () -> Void = {}
    /// Whether a view that just appeared takes the keyboard focus. The other pane's mustn't.
    var takesFocus = true
}

/// The table or the collection view, as their coordinator uses it.
protocol FileItemsView: NSView {
    var commands: FileViewCommands? { get set }
    /// Called when the view takes keyboard focus (used to track the active pane).
    var onFocus: (() -> Void)? { get set }
    var selectedRows: [Int] { get }

    /// Asks for every item again.
    func reload(mode: ViewMode, selecting rows: IndexSet)
    /// Selects `rows` and scrolls to the first, unless they are the selection already.
    func show(_ rows: IndexSet)
    /// Scrolls to an item and returns its name, to be edited in place.
    func nameEditor(row: Int) -> (label: NSTextField, setEditing: (Bool) -> Void)?
    func setDraggingSourceOperationMask(_ mask: NSDragOperation, forLocal isLocal: Bool)
}

/// The part of the list and icon views that is the same: what they show, their selection, renaming in place, and the commands
/// of their keys and menus. Each adds the data source and delegate its own view needs.
class FileViewCoordinator<ItemsView: FileItemsView>: NSObject, FileViewCommands {
    struct Presentation: Equatable {
        var mode = ViewMode.details
        var showExtensions = true
        var cutURLs: Set<URL> = []
        var localeIdentifier = ""
    }

    private(set) weak var view: ItemsView?
    private(set) var items: [FileItem] = []
    private(set) var presentation = Presentation()
    private(set) var isSyncing = false

    private var content: FileViewContent?
    private var nextPresentation = Presentation()
    private var folder: URL?
    private var handledRename: UUID?
    private let renamer = InlineRenamer()

    var tab: BrowserTab? { content?.tab }

    override init() {
        super.init()
        renamer.onFinish = { [weak self] in
            guard let self, let view = self.view else { return }
            self.refresh(reload: true)
            view.window?.makeFirstResponder(view)
        }
    }

    func makeScrollView(for view: ItemsView) -> NSScrollView {
        self.view = view
        view.commands = self
        view.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        view.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        view.registerForDraggedTypes(ItemPasteboard.types)

        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.content
        return scroll
    }

    /// Shows `content`, and takes the focus or starts a rename when it asks for that.
    func update(_ content: FileViewContent, mode: ViewMode, locale: Locale) {
        let previous = self.content
        self.content = content
        guard let view else { return }
        view.onFocus = content.onFocus

        let tabChanged = previous?.tab.id != content.tab.id
        // Going to another folder ends a rename, as a click elsewhere does: until then the old folder's items stay.
        let endsRename = folder != content.tab.url && renamer.isEditing
        folder = content.tab.url
        nextPresentation = Presentation(mode: mode, showExtensions: content.showExtensions, cutURLs: content.cutURLs, localeIdentifier: locale.identifier)
        if tabChanged { view.scroll(.zero) }
        refresh(reload: tabChanged)

        if tabChanged ? content.takesFocus : endsRename || previous?.focusToken != content.focusToken {
            DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        }
        if let request = content.renameRequest, request.id != handledRename, content.items.contains(where: { $0.url == request.url }) {
            handledRename = request.id
            DispatchQueue.main.async { [self] in
                guard let row = items.firstIndex(where: { $0.url == request.url }) else { return }
                beginEditing(row: row)
            }
        }
    }

    /// Shows the content's items and selection. The view keeps its rows while a name is edited, so `items` must keep
    /// matching them; this runs again once the edit ends.
    private func refresh(reload: Bool) {
        guard !renamer.isEditing, let view, let content else { return }
        let reloads = reload || items != content.items || presentation != nextPresentation
        if reloads {
            items = content.items
            presentation = nextPresentation
        }
        let rows = content.tab.rows(of: content.selection, in: items)
        syncing {
            if reloads { view.reload(mode: presentation.mode, selecting: rows) }
            view.show(rows)
        }
    }

    /// Changes the view without taking it for something the user did.
    func syncing(_ body: () -> Void) {
        isSyncing = true
        body()
        isSyncing = false
    }

    func pushSelection() {
        guard !isSyncing, let view else { return }
        tab?.selection = Set(view.selectedRows.compactMap { $0 < items.count ? items[$0].url : nil })
        QuickLook.shared.selectionChanged()
    }

    func open(row: Int) {
        guard items.indices.contains(row) else { return }
        tab?.open(items[row])
    }

    func beginEditing(row: Int) {
        guard let tab, items.indices.contains(row), let name = view?.nameEditor(row: row) else { return }
        renamer.begin(field: name.label, item: items[row], showExtensions: presentation.showExtensions, tab: tab, setEditing: name.setEditing)
    }

    /// Dropping on a folder targets that folder; anywhere else targets the current folder.
    func dropTarget(row: Int, isOnItem: Bool) -> URL? {
        isOnItem && items.indices.contains(row) && items[row].isNavigable ? items[row].url : tab?.url
    }

    func isCut(_ item: FileItem) -> Bool { presentation.cutURLs.contains(item.url) && FileClipboard.shared.isCut(item.url) }

    // MARK: FileViewCommands

    func openSelection() { tab?.openSelection() }
    func beginRename() { tab?.beginRename() }
    func goUp() { tab?.goUp() }
    func goBack() { tab?.goBack() }
    func trashSelection() { tab?.trashSelection() }
    func cutSelection() { tab?.cutSelection() }
    func copySelection() { tab?.copySelection() }
    func paste() { tab?.paste() }
    func zoom(in zoomIn: Bool) { tab?.zoom(in: zoomIn) }
    var hasSelection: Bool { view?.selectedRows.isEmpty == false }
    var canPaste: Bool { tab?.canPaste ?? false }

    func openInBackgroundTab(index: Int) {
        guard items.indices.contains(index), items[index].isNavigable else { return }
        content?.openInBackgroundTab(items[index].url)
    }

    func toggleQuickLook() {
        QuickLook.shared.toggle { [weak self] in self?.tab?.selectedItems.map(\.url) ?? [] }
    }

    func contextMenu(forRow row: Int) -> NSMenu? {
        guard let content else { return nil }
        // Selection may have just changed from the right-click; push it to the tab first.
        pushSelection()
        return row >= 0
            ? ContextMenus.itemMenu(tab: content.tab, openInNewTab: content.openInNewTab)
            : ContextMenus.backgroundMenu(tab: content.tab)
    }
}
