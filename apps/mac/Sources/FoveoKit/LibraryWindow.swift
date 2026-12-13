import AppKit
import QuickLookThumbnailing
import SwiftUI

/// A recent tray of every shot under the library root, newest first, including shots already in folders.
@MainActor
final class LibraryWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: LibraryWindowController?
    static let size = NSSize(width: 1040, height: 700)

    static func show() {
        guard Outside.allows("library-window") else { return }
        let controller = shared ?? LibraryWindowController()
        shared = controller
        LibraryIndex.shared.start()
        NSApp.activate()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        Log.library.info("library.open items=\(LibraryIndex.shared.items.count)")
        ActivityLog.record(.libraryOpen, ["items": LibraryIndex.shared.items.count])
    }

    private init() {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Foveo"
        window.minSize = NSSize(width: 720, height: 460)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("FoveoLibrary")
        super.init(window: window)
        window.delegate = self
        let host = NSHostingView(rootView: LibraryView())
        host.sizingOptions = []
        window.contentView = host
        if window.frame.origin == .zero { window.center() }
    }

    required init?(coder: NSCoder) { fatalError() }
}

enum LibraryFilter: Hashable {
    case all, annotated, starred, sent, folder(String)

    static let sections: [Self] = [.all, .annotated, .starred, .sent]

    var title: String {
        switch self {
        case .all: "All Captures"
        case .annotated: "Annotated"
        case .starred: "Starred"
        case .sent: "Sent to AI"
        case .folder(let path): path
        }
    }

    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"
        case .annotated: "pencil.tip"
        case .starred: "star"
        case .sent: "paperplane"
        case .folder: "folder"
        }
    }

    func matches(_ item: LibraryIndex.Item, query: String) -> Bool {
        let included: Bool = switch self {
        case .all: true
        case .annotated: item.annotated
        case .starred: item.kept
        case .sent: item.sent
        case .folder(let path): item.folder == path || item.folder?.hasPrefix(path + "/") == true
        }
        return included && (query.isEmpty || [item.name, item.source, item.folder].contains {
            $0?.localizedStandardContains(query) == true
        })
    }
}

struct LibraryView: View {
    @ObservedObject var index: LibraryIndex
    @State private var selection: Set<URL>
    @State private var filter = LibraryFilter.all
    @State private var query = ""
    @State private var sending = false
    @State private var notice: String?
    @State private var noticeID = 0

