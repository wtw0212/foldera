import AppKit

/// The table or the collection view, as their coordinator and the helpers below use it. A row is an item's place in the list.
protocol FileItemsView: NSView {
    var commands: FileViewCommands? { get set }
    /// Called when the view takes keyboard focus (used to track the active pane).
    var onFocus: (() -> Void)? { get set }
    var selectedRows: [Int] { get }
    var hover: HoverTracker { get }
    var slowClick: SlowClickRename { get }
    var zoomGesture: ZoomGesture { get set }

    /// Asks for every item again.
    func reload(mode: ViewMode, selecting rows: IndexSet)
    /// Selects `rows` and scrolls to the first, unless they are the selection already.
    func show(_ rows: IndexSet)
    /// The item at `point`, or nil in empty space.
    func itemRow(at point: NSPoint) -> Int?
    func itemFrame(row: Int) -> NSRect
    /// Highlights the item at `row` and no other.
    func showHover(on row: Int?)
    /// The cell showing an item's name, if it is on screen.
    func nameCell(row: Int) -> (any NameCell)?
    /// Scrolls to an item and returns its cell, for its name to be edited in place.
    func revealNameCell(row: Int) -> (any NameCell)?
    func setDraggingSourceOperationMask(_ mask: NSDragOperation, forLocal isLocal: Bool)
}

/// What both views do with the mouse and keys. Where a method returns false, the event is left to the view.
extension FileItemsView {
    func itemRow(for event: NSEvent) -> Int? { itemRow(at: convert(event.locationInWindow, from: nil)) }

    func movedToWindow() {
        // Otherwise a new window starts in the search field, whose editor wakes spelling and AutoFill.
        window?.initialFirstResponder = self
        hover.follow(self)
    }

    func handlesKey(_ event: NSEvent) -> Bool {
        slowClick.cancel()
        guard let commands else { return false }
        return FileKeys.handle(event, commands)
    }

    /// ⌘-scrolls and pinches change the layout.
    func handlesZoom(_ event: NSEvent) -> Bool {
        guard let commands else { return false }
        let step = zoomGesture.step(for: event)
        if step != 0 { commands.zoom(in: step > 0) }
        return true
    }

    /// A middle click opens the folder under it in a background tab.
    func handlesMiddleClick(_ event: NSEvent) -> Bool {
        slowClick.cancel()
        guard event.buttonNumber == 2 else { return false }
        if let row = itemRow(for: event) { commands?.openInBackgroundTab(index: row) }
        return true
    }

    /// Call before the view handles a press on `row`.
    func slowClickPressed(_ event: NSEvent, row: Int?) {
        let point = convert(event.locationInWindow, from: nil)
        slowClick.mouseDown(
            event,
            wasOnlySelection: row.map { selectedRows == [$0] } ?? false,
            onLabel: row.map { isOnName(point, row: $0) } ?? false,
            wasFocused: window?.isKeyWindow == true && window?.firstResponder === self
        )
    }

    /// Call when the press may have ended: the views track it themselves, so the release usually is the current event once they
    /// have handled the press, and seldom arrives in `mouseUp`.
    func slowClickReleased(_ event: NSEvent?, row: Int?) {
        guard let event, event.type == .leftMouseUp, let row else { return }
        slowClick.mouseUp(at: event.locationInWindow) { [weak self] in
            guard let self, selectedRows == [row], window?.firstResponder === self else { return }
            commands?.beginRename()
        }
    }

    /// Only the name text renames, like Explorer; the icon and the rest of the item just select.
    func isOnName(_ point: NSPoint, row: Int) -> Bool {
        guard let label = nameCell(row: row)?.nameLabel, let cell = label.superview else { return false }
        return cell.convert(label.frame, to: self).contains(point)
    }

    /// The system share picker (AirDrop, Mail, Messages, …) opened by hand: the standard Share submenu shows its panel at the top
    /// of the window, while this one points at the item.
    func share(_ urls: [URL], from row: Int) {
        NSSharingServicePicker(items: urls).show(relativeTo: itemFrame(row: row), of: self, preferredEdge: .maxY)
    }
}

/// Highlights the item under the pointer. One tracking area covers the whole view, so at most one item is ever highlighted:
/// per-row tracking missed "mouse exited" events when rows were scrolled or reloaded under the pointer, leaving stale
/// highlights behind.
final class HoverTracker: NSResponder {
    private weak var view: (any FileItemsView)?
    private(set) var row: Int? {
        didSet { if row != oldValue { view?.showHover(on: row) } }
    }

    /// The area keeps to the visible part of the view by itself.
    func follow(_ view: any FileItemsView) {
        guard self.view == nil else { return }
        self.view = view
        view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) { row = view?.itemRow(for: event) }
    override func mouseExited(with event: NSEvent) { row = nil }

    /// Looks again at which item is under the pointer, after scrolling or reloading.
    func refresh() {
        guard let view, let window = view.window else { row = nil; return }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        row = window.isKeyWindow && view.visibleRect.contains(point) ? view.itemRow(at: point) : nil
        view.showHover(on: row) // also when it is the same row: its cell may be another one now
    }

    /// The view needs a moment to lay out the items it loaded.
    func refreshAfterReload() {
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }
}

/// A cell showing an item's icon and its name, which can be edited in place.
protocol NameCell: NSView {
    var iconView: NSImageView { get }
    var nameLabel: NSTextField { get }
    func setEditing(_ editing: Bool)
}

extension NameCell {
    func showName(of item: FileItem, showExtensions: Bool, dimmed: Bool) {
        nameLabel.stringValue = item.title(showExtensions: showExtensions)
        // Hidden items (shown with "Hidden items" on) get a faded icon and gray name, like Explorer.
        iconView.alphaValue = item.isHidden ? 0.45 : 1
        nameLabel.textColor = item.isHidden ? Theme.tertiaryText : Theme.text
        alphaValue = dimmed ? 0.5 : 1
    }

    /// Turns the label into a text field, and back.
    func setNameEditable(_ editable: Bool) {
        nameLabel.isEditable = editable
        nameLabel.isSelectable = editable
        nameLabel.isBordered = editable
        nameLabel.drawsBackground = editable
        nameLabel.backgroundColor = Theme.content
    }
}
