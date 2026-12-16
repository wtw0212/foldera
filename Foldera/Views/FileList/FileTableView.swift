import AppKit
import Quartz

/// Commands the table forwards to its owner. Keeps key handling and the responder chain in AppKit
/// while the actual behavior lives in `BrowserTab`.
@MainActor
protocol FileViewCommands: AnyObject {
    func openSelection()
    func beginRename()
    func goUp()
    func goBack()
    func trashSelection()
    func cutSelection()
    func copySelection()
    func paste()
    func toggleQuickLook()
    /// Switches to a bigger (`in`) or smaller layout.
    func zoom(in zoomIn: Bool)
    /// Middle-click: opens the folder at `index` in a background tab.
    func openInBackgroundTab(index: Int)
    var hasSelection: Bool { get }
    var canPaste: Bool { get }
    func contextMenu(forRow row: Int) -> NSMenu?
}

/// Turns ⌘-scroll and trackpad pinches into zoom steps (+1 bigger, −1 smaller, 0 not yet).
struct ZoomGesture {
    /// Trackpad scrolling (in points) or pinching needed per step.
    static let scrollDistance: CGFloat = 40
    static let pinchAmount: CGFloat = 0.25

    private var scrolled: CGFloat = 0
    private var pinched: CGFloat = 0

    static func isZoomScroll(_ event: NSEvent) -> Bool {
        event.type == .scrollWheel && event.modifierFlags.contains(.command)
    }

    mutating func step(for event: NSEvent) -> Int {
        if event.type == .magnify {
            return step(magnification: event.magnification, began: event.phase.contains(.began))
        }
        // Rolling a wheel away from you, or pushing fingers up, zooms in whatever the scroll direction setting.
        let delta = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
        return step(scroll: delta, precise: event.hasPreciseScrollingDeltas,
                    momentum: !event.momentumPhase.isEmpty, began: event.phase.contains(.began))
    }

    /// A mouse wheel steps once per notch; a trackpad once per `scrollDistance`, ignoring momentum.
    mutating func step(scroll delta: CGFloat, precise: Bool, momentum: Bool, began: Bool) -> Int {
        guard precise else { return delta > 0 ? 1 : delta < 0 ? -1 : 0 }
        if began { scrolled = 0 }
        guard !momentum else { return 0 }
        scrolled += delta
        guard abs(scrolled) >= Self.scrollDistance else { return 0 }
        defer { scrolled = 0 }
        return scrolled > 0 ? 1 : -1
    }

    mutating func step(magnification: CGFloat, began: Bool) -> Int {
        if began { pinched = 0 }
        pinched += magnification
        guard abs(pinched) >= Self.pinchAmount else { return 0 }
        defer { pinched = 0 }
        return pinched > 0 ? 1 : -1
    }
}

/// Keyboard shortcuts and Edit-menu validation shared by the list and icon views.
enum FileKeys {
    /// Handles Explorer-style keys; returns false to let the view handle the event.
    static func handle(_ event: NSEvent, _ commands: FileViewCommands, settings: AppSettings = .shared) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        switch (event.keyCode, flags) {
        case (36, []), (76, []): // Return / Enter opens like Explorer, or renames like Finder (Settings)
            if settings.returnKeyRenames { commands.beginRename() } else { commands.openSelection() }
        case (125, .command): commands.openSelection() // ⌘↓
        case (126, .command): commands.goUp() // ⌘↑
        case (120, []): commands.beginRename() // F2
        case (51, []): commands.goBack() // ⌫ goes back, like Explorer's Backspace
        case (51, .command), (117, []): commands.trashSelection() // ⌘⌫ or forward delete
        case (49, []): commands.toggleQuickLook() // Space, like Finder
        // ⌘= / ⌘+ and ⌘− (main keyboard or keypad); the View menu shows them as ⌘+ and ⌘−.
        case (24, .command), (24, [.command, .shift]), (69, .command): commands.zoom(in: true)
        case (27, .command), (78, .command): commands.zoom(in: false)
        default: return false
        }
        return true
    }

    /// Validation for copy/cut/paste/delete; nil for other actions.
    static func validate(_ item: any NSValidatedUserInterfaceItem, _ commands: FileViewCommands?) -> Bool? {
        switch item.action {
        case #selector(NSText.copy(_:)), #selector(NSText.cut(_:)), #selector(NSText.delete(_:)):
            return commands?.hasSelection ?? false
        case #selector(NSText.paste(_:)):
            return commands?.canPaste ?? false
        default:
            return nil
        }
    }
}

final class FileTableView: NSTableView, FileItemsView {
    weak var commands: FileViewCommands?
    var onFocus: (() -> Void)?
    let hover = HoverTracker()
    let slowClick = SlowClickRename()
    var zoomGesture = ZoomGesture()

    var selectedRows: [Int] { Array(selectedRowIndexes) }

    func reload(mode: ViewMode, selecting rows: IndexSet) { reloadData() }

    func show(_ rows: IndexSet) {
        guard selectedRowIndexes != rows else { return }
        selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first { scrollRowToVisible(first) }
    }

    func itemRow(at point: NSPoint) -> Int? {
        let row = row(at: point)
        return point.x > columnsMaxX || row < 0 ? nil : row
    }

