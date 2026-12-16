import AppKit
import SwiftUI

/// Details view of the current folder, backed by `NSTableView` for speed with large folders.
struct FileListView: NSViewRepresentable {
    @Environment(\.locale) private var locale
    let content: FileViewContent
    let sort: SortOrder
    let rowHeight: CGFloat
    /// Showing recursive search results: adds the "Folder" column.
    let isSearchResults: Bool

    private typealias Column = FileColumn

    func makeCoordinator() -> Coordinator { Coordinator() }

    private static func makeColumn(_ column: Column) -> NSTableColumn {
        let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
        tableColumn.headerCell = ExplorerHeaderCell(textCell: column.title)
        tableColumn.width = column.width
        tableColumn.minWidth = 60
        if column.field != nil {
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(
                key: column.rawValue,
                ascending: column == .name || column == .kind
            )
        }
        return tableColumn
    }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FileTableView()
        table.setAccessibilityIdentifier("file-list")
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.style = .plain
        table.headerView = ExplorerHeaderView()
        table.headerView?.frame.size.height = 30
        table.cornerView = nil
        table.backgroundColor = Theme.content
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.focusRingType = .none
        table.rowHeight = rowHeight
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))

        for column in Column.allCases where column != .location {
            table.addTableColumn(Self.makeColumn(column))
        }

        return context.coordinator.makeScrollView(for: table)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        guard let table = coordinator.view else { return }
        if table.rowHeight != rowHeight { table.rowHeight = rowHeight }
        let tab = content.tab
        coordinator.syncing {
            let locationID = NSUserInterfaceItemIdentifier(Column.location.rawValue)
            let locationColumn = table.tableColumn(withIdentifier: locationID)
            if isSearchResults, locationColumn == nil {
                table.addTableColumn(Self.makeColumn(.location))
            } else if !isSearchResults, let locationColumn {
                table.removeTableColumn(locationColumn)
            }
            for (index, column) in tab.columns.ordered.filter({ $0 != .location || isSearchResults }).enumerated() {
                let id = NSUserInterfaceItemIdentifier(column.rawValue)
                let current = table.column(withIdentifier: id)
                if current != index { table.moveColumn(current, toColumn: index) }
                if let view = table.tableColumn(withIdentifier: id) {
                    view.isHidden = column != .name && tab.columns.hidden.contains(column)
                    let width = tab.columns.width(of: column)
                    if view.width != width { view.width = width }
                }
            }
            let descriptor = NSSortDescriptor(key: sort.field.rawValue, ascending: sort.ascending)
            if table.sortDescriptors.first != descriptor {
                table.sortDescriptors = [descriptor]
                table.headerView?.needsDisplay = true
            }
        }
        for column in table.tableColumns {
            if let field = Column(rawValue: column.identifier.rawValue), column.title != field.title {
                column.title = field.title
                table.headerView?.needsDisplay = true
            }
        }

        coordinator.update(content, mode: .details, locale: locale)
    }

    // MARK: - Coordinator

    final class Coordinator: FileViewCoordinator<FileTableView>, NSTableViewDataSource, NSTableViewDelegate {
        // MARK: Data source

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            ItemPasteboard.writer(for: items[row].url)
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !isSyncing, let descriptor = tableView.sortDescriptors.first,
                  let key = descriptor.key, let field = SortField(rawValue: key) else { return }
            tab?.sort = SortOrder(field: field, ascending: descriptor.ascending)
        }

        func tableViewColumnDidMove(_ notification: Notification) { saveColumns() }
        func tableViewColumnDidResize(_ notification: Notification) { saveColumns() }

        private func saveColumns() {
            guard !isSyncing, let table = view, let tab else { return }
            var columns = tab.columns
            let shown = table.tableColumns.compactMap { Column(rawValue: $0.identifier.rawValue) }
            var reordered = shown.makeIterator()
            columns.order = columns.ordered.map { shown.contains($0) ? (reordered.next() ?? $0) : $0 }
            for column in table.tableColumns { columns.widths[column.identifier.rawValue] = Double(column.width) }
            tab.columns = columns
        }

        // MARK: Drop

        func tableView(
            _ tableView: NSTableView,
            validateDrop info: any NSDraggingInfo,
            proposedRow row: Int,
            proposedDropOperation operation: NSTableView.DropOperation
        ) -> NSDragOperation {
            guard let target = dropTarget(row: row, isOnItem: operation == .on) else { return [] }
            if target == tab?.url {
                tableView.setDropRow(-1, dropOperation: .on) // highlight the whole list
            }
            return FileDrop.dragOperation(for: ItemPasteboard.urls(from: info.draggingPasteboard), into: target)
        }

        func tableView(
            _ tableView: NSTableView,
            acceptDrop info: any NSDraggingInfo,
            row: Int,
            dropOperation: NSTableView.DropOperation
        ) -> Bool {
            guard let target = dropTarget(row: row, isOnItem: dropOperation == .on) else { return false }
            return FileDrop.perform(ItemPasteboard.urls(from: info.draggingPasteboard), into: target)
        }

        // MARK: Delegate

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            FileRowView()
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue) else { return nil }
            let item = items[row]
            let alpha: CGFloat = isCut(item) ? 0.5 : 1
            if column == .name {
                let cell = tableView.makeView(withIdentifier: NameCellView.identifier, owner: nil) as? NameCellView ?? NameCellView()
                cell.iconView.image = FileIcons.icon(for: item)
                // Hidden items (shown with "Hidden items" on) get a faded icon and gray name, like Explorer.
                cell.iconView.alphaValue = item.isHidden ? 0.45 : 1
                cell.label.textColor = item.isHidden ? Theme.tertiaryText : Theme.text
                cell.label.stringValue = item.title(showExtensions: presentation.showExtensions)
                cell.setEditing(false)
                cell.alphaValue = alpha
                return cell
            }
            let cell = tableView.makeView(withIdentifier: TextCellView.identifier, owner: nil) as? TextCellView ?? TextCellView()
            switch column {
            case .dateModified: cell.label.stringValue = FileFormat.date(item.dateModified)
            case .kind: cell.label.stringValue = item.localizedKind
            case .size: cell.label.stringValue = FileFormat.size(item.size)
            case .location: cell.label.stringValue = FileFormat.location(of: item.url)
            case .name: break
            }
            cell.label.alignment = column == .size ? .right : .left
            cell.label.lineBreakMode = column == .location ? .byTruncatingHead : .byTruncatingTail
            cell.alphaValue = alpha
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) { pushSelection() }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            tableColumn?.identifier.rawValue == Column.name.rawValue
                ? items[row].title(showExtensions: presentation.showExtensions)
                : nil
        }

        @objc func doubleClicked(_ sender: NSTableView) { open(row: sender.clickedRow) }
    }
}