    init(index: LibraryIndex? = nil, selection: Set<URL> = []) {
        self.index = index ?? .shared
        _selection = State(initialValue: selection)
    }

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = index.items.filter { filter.matches($0, query: search) }
        let chosen = items.filter { selection.contains($0.url) }
        HSplitView {
            VStack(spacing: 0) {
                SidebarHeader(title: "Library")
                List(selection: $filter) {
                    ForEach(LibraryFilter.sections, id: \.self) { section in
                        Label(section.title, systemImage: section.symbol).tag(section).padding(.vertical, 4)
                    }
                    let folders = Set(index.items.compactMap(\.folder)).sorted()
                    if !folders.isEmpty {
                        Section("Folders") {
                            ForEach(folders, id: \.self) { folder in
                                Label(folder, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                                    .tag(LibraryFilter.folder(folder)).padding(.vertical, 3)
                            }
                        }
                    }
                }.listStyle(.sidebar).scrollContentBackground(.hidden)
                Button {
                    guard Outside.allows("finder") else { return }
                    NSWorkspace.shared.open(Library.root)
                } label: { Label("Show in Finder", systemImage: "folder") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).padding(18)
            }
            .frame(minWidth: 174, idealWidth: 196, maxWidth: 220).background(Color.primary.opacity(0.035))
            VStack(spacing: 0) {
                HStack {
                    Text(filter.title).font(.title2.bold()).lineLimit(1)
                    Text("\(items.count)").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search captures", text: $query).textFieldStyle(.plain)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel("Clear search")
                        }
                    }.padding(8).frame(maxWidth: 240).studioCard(radius: 9)
                }.padding(.horizontal, 18).padding(.vertical, 14)
                Divider()
                if items.isEmpty {
                    if index.isScanning {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        EmptyLibrary(filter: filter, searching: !search.isEmpty)
                    }
                } else {
                    LibraryGrid(items: items, selection: $selection, notify: show)
                }
                if !chosen.isEmpty {
                    Divider()
                    ViewThatFits(in: .horizontal) {
                        actions(chosen, compact: false)
                        actions(chosen, compact: true)
                    }
                    .padding(12).background(.bar)
                }
            }
            .frame(minWidth: 450, maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let notice {
                    StatusPill(title: notice).background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 62).allowsHitTesting(false)
                }
            }
        }
        .tint(FoveoTheme.ink)
        .onChange(of: filter) { selection = [] }
        .onChange(of: query) { selection = [] }
        .onChange(of: index.items) { selection.formIntersection(items.map(\.url)) }
    }

    private func actions(_ chosen: [LibraryIndex.Item], compact: Bool) -> some View {
        let starred = chosen.allSatisfy(\.kept)
        return HStack(spacing: 8) {
            Button {
                for item in chosen {
                    Usage.setKeep(item.url, !starred)
                    ShotStore.shared.fileChanged(item.url)
                }
                index.scheduleRescan()
            } label: { Image(systemName: starred ? "star.fill" : "star") }
                .help(starred ? "Remove star" : "Star and keep").accessibilityLabel(starred ? "Unstar" : "Star")
            if !compact { Text("\(chosen.count) selected").foregroundStyle(.secondary).monospacedDigit() }
            Spacer(minLength: 4)
            Button {
                LibraryActions.addToStack(chosen)
                show("Put back on the stack")
            } label: { Label("Put Back on Stack", systemImage: "square.stack") }
                .help("Put Back on Stack")
            Button { show(LibraryActions.copy(chosen) ? "Copied" : "Couldn’t prepare images") } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }.help("Copy")
            Button { if let first = chosen.first { LibraryActions.open(first) } } label: {
                Label(chosen.first?.kind == .still ? "Annotate" : "Open", systemImage: "pencil.tip")
            }.disabled(chosen.count != 1).help("Open selection")
            SendToAI(shots: chosen.reversed().map { Shot(url: $0.url, created: $0.created, loadPreview: false) },
                     placement: .library, showing: $sending)
                .disabled(chosen.contains { $0.kind != .still })
        }
        .buttonStyle(StudioButton(small: true))
        .labelStyle(LibraryActionLabel(compact: compact))
    }

    private func show(_ message: String) {
        noticeID += 1
        let id = noticeID
        notice = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { if noticeID == id { notice = nil } }
    }
}

private struct LibraryActionLabel: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
            if !compact { configuration.title }
        }
    }
}

private struct EmptyLibrary: View {
    let filter: LibraryFilter
    let searching: Bool

    var body: some View {
        ContentUnavailableView {
            Label(searching ? "No matching captures" : filter == .all ? "Your captures will appear here" : "No captures here yet",
                  systemImage: searching ? "magnifyingglass" : filter.symbol)
        } description: {
            Text(searching ? "Try a file name, app or folder." : hint)
        }
    }

    private var hint: String {
        switch filter {
        case .all: "Press ⇧⌘4 to capture an area."
        case .starred: "Select a capture and click the star to keep it."
        case .annotated: "Open a screenshot to add a pin or draw on it."
        case .sent: "Screenshots you send to AI will appear here."
        case .folder: "Choose All Captures to see your whole library."
        }
    }
}

extension LibraryIndex.Item {
    /// "Screenshot 15.49.57" for macOS-style names (the date is on the line below); other names as they are.
    var shortName: String {
        guard let range = name.range(of: #"\d{4}-\d{2}-\d{2} at "#, options: .regularExpression) else { return name }
        return name.replacingCharacters(in: range, with: "")
    }

    /// Clean-up will clear it within the next couple of days.
    func isLeavingSoon(now: Date = Date()) -> Bool {
        guard let plan = cleanup else { return false }
        return plan.date <= now.addingTimeInterval(Double(Cleanup.soonDays) * 86_400)
    }
}

struct LibraryTile: View {
    /// Room under the picture for the name and one line of detail.
    static let captionHeight: CGFloat = 42