    func itemFrame(row: Int) -> NSRect { rect(ofRow: row) }

    func showHover(on row: Int?) {
        enumerateAvailableRowViews { view, index in (view as? FileRowView)?.isHovered = index == row }
    }

    func nameCell(row: Int) -> (any NameCell)? { nameCell(row: row, makeIfNecessary: false) }

    func revealNameCell(row: Int) -> (any NameCell)? {
        scrollRowToVisible(row)
        return nameCell(row: row, makeIfNecessary: true)
    }

    private func nameCell(row: Int, makeIfNecessary: Bool) -> NameCellView? {
        let column = column(withIdentifier: NSUserInterfaceItemIdentifier(FileColumn.name.rawValue))
        return column < 0 ? nil : view(atColumn: column, row: row, makeIfNecessary: makeIfNecessary) as? NameCellView
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        movedToWindow()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }

    /// Right edge of the last visible column; the empty area beyond it isn't part of any row.
    var columnsMaxX: CGFloat {
        tableColumns.lastIndex { !$0.isHidden }.map { rect(ofColumn: $0).maxX } ?? bounds.width
    }

    /// Row highlights follow the column edge, so redraw them when columns change size or order.
    override func tile() {
        super.tile()
        enumerateAvailableRowViews { rowView, _ in rowView.needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        // Empty space (right of the columns or below the last row) starts a selection box, like Explorer.
        // It never reaches the table, so a double-click there doesn't open the row at the same height.
        guard let row = itemRow(for: event) else {
            slowClick.cancel()
            if event.clickCount == 1 { trackSelectionBox(from: event) }
            return
        }
        slowClickPressed(event, row: row)
        super.mouseDown(with: event)
        slowClickReleased(NSApp.currentEvent, row: row)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        slowClickReleased(event, row: itemRow(for: event))
    }

    override func resignFirstResponder() -> Bool {
        slowClick.cancel()
        return super.resignFirstResponder()
    }

    override func otherMouseUp(with event: NSEvent) {
        if !handlesMiddleClick(event) { super.otherMouseUp(with: event) }
    }

    /// Drags a selection box; rows it touches (within the columns) become selected. ⌘ or ⇧ adds to the selection.
    private func trackSelectionBox(from event: NSEvent) {
        window?.makeFirstResponder(self)
        let start = convert(event.locationInWindow, from: nil)
        let flags = event.modifierFlags
        let extending = flags.contains(.command) || flags.contains(.shift)
        let initial = extending ? selectedRowIndexes : IndexSet()
        if !extending { deselectAll(nil) }

        let box = SelectionBoxView()
        addSubview(box)
        defer { box.removeFromSuperview() }

        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), next.type == .leftMouseDragged {
            autoscroll(with: next)
            let current = convert(next.locationInWindow, from: nil)
            let rect = NSRect(
                x: min(start.x, current.x), y: min(start.y, current.y),
                width: abs(current.x - start.x), height: abs(current.y - start.y)
            )
            box.frame = rect
            var touched = IndexSet()
            if rect.minX <= columnsMaxX {
                let range = rows(in: rect)
                touched = IndexSet(integersIn: range.location..<(range.location + range.length))
            }
            let selection = initial.union(touched)
            if selection != selectedRowIndexes {
                selectRowIndexes(selection, byExtendingSelection: false)
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if ZoomGesture.isZoomScroll(event), handlesZoom(event) { return }
        slowClick.cancel()
        super.scrollWheel(with: event)
        hover.refresh()
    }

    override func magnify(with event: NSEvent) {
        if !handlesZoom(event) { super.magnify(with: event) }
    }

    override func reloadData() {
        slowClick.cancel()
        super.reloadData()
        hover.refreshAfterReload()
    }

    override func didAdd(_ rowView: NSTableRowView, forRow row: Int) {
        super.didAdd(rowView, forRow: row)
        (rowView as? FileRowView)?.isHovered = row == hover.row
    }

    override func keyDown(with event: NSEvent) {
        if !handlesKey(event) { super.keyDown(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        slowClick.cancel()
        let row = itemRow(for: event)
        if let row {
            if !selectedRowIndexes.contains(row) {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else {
            deselectAll(nil)
        }
        window?.makeFirstResponder(self)
        return commands?.contextMenu(forRow: row ?? -1)
    }

    // MARK: Responder chain (Edit menu)

    @objc func copy(_ sender: Any?) { commands?.copySelection() }
    @objc func cut(_ sender: Any?) { commands?.cutSelection() }
    @objc func paste(_ sender: Any?) { commands?.paste() }
    @objc func delete(_ sender: Any?) { commands?.trashSelection() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        FileKeys.validate(item, commands) ?? super.validateUserInterfaceItem(item)
    }

    // Quick Look panel control (called on the main thread by the panel).
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = QuickLook.shared }
    }
    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {}

    override func drawBackground(inClipRect clipRect: NSRect) {
        Theme.content.setFill()
        clipRect.fill()
    }
}

/// Translucent accent rectangle shown while drag-selecting.
final class SelectionBoxView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.borderWidth = 1
        updateLayer()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.borderColor = Theme.accent.cgColor
        layer?.backgroundColor = Theme.accent.withAlphaComponent(0.15).cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
