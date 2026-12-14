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
    /// Give the newest recording or pinned capture at the top of Today a large card.
    var featured = false
    /// The batch each capture went out in, for its status.
    var batches: [URL: BatchSummary] = [:]
    /// Something happened worth a word in the header, e.g. "Copied 3 shots".
    let notify: (String) -> Void

    /// The capture worth featuring: the first of Today when it's a recording or carries pins, and Today
    /// has enough beside it to fill the rows.
    static func featuredItem(in groups: [CaptureGroups.Group]) -> LibraryIndex.Item? {
        guard let today = groups.first, today.title == "Today", today.items.count >= 3, let first = today.items.first,
              first.kind == .video || first.pinCount > 0 else { return nil }
        return first
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let grid = LibraryCollectionView()
        grid.collectionViewLayout = Self.layout(featuring: context.coordinator)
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
    static let spacing: CGFloat = 12
    static let inset: CGFloat = 16
    static let headerHeight: CGFloat = 36

    /// Where each card sits in a featured section: the first spans two columns and two rows, the rest fill
    /// the cells around it in reading order. Nil when there are too few columns to feature anything.
    static func featuredFrames(count: Int, columns: Int, tile: CGSize, spacing: CGFloat) -> [CGRect]? {
        guard columns >= 3, count >= 3 else { return nil }
        var frames = [CGRect(x: 0, y: 0, width: tile.width * 2 + spacing, height: tile.height * 2 + spacing)]
        var cell = 0
        while frames.count < count {
            let row = cell / columns, column = cell % columns
            cell += 1
            if row < 2 && column < 2 { continue }
            frames.append(CGRect(x: CGFloat(column) * (tile.width + spacing), y: CGFloat(row) * (tile.height + spacing),
                                 width: tile.width, height: tile.height))
        }
        return frames
    }

    private static func layout(featuring coordinator: Coordinator) -> NSCollectionViewLayout {
        NSCollectionViewCompositionalLayout { [weak coordinator] index, environment in
            let width = environment.container.effectiveContentSize.width - inset * 2
            let columns = max(1, Int((width + spacing) / (minimumTile + spacing)))
            let tileWidth = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
            let tileHeight = LibraryTile.height(width: tileWidth)
            let group: NSCollectionLayoutGroup
            if index == 0, let coordinator, coordinator.featuredURL != nil,
               let frames = featuredFrames(count: coordinator.count(in: 0), columns: columns,
                                           tile: CGSize(width: tileWidth, height: tileHeight), spacing: spacing) {
                let height = frames.map(\.maxY).max() ?? tileHeight
                group = NSCollectionLayoutGroup.custom(
                    layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height))) { _ in
                    frames.map { NSCollectionLayoutGroupCustomItem(frame: $0) }
                }
            } else {
                let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(tileWidth), heightDimension: .absolute(tileHeight)))
                group = NSCollectionLayoutGroup.horizontal(
                    layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(tileHeight)),
                    subitem: item, count: columns)
                group.interItemSpacing = .fixed(spacing)
            }
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = spacing
            section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: inset, bottom: 8, trailing: inset)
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
        private var batches: [URL: BatchSummary] = [:]
        /// The capture shown large at the top of Today, if any.
        private(set) var featuredURL: URL?

        func count(in section: Int) -> Int { groups.indices.contains(section) ? groups[section].items.count : 0 }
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
            let newFeatured = parent.featured ? LibraryGrid.featuredItem(in: newGroups)?.url : nil
            if !new.elementsEqual(items, by: { $0.url == $1.url }) || newGroups.map(\.title) != groups.map(\.title)
                || newGroups.map(\.items.count) != groups.map(\.items.count) || newFeatured != featuredURL {
                syncing = true
                items = new
                groups = newGroups
                featuredURL = newFeatured
                batches = parent.batches
                grid.collectionViewLayout?.invalidateLayout()
                grid.reloadData()
                syncing = false
            } else if new != items || parent.batches != batches {
                // Same shots, something about them changed (kept, leaving soon, a batch's status): refresh what's on screen.
                items = new
                groups = newGroups
                batches = parent.batches
                for indexPath in grid.indexPathsForVisibleItems() {
                    if let item = item(at: indexPath) { show(item, in: grid.item(at: indexPath) as? LibraryGridItem) }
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
            if let item = item(at: indexPath) { show(item, in: cell as? LibraryGridItem) }
            return cell
        }

        private func show(_ item: LibraryIndex.Item, in cell: LibraryGridItem?) {
            cell?.show(item, featured: item.url == featuredURL, batch: batches[item.url])
        }

        func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                            at indexPath: IndexPath) -> NSView {
            let header = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: GridSectionHeader.id, for: indexPath)
            let group = groups.indices.contains(indexPath.section) ? groups[indexPath.section] : nil
            (header as? GridSectionHeader)?.show(group?.title ?? "", count: group?.items.count ?? 0)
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
        // The card's own buttons (the hover bar over the shot, the star) handle their own clicks.
        let location = click.location(in: cell.view)
        let size = cell.view.bounds.size
        let fromTop = CGPoint(x: location.x, y: cell.view.isFlipped ? location.y : size.height - location.y)
        guard !LibraryTile.isControl(at: fromTop, in: size) else { return }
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

/// "TODAY · 3", "YESTERDAY · 5": a quiet label and a hairline above each group of cards.
struct GridSectionTitle: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            Text("\(title.uppercased()) · \(count)")
                .font(.system(size: 10.5, weight: .semibold)).tracking(0.6).monospacedDigit()
                .foregroundStyle(MacChrome.faint).lineLimit(1).fixedSize()
            Hairline()
        }
        .padding(.horizontal, 2)
    }
}

final class GridSectionHeader: NSView, NSCollectionViewElement {
    static let id = NSUserInterfaceItemIdentifier("GridSectionHeader")
    private var host: NSHostingView<AnyView>?

    func show(_ title: String, count: Int) {
        let label = AnyView(GridSectionTitle(title: title, count: count)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(.bottom, 9))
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
    private var featured = false
    private var batch: BatchSummary?

    override func loadView() { view = NSView() }

    override var isSelected: Bool {
        didSet { if let current { render(current) } }
    }

    func show(_ item: LibraryIndex.Item, featured: Bool = false, batch: BatchSummary? = nil) {
        current = item
        self.featured = featured
        self.batch = batch
        render(item)
    }

    private func render(_ item: LibraryIndex.Item) {
        let tile = LibraryTile(item: item, selected: isSelected, featured: featured, batch: batch)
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
