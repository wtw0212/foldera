import AppKit
import SwiftUI

/// Icon, List, Tiles and Content layouts, backed by `NSCollectionView`.
struct FileGridView: NSViewRepresentable {
    @Environment(\.locale) private var locale
    let content: FileViewContent
    let mode: ViewMode

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let layout = FileGridLayout()
        layout.mode = mode
        let grid = FileCollectionView()
        grid.collectionViewLayout = layout
        grid.dataSource = coordinator
        grid.delegate = coordinator
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [Theme.content]
        grid.register(FileGridItem.self, forItemWithIdentifier: FileGridItem.identifier)
        grid.onDoubleClick = { [weak coordinator] indexPath in coordinator?.open(row: indexPath.item) }
        return coordinator.makeScrollView(for: grid)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(content, mode: mode, locale: locale)
    }

    // MARK: - Coordinator

    final class Coordinator: FileViewCoordinator<FileCollectionView>, NSCollectionViewDataSource, NSCollectionViewDelegate {
        // MARK: Data source

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            items.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let view = collectionView.makeItem(withIdentifier: FileGridItem.identifier, for: indexPath)
            guard let gridItem = view as? FileGridItem else { return view }
            let item = items[indexPath.item]
            let mode = presentation.mode
            gridItem.representedURL = item.url
            gridItem.cell.configure(item: item, mode: mode, showExtensions: presentation.showExtensions, dimmed: isCut(item))
            let scale = collectionView.window?.backingScaleFactor ?? 2
            if mode.showsThumbnails, let visible = collectionView.enclosingScrollView?.contentSize {
                Thumbnails.shared.makeRoom(for: visible, scale: scale)
            }
            let thumbnail = mode.showsThumbnails ? Thumbnails.shared.cached(for: item, size: mode.iconSize, scale: scale) : nil
            gridItem.cell.iconView.image = thumbnail ?? FileIcons.icon(for: item)
            if mode.showsThumbnails, thumbnail == nil {
                gridItem.thumbnailTask = Task { [weak gridItem] in
                    guard let image = await Thumbnails.shared.load(for: item, size: mode.iconSize, scale: scale),
                          let gridItem, gridItem.representedURL == item.url else { return }
                    gridItem.cell.iconView.image = image
                }
            }
            return gridItem
        }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
            ItemPasteboard.writer(for: items[indexPath.item].url)
        }

        // MARK: Selection

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { pushSelection() }
        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { pushSelection() }

        // MARK: Drop

        func collectionView(
            _ collectionView: NSCollectionView,
            validateDrop draggingInfo: any NSDraggingInfo,
            proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
            dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>
        ) -> NSDragOperation {
            guard let target = dropTarget(row: proposedIndexPath.pointee.item, isOnItem: dropOperation.pointee == .on) else { return [] }
            if target == tab?.url { dropOperation.pointee = .before }
            return FileDrop.dragOperation(for: ItemPasteboard.urls(from: draggingInfo.draggingPasteboard), into: target)
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            acceptDrop draggingInfo: any NSDraggingInfo,
            indexPath: IndexPath,
            dropOperation: NSCollectionView.DropOperation
        ) -> Bool {
            guard let target = dropTarget(row: indexPath.item, isOnItem: dropOperation == .on) else { return false }
            return FileDrop.perform(ItemPasteboard.urls(from: draggingInfo.draggingPasteboard), into: target)
        }
    }
}