    let item: LibraryIndex.Item
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(selected ? 0.12 : 0.06))
                CaptureThumbnail(item: item, mode: .fit).padding(6)
                if item.kind != .still {
                    Label(item.kind == .video ? "Video" : "GIF", systemImage: item.kind == .video ? "play.fill" : "sparkles")
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(.black.opacity(0.6)))
                        .foregroundStyle(.white)
                        .padding(8)
                }
            }
            .overlay(alignment: .topLeading) {
                if item.kept {
                    Image(systemName: "star.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(.yellow)
                        .padding(5).background(Circle().fill(.black.opacity(0.55))).padding(7)
                        .help("Starred captures are kept")
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? FoveoTheme.cyan : .clear, lineWidth: 3))

            Text(item.shortName).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                .help(item.name)
            HStack(spacing: 4) {
                if let plan = item.cleanup, item.isLeavingSoon() {
                    Label("Goes \(Cleanup.when(plan.date)) · \(plan.reason == .used ? "used" : "never used")", systemImage: "hourglass")
                        .foregroundStyle(.orange)
                        .help("Cleanup clears this loose inbox shot soon")
                } else {
                    if item.annotated { Image(systemName: "pencil.tip") }
                    if item.sent { Image(systemName: "paperplane") }
                    if let folder = item.folder { Label(folder, systemImage: "folder").lineLimit(1) }
                    Text(item.created, format: .dateTime.day().month().hour().minute())
                }
            }
            .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
    }
}

struct CaptureThumbnail: View {
    let item: LibraryIndex.Item
    let mode: ContentMode
    @State private var thumbnail: NSImage?

    var body: some View {
        Color.clear.overlay {
            if let thumbnail {
                Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: mode)
            }
        }
        .task(id: item) {
            thumbnail = nil
            guard let url = Export.url(for: item.url) else { return }
            let image = await Thumbnails.image(for: url)
            if !Task.isCancelled { thumbnail = image }
        }
    }
}


/// Small thumbnails for the library grid, made on this Mac and kept in memory.
@MainActor
enum Thumbnails {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 800
        return cache
    }()
    private static let size = CGSize(width: 260, height: 170)

    static func image(for url: URL) async -> NSImage? {
        let key = "\(url.path):\(url.modificationDate?.timeIntervalSinceReferenceDate ?? 0)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: 2, representationTypes: .thumbnail)
        guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

@MainActor
enum LibraryActions {
    static func open(_ item: LibraryIndex.Item) {
        Log.library.info("library.item-open kind=\(item.kind.rawValue, privacy: .public)")
        ActivityLog.record(.libraryOpenItem, ["kind": item.kind.rawValue])
        Actions.edit(Shot(url: item.url, created: item.created))
    }

    static func addToStack(_ items: [LibraryIndex.Item]) {
        var added = 0
        for item in items.reversed() where ShotStore.shared.add(item.url, created: item.created) {
            added += 1
        }
        Log.actions.info("library.add-to-stack count=\(added)")
        ActivityLog.record(.libraryAddToStack, ["count": added])
    }

    @discardableResult
    static func copy(_ items: [LibraryIndex.Item]) -> Bool {
        if items.count == 1, let item = items.first {
            guard Clipboard.write(shot: Shot(url: item.url, created: item.created)) else { return false }
        } else {
            guard let exported = Export.urls(for: items.map(\.url)) else { return false }
            Clipboard.write(files: exported)
        }
        items.forEach { Usage.used($0.url, how: "library-copy") }
        Log.actions.info("library.copy count=\(items.count)")
        ActivityLog.record(.libraryCopy, ["count": items.count])
        return true
    }
}

@MainActor
enum LibraryMenu {
    static func make(for items: [LibraryIndex.Item], notify: @escaping (String) -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let noun = items.count == 1 ? "" : " \(items.count) Shots"
        if let one = items.count == 1 ? items.first : nil {
            menu.addItem(ClosureMenuItem(title: "Open") { LibraryActions.open(one) })
        }
        menu.addItem(ClosureMenuItem(title: "Copy\(noun)") {
            notify(LibraryActions.copy(items) ? (items.count == 1 ? "Copied" : "Copied \(items.count) shots") : "Couldn't prepare images")
        })
        menu.addItem(ClosureMenuItem(title: "Put\(noun) Back on Stack") {
            LibraryActions.addToStack(items)
            notify("Put back on the stack")
        })
        return menu
    }
}
