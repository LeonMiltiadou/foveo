import AppKit
import SwiftUI

/// The recent tray's grid: clicks select, Return opens, ⌘C copies, and dragging out takes the selection.
struct LibraryGrid: NSViewRepresentable {
    let items: [LibraryIndex.Item]
    @Binding var selection: Set<URL>
    /// Something happened worth a word in the header, e.g. "Copied 3 shots".
    let notify: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let grid = LibraryCollectionView()
        grid.collectionViewLayout = Self.layout()
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [.clear]
        grid.register(LibraryGridItem.self, forItemWithIdentifier: LibraryGridItem.id)
        grid.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        grid.setDraggingSourceOperationMask([.copy], forLocal: false)
        context.coordinator.attach(grid)

        let scroll = NSScrollView()
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.update(items: items, selection: selection)
    }

    /// Tiles between ~180 and ~260 points wide, as many to a row as fit.
    static let minimumTile: CGFloat = 190
    static let spacing: CGFloat = 16
    static let inset: CGFloat = 18

    private static func layout() -> NSCollectionViewLayout {
        NSCollectionViewCompositionalLayout { _, environment in
            let width = environment.container.effectiveContentSize.width - inset * 2
            let columns = max(1, Int((width + spacing) / (minimumTile + spacing)))
            let tileWidth = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
            let tileHeight = tileWidth * 10 / 16 + LibraryTile.captionHeight
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(tileWidth), heightDimension: .absolute(tileHeight)))
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(tileHeight)),
                subitem: item, count: columns)
            group.interItemSpacing = .fixed(spacing)
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = spacing + 2
            section.contentInsets = NSDirectionalEdgeInsets(top: inset, leading: inset, bottom: inset, trailing: inset)
            return section
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        var parent: LibraryGrid
        private weak var grid: LibraryCollectionView?
        private var items: [LibraryIndex.Item] = []
        private var dragged: [URL] = []
        /// Set while pushing SwiftUI's selection into the grid, so the grid's echo isn't sent back.
        private var syncing = false

        init(_ parent: LibraryGrid) { self.parent = parent }

        func attach(_ grid: LibraryCollectionView) {
            self.grid = grid
            grid.dataSource = self
            grid.delegate = self
            grid.coordinator = self
        }

        func update(items new: [LibraryIndex.Item], selection: Set<URL>) {
            guard let grid else { return }
            if !new.elementsEqual(items, by: { $0.url == $1.url }) {
                syncing = true
                items = new
                grid.reloadData()
                syncing = false
            } else if new != items {
                // Same shots, something about them changed (kept, leaving soon): refresh what's on screen.
                items = new
                for indexPath in grid.indexPathsForVisibleItems() {
                    (grid.item(at: indexPath) as? LibraryGridItem)?.show(items[indexPath.item])
                }
            }
            let wanted = Set(items.indices.filter { selection.contains(items[$0].url) }.map { IndexPath(item: $0, section: 0) })
            if grid.selectionIndexPaths != wanted {
                syncing = true
                grid.selectionIndexPaths = wanted
                syncing = false
            }
        }

        var selectedItems: [LibraryIndex.Item] {
            (grid?.selectionIndexPaths ?? []).sorted().compactMap { items.indices.contains($0.item) ? items[$0.item] : nil }
        }

        /// The grid's selection changed, by a click, a key or code: tell SwiftUI.
        func selectionChanged() {
            guard !syncing, let grid else { return }
            let urls = Set(grid.selectionIndexPaths.compactMap { items.indices.contains($0.item) ? items[$0.item].url : nil })
            if urls != parent.selection { parent.selection = urls }
        }

        // Data source

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let cell = collectionView.makeItem(withIdentifier: LibraryGridItem.id, for: indexPath)
            (cell as? LibraryGridItem)?.show(items[indexPath.item])
            return cell
        }

        // Selection

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }
        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }

        // Dragging out: every selected shot goes, and each counts as used.

        func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
            LibraryDrag.begin()
            return true
        }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
            guard let writer = LibraryDrag.writer(for: items[indexPath.item].url) else {
                parent.notify("Couldn't prepare image")
                return nil
            }
            return writer
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
            dragged = indexPaths.map { items[$0.item].url }
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
            // Any finished drag counts as a use. A shot already in a folder is never cleared.
            if !operation.isEmpty { dragged.forEach { Usage.used($0, how: "library-drag") } }
            Log.library.info("library.drag count=\(self.dragged.count) operation=\(operation.rawValue)")
            if !operation.isEmpty { ActivityLog.record(.libraryDrag, ["count": dragged.count]) }
            dragged = []
        }

        // Actions the grid's keys and menu call

        func open(_ item: LibraryIndex.Item) { LibraryActions.open(item) }

        func openSelection() {
            guard let first = selectedItems.first else { return }
            open(first)
        }

        func copySelection() {
            let chosen = selectedItems
            guard !chosen.isEmpty else { return }
            parent.notify(LibraryActions.copy(chosen) ? "Copied \(chosen.count == 1 ? "1 shot" : "\(chosen.count) shots")" : "Couldn't prepare images")
        }

        func menu(for chosen: [LibraryIndex.Item]) -> NSMenu {
            LibraryMenu.make(for: chosen, notify: { [weak self] in self?.parent.notify($0) })
        }
    }
}

// MARK: - The collection view

/// Adds the keys, double-click and right-click the recent tray's grid needs.
final class LibraryCollectionView: NSCollectionView {
    weak var coordinator: LibraryGrid.Coordinator?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let onTile = indexPathForItem(at: point) != nil
        // A plain click on the gaps between tiles clears the selection, as in Finder. (Dragging from there
        // still draws a selection box: that's handled by super.)
        if !onTile, event.modifierFlags.isDisjoint(with: [.command, .shift]), !selectionIndexPaths.isEmpty {
            deselectAll(nil)
            coordinator?.selectionChanged()
        }
        super.mouseDown(with: event)
        if event.clickCount == 2, onTile { coordinator?.openSelection() }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case KeyCode.returnKey, KeyCode.enter: coordinator?.openSelection()
        case KeyCode.escape:
            deselectAll(nil)
            coordinator?.selectionChanged()
        default:
            super.keyDown(with: event)
        }
    }

    @objc func copy(_ sender: Any?) { coordinator?.copySelection() }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let indexPath = indexPathForItem(at: point) else { return nil }
        // Right-clicking outside the selection works on just that shot, as in Finder.
        if !selectionIndexPaths.contains(indexPath) {
            selectionIndexPaths = [indexPath]
            coordinator?.selectionChanged()
        }
        guard let coordinator else { return nil }
        return coordinator.menu(for: coordinator.selectedItems)
    }

}

// MARK: - One tile

final class LibraryGridItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("LibraryGridItem")
    private var host: NSHostingView<LibraryTile>?
    private var current: LibraryIndex.Item?

    override func loadView() { view = NSView() }

    override var isSelected: Bool {
        didSet { if let current { render(current) } }
    }

    func show(_ item: LibraryIndex.Item) {
        current = item
        render(item)
    }

    private func render(_ item: LibraryIndex.Item) {
        let tile = LibraryTile(item: item, selected: isSelected)
        if let host {
            host.rootView = tile
        } else {
            let host = NSHostingView(rootView: tile)
            host.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: view.leadingAnchor), host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                host.topAnchor.constraint(equalTo: view.topAnchor), host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            self.host = host
        }
    }
}
