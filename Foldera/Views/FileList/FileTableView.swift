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

    var selectedRows: [Int] { Array(selectedRowIndexes) }

    func reload(mode: ViewMode, selecting rows: IndexSet) { reloadData() }

    func show(_ rows: IndexSet) {
        guard selectedRowIndexes != rows else { return }
        selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first { scrollRowToVisible(first) }
    }

    func nameEditor(row: Int) -> (label: NSTextField, setEditing: (Bool) -> Void)? {
        scrollRowToVisible(row)
        let column = column(withIdentifier: NSUserInterfaceItemIdentifier(FileColumn.name.rawValue))
        guard column >= 0, let cell = view(atColumn: column, row: row, makeIfNecessary: true) as? NameCellView else { return nil }
        return (cell.label, cell.setEditing)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Otherwise a new window starts in the search field, whose editor wakes spelling and AutoFill.
        window?.initialFirstResponder = self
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

    /// The row under `point`, or -1 in the empty space right of the columns (Explorer behavior).
    func rowInColumns(at point: NSPoint) -> Int {
        point.x > columnsMaxX ? -1 : row(at: point)
    }

    /// Row highlights follow the column edge, so redraw them when columns change size or order.
    override func tile() {
        super.tile()
        enumerateAvailableRowViews { rowView, _ in rowView.needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // Empty space (right of the columns or below the last row) starts a selection box, like Explorer.
        // It never reaches the table, so a double-click there doesn't open the row at the same height.
        if point.x > columnsMaxX || row(at: point) < 0 {
            slowClick.cancel()
            if event.clickCount == 1 { trackSelectionBox(from: event) }
            return
        }
        let row = row(at: point)
        slowClick.mouseDown(event, in: self, target: row, isOnlySelection: isOnlySelection, isOnLabel: { self.isOnNameLabel(point, row: $0) })
        super.mouseDown(with: event)
        // The table tracks the press itself, so the release usually arrives here rather than in mouseUp.
        if let release = NSApp.currentEvent, release.type == .leftMouseUp { slowClickReleased(release, row: row) }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { slowClickReleased(event, row: row) }
    }

    // MARK: Slow click to rename

    let slowClick = SlowClickRename()

    private func slowClickReleased(_ event: NSEvent, row: Int) {
        slowClick.released(event, in: self, target: row, isOnlySelection: isOnlySelection) { [weak self] in self?.commands?.beginRename() }
    }

    private func isOnlySelection(_ row: Int) -> Bool { selectedRowIndexes == IndexSet(integer: row) }

    /// Only the name text renames, like Explorer; the icon and the rest of the row just select.
    func isOnNameLabel(_ point: NSPoint, row: Int) -> Bool {
        let column = column(at: point)
        let cell = column >= 0 ? view(atColumn: column, row: row, makeIfNecessary: false) as? NameCellView : nil
        return SlowClickRename.hits(point, label: cell?.label, in: self)
    }

    override func resignFirstResponder() -> Bool {
        slowClick.cancel()
        return super.resignFirstResponder()
    }

    override func otherMouseUp(with event: NSEvent) {
        slowClick.cancel()
        guard event.buttonNumber == 2 else { return super.otherMouseUp(with: event) }
        let row = rowInColumns(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { commands?.openInBackgroundTab(index: row) }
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

    // MARK: Hover
    // One tracking area for the whole list, so at most one row is ever highlighted. Per-row tracking
    // missed "mouse exited" events when rows were scrolled or reloaded under the pointer, leaving
    // stale highlights behind.

    private var hoverTracking: NSTrackingArea?
    private var hoveredRow = -1 {
        didSet {
            guard hoveredRow != oldValue else { return }
            setHover(oldValue, false)
            setHover(hoveredRow, true)
        }
    }

    private func setHover(_ row: Int, _ hovered: Bool) {
        guard row >= 0, row < numberOfRows else { return }
        (rowView(atRow: row, makeIfNecessary: false) as? FileRowView)?.isHovered = hovered
    }

    /// Re-reads which row is under the pointer (after scrolling, reloading or a mouse move).
    func refreshHover() {
        guard let window else { hoveredRow = -1; return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let inside = visibleRect.contains(point) && window.isKeyWindow
        // Clear every row first so nothing stale survives a reload.
        let visible = rows(in: visibleRect)
        for row in visible.location..<(visible.location + visible.length) {
            if let view = rowView(atRow: row, makeIfNecessary: false) as? FileRowView, view.isHovered, row != hoveredRow {
                view.isHovered = false
            }
        }
        let row = inside ? rowInColumns(at: point) : -1
        if row == hoveredRow { setHover(row, true) } else { hoveredRow = row }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        hoveredRow = rowInColumns(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hoveredRow = -1
    }

    override func scrollWheel(with event: NSEvent) {
        if ZoomGesture.isZoomScroll(event), let commands {
            let step = zoomGesture.step(for: event)
            if step != 0 { commands.zoom(in: step > 0) }
            return
        }
        slowClick.cancel()
        super.scrollWheel(with: event)
        refreshHover()
    }

    override func reloadData() {
        slowClick.cancel()
        super.reloadData()
        DispatchQueue.main.async { [weak self] in self?.refreshHover() }
    }

    override func didAdd(_ rowView: NSTableRowView, forRow row: Int) {
        super.didAdd(rowView, forRow: row)
        (rowView as? FileRowView)?.isHovered = row == hoveredRow
    }

    override func keyDown(with event: NSEvent) {
        slowClick.cancel()
        if let commands, FileKeys.handle(event, commands) { return }
        super.keyDown(with: event)
    }

    private var zoomGesture = ZoomGesture()

    override func magnify(with event: NSEvent) {
        guard let commands else { return super.magnify(with: event) }
        let step = zoomGesture.step(for: event)
        if step != 0 { commands.zoom(in: step > 0) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        slowClick.cancel()
        let row = rowInColumns(at: convert(event.locationInWindow, from: nil))
        if row >= 0 {
            if !selectedRowIndexes.contains(row) {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else {
            deselectAll(nil)
        }
        window?.makeFirstResponder(self)
        return commands?.contextMenu(forRow: row)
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
