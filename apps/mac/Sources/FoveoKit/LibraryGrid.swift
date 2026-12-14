import AppKit
import SwiftUI

/// Captures grouped by when they were taken: Today, Yesterday, Earlier this week, Earlier.
enum CaptureGroups {
    struct Group: Equatable {
        let title: String
        var items: [LibraryIndex.Item]
    }

    static func title(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let startOfToday = calendar.startOfDay(for: now)
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: startOfToday), date >= weekAgo { return "Earlier this week" }
        return "Earlier"
    }

    /// Newest first, in at most four groups, each keeping the items' order.
    static func make(_ items: [LibraryIndex.Item], now: Date = Date(), calendar: Calendar = .current) -> [Group] {
        var groups: [Group] = []
        for item in items {
            let title = title(for: item.created, now: now, calendar: calendar)
            if let index = groups.firstIndex(where: { $0.title == title }) { groups[index].items.append(item) }
            else { groups.append(Group(title: title, items: [item])) }
        }
        let order = ["Today", "Yesterday", "Earlier this week", "Earlier"]
        return groups.sorted { order.firstIndex(of: $0.title)! < order.firstIndex(of: $1.title)! }
    }
}

/// Click to edit, ⌘/⇧ click to select, ⌘C to copy, or drag out the selection.
struct LibraryGrid: NSViewRepresentable {
    let items: [LibraryIndex.Item]
    @Binding var selection: Set<URL>
    /// Something happened worth a word in the header, e.g. "Copied 3 shots".
    let notify: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let grid = LibraryCollectionView()
        grid.collectionViewLayout = Self.layout()
        let click = NSClickGestureRecognizer(target: grid, action: #selector(LibraryCollectionView.openTile(_:)))
        click.delaysPrimaryMouseButtonEvents = false
        grid.addGestureRecognizer(click)
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [.clear]
        grid.register(LibraryGridItem.self, forItemWithIdentifier: LibraryGridItem.id)
        grid.register(GridSectionHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                      withIdentifier: GridSectionHeader.id)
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

    /// As many 16:10 cards to a row as fit, like the prototype's minmax(200px, 1fr).
    static let minimumTile: CGFloat = 200
    static let spacing: CGFloat = 18
    static let inset: CGFloat = 22
    static let headerHeight: CGFloat = 40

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
            section.interGroupSpacing = spacing
            section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: inset, bottom: 0, trailing: inset)
            let header = NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(headerHeight)),
                elementKind: NSCollectionView.elementKindSectionHeader, alignment: .top)
            section.boundarySupplementaryItems = [header]
            return section
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        var parent: LibraryGrid
        private weak var grid: LibraryCollectionView?
        private var items: [LibraryIndex.Item] = []
        private var groups: [CaptureGroups.Group] = []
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

        func item(at path: IndexPath) -> LibraryIndex.Item? {
            guard groups.indices.contains(path.section), groups[path.section].items.indices.contains(path.item) else { return nil }
            return groups[path.section].items[path.item]
        }

        private func paths(for urls: Set<URL>) -> Set<IndexPath> {
            var paths = Set<IndexPath>()
            for (section, group) in groups.enumerated() {
                for (index, item) in group.items.enumerated() where urls.contains(item.url) {
                    paths.insert(IndexPath(item: index, section: section))
                }
            }
            return paths
        }

        func update(items new: [LibraryIndex.Item], selection: Set<URL>) {
            guard let grid else { return }
            let newGroups = CaptureGroups.make(new)
            if !new.elementsEqual(items, by: { $0.url == $1.url }) || newGroups.map(\.title) != groups.map(\.title)
                || newGroups.map(\.items.count) != groups.map(\.items.count) {
                syncing = true
                items = new
                groups = newGroups
                grid.reloadData()
                syncing = false
            } else if new != items {
                // Same shots, something about them changed (kept, leaving soon): refresh what's on screen.
                items = new
                groups = newGroups
                for indexPath in grid.indexPathsForVisibleItems() {
                    if let item = item(at: indexPath) { (grid.item(at: indexPath) as? LibraryGridItem)?.show(item) }
                }
            }
            let wanted = paths(for: selection)
            if grid.selectionIndexPaths != wanted {
                syncing = true
                grid.selectionIndexPaths = wanted
                syncing = false
            }
        }

        var selectedItems: [LibraryIndex.Item] {
            (grid?.selectionIndexPaths ?? []).sorted().compactMap { item(at: $0) }
        }

        /// The grid's selection changed, by a click, a key or code: tell SwiftUI.
        func selectionChanged() {
            guard !syncing, let grid else { return }
            let urls = Set(grid.selectionIndexPaths.compactMap { item(at: $0)?.url })
            if urls != parent.selection { parent.selection = urls }
        }

        // Data source

        func numberOfSections(in collectionView: NSCollectionView) -> Int { groups.count }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            groups.indices.contains(section) ? groups[section].items.count : 0
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let cell = collectionView.makeItem(withIdentifier: LibraryGridItem.id, for: indexPath)
            if let item = item(at: indexPath) { (cell as? LibraryGridItem)?.show(item) }
            return cell
        }

        func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                            at indexPath: IndexPath) -> NSView {
            let header = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: GridSectionHeader.id, for: indexPath)
            (header as? GridSectionHeader)?.show(groups.indices.contains(indexPath.section) ? groups[indexPath.section].title : "")
            return header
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
            guard let url = item(at: indexPath)?.url, let writer = LibraryDrag.writer(for: url) else {
                parent.notify("Couldn't prepare image")
                return nil
            }
            return writer
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
            dragged = indexPaths.compactMap { item(at: $0)?.url }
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

/// Preserve Finder-style selection and dragging alongside single-click editing.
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
    }

    @objc func openTile(_ click: NSClickGestureRecognizer) {
        guard click.state == .ended, NSEvent.modifierFlags.isDisjoint(with: [.command, .shift, .control]),
              let path = indexPathForItem(at: click.location(in: self)),
              let cell = item(at: path) as? LibraryGridItem, let current = cell.current else { return }
        // Buttons in the bottom row handle their own clicks.
        let y = click.location(in: cell.view).y
        let fromBottom = cell.view.isFlipped ? cell.view.bounds.height - y : y
        guard fromBottom > LibraryTile.actionHeight else { return }
        coordinator?.open(current)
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

// MARK: - Section headers

/// "Today", "Yesterday", "Earlier this week": a quiet label above each group of cards.
final class GridSectionHeader: NSView, NSCollectionViewElement {
    static let id = NSUserInterfaceItemIdentifier("GridSectionHeader")
    private var host: NSHostingView<AnyView>?

    func show(_ title: String) {
        let label = AnyView(SectionLabel(title)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(.bottom, 10))
        if let host {
            host.rootView = label
        } else {
            let host = NSHostingView(rootView: label)
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: leadingAnchor), host.trailingAnchor.constraint(equalTo: trailingAnchor),
                host.topAnchor.constraint(equalTo: topAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            self.host = host
        }
    }
}

// MARK: - One tile

final class LibraryGridItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("LibraryGridItem")
    private var host: NSHostingView<LibraryTile>?
    private(set) var current: LibraryIndex.Item?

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
