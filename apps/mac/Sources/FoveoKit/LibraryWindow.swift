import AppKit
import QuickLookThumbnailing
import SwiftUI

enum LibraryFilter: Hashable {
    case all, starred, folder(String)

    static let pills: [Self] = [.all, .starred]

    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }

    var pillTitle: String {
        switch self {
        case .all: "All"
        case .starred: "Starred"
        case .folder(let path): path
        }
    }

    var title: String {
        switch self {
        case .all: "Captures"
        case .starred: "Starred"
        case .folder(let path): path
        }
    }

    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"
        case .starred: "star"
        case .folder: "folder"
        }
    }

    func matches(_ item: LibraryIndex.Item, query: String) -> Bool {
        let included: Bool = switch self {
        case .all: true
        case .starred: item.kept
        case .folder(let path): item.folder == path || item.folder?.hasPrefix(path + "/") == true
        }
        return included && (query.isEmpty || [item.name, item.source, item.folder].contains {
            $0?.localizedStandardContains(query) == true
        })
    }
}

struct CapturesPane: View {
    @ObservedObject var index: LibraryIndex
    @Binding var selection: Set<URL>
    let filter: LibraryFilter
    @Binding var query: String
    let activity: InboxActivity
    let state: StudioState
    @State private var sending = false
    @State private var notice: String?
    @State private var noticeID = 0

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = index.items.filter { filter.matches($0, query: search) }
        let chosen = items.filter { selection.contains($0.url) }
        VStack(spacing: 0) {
            ChromeTopBar(subtitle: subtitle(count: items.count)) {
                ChromeSearchField(prompt: "Search captures", text: $query, focusRequest: state.searchFocusRequest)
                if !filter.isFolder { starredToggle }
                CaptureSplitButton(capture: FoveoStudioWindow.capture)
            }
            Hairline()
            if items.isEmpty {
                if index.isScanning {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filter == .all && search.isEmpty {
                    StudioEmpty(inbox: false, activity: activity, state: state)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    EmptyLibrary(filter: filter, searching: !search.isEmpty)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                LibraryGrid(items: items, selection: $selection, notify: show)
                    .background(MacChrome.window)
            }
            if !chosen.isEmpty {
                Hairline()
                ViewThatFits(in: .horizontal) {
                    actions(chosen, compact: false)
                    actions(chosen, compact: true)
                }
                .padding(.horizontal, 16).padding(.vertical, 10).background(MacChrome.sidebar)
            }
        }
        .frame(minWidth: 450, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .bottom) {
            if let notice {
                Text(notice).font(.system(size: 12.5, weight: .medium)).padding(.horizontal, 14).padding(.vertical, 9)
                    .background(MacChrome.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(MacChrome.line2, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
                    .padding(.bottom, 62).allowsHitTesting(false)
            }
        }
        .onChange(of: filter) { selection = [] }
        .onChange(of: query) { selection = [] }
        .onChange(of: index.items) { selection.formIntersection(items.map(\.url)) }
    }

    private func actions(_ chosen: [LibraryIndex.Item], compact: Bool) -> some View {
        let starred = chosen.allSatisfy(\.kept)
        return HStack(spacing: 8) {
            Button {
                LibraryActions.star(chosen, keep: !starred, index: index)
            } label: { Image(systemName: starred ? "star.fill" : "star") }
                .help(starred ? "Remove star" : "Star and keep").accessibilityLabel(starred ? "Unstar" : "Star")
            if !compact { Text("\(chosen.count) selected").foregroundStyle(.secondary).monospacedDigit() }
            Spacer(minLength: 4)
            Button {
                LibraryActions.addToStack(chosen)
                show("Added to stack")
            } label: { Label("Add to Stack", systemImage: "square.stack") }
                .help("Put back on the floating stack")
            let files = chosen.contains { $0.kind != .still }
            Button { show(LibraryActions.copy(chosen) ? "Copied" : "Couldn’t prepare images") } label: {
                Label(files ? "Copy File" : "Copy", systemImage: "doc.on.doc")
            }.help(files ? "Copy the file to paste into a chat or Finder" : "Copy")
            if chosen.count == 1, let first = chosen.first {
                Button { LibraryActions.open(first) } label: {
                    Label(LibraryActions.openTitle(first.kind), systemImage: LibraryActions.openSymbol(first.kind))
                }.help(LibraryActions.openHelp(first.kind))
            }
            if files {
                Button { LibraryActions.reveal(chosen) } label: {
                    Label("Reveal", systemImage: "folder")
                }.help("Show in Finder")
            }
            if LibraryActions.canSend(chosen) {
                SendToAI(shots: chosen.reversed().map { Shot(url: $0.url, created: $0.created, loadPreview: false) },
                         placement: .library, showing: $sending)
            } else {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                    .help("GIFs can’t be sent yet. Copy the file, or capture a still to send it to your agent.")
            }
        }
        .buttonStyle(StudioButton(small: true))
        .labelStyle(LibraryActionLabel(compact: compact))
    }

    private func subtitle(count: Int) -> String {
        switch filter {
        case .all: "Captures · \(index.items.count)"
        case .starred: "Starred · \(count)"
        case .folder(let path): "\(path) · \(count)"
        }
    }

    /// A quiet star that filters to starred captures; coral only while it is filtering.
    private var starredToggle: some View {
        let on = filter == .starred
        return Button { state.navigate(.captures(on ? .all : .starred)) } label: {
            Image(systemName: on ? "star.fill" : "star").font(.system(size: 13))
                .foregroundStyle(on ? FoveoTheme.accent : FoveoTheme.secondary)
                .frame(width: 28, height: 28)
                .background(on ? MacChrome.coralTint : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(QuietButton())
        .help(on ? "Show all captures" : "Show starred captures")
        .accessibilityLabel("Starred")
        .accessibilityAddTraits(on ? .isSelected : [])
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
        case .folder: "Choose Captures to see your whole library."
        }
    }
}

extension LibraryIndex.Item {
    /// "Screenshot 15.49.57" for macOS-style names (the date is on the line below); other names as they are.
    var shortName: String {
        guard let range = name.range(of: #"\d{4}-\d{2}-\d{2} at "#, options: .regularExpression) else { return name }
        return name.replacingCharacters(in: range, with: "")
    }

    /// What a card calls it: the window it was taken in, else the app, else the short file name.
    var title: String {
        if let source {
            let parts = source.components(separatedBy: " · ")
            if let window = parts.dropFirst().joined(separator: " · ").nilIfBlank { return window }
            if let app = parts.first?.nilIfBlank { return app }
        }
        return shortName
    }

    /// Clean-up will clear it within the next couple of days.
    func isLeavingSoon(now: Date = Date()) -> Bool {
        guard let plan = cleanup else { return false }
        return plan.date <= now.addingTimeInterval(Double(Cleanup.soonDays) * 86_400)
    }
}

extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// One capture card: a crisp rounded 16:10 shot, its title, and "3 pins · 2 min ago". Hover swaps the
/// caption for Pin, Send and Star.
struct LibraryTile: View {
    /// Room under the picture for the title and one line of detail.
    static let actionHeight: CGFloat = 42
    static let captionHeight: CGFloat = actionHeight + 9

    let item: LibraryIndex.Item
    let selected: Bool
    @State private var hovered = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ZStack(alignment: .topTrailing) {
                Color.white
                CaptureThumbnail(item: item, mode: .fill)
                if item.kind != .still {
                    Label(item.kind == .video ? "Video" : "GIF", systemImage: item.kind == .video ? "play.fill" : "sparkles")
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(.black.opacity(0.6)))
                        .foregroundStyle(.white)
                        .padding(8)
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9)
                .strokeBorder(selected ? FoveoTheme.accent : MacChrome.line2, lineWidth: selected ? 2 : 0.5))
            .shadow(color: .black.opacity(hovered ? 0.3 : 0.15), radius: hovered ? 13 : 4, y: hovered ? 7 : 1.5)
            .offset(y: hovered ? -3 : 0)
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: hovered)
            Group {
                if hovered || sending || voiceOver {
                    actions
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                        HStack(spacing: 5) {
                            if let plan = item.cleanup, item.isLeavingSoon() {
                                Label("Goes \(Cleanup.when(plan.date)) · \(plan.reason == .used ? "used" : "never used")",
                                      systemImage: "hourglass")
                                    .help("Cleanup clears this loose inbox shot soon")
                            } else {
                                if item.kept { Image(systemName: "star.fill").foregroundStyle(FoveoTheme.accent).help("Starred") }
                                if item.sent { Image(systemName: "paperplane").help("Sent to your agent") }
                                Text(RelativeStamp.caption(pins: item.pinCount, date: item.created))
                                if let folder = item.folder { Text("· \(folder)") }
                            }
                        }
                        .font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary).lineLimit(1)
                        .help(item.created.formatted(date: .abbreviated, time: .shortened))
                    }
                }
            }
            .frame(height: Self.actionHeight, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .help(item.name)
        .onChange(of: item.url) { sending = false; hovered = false }
    }

    private var actions: some View {
        HStack(spacing: 5) {
            Button { LibraryActions.open(item) } label: {
                Label(item.kind == .still ? "Pin" : "Open", systemImage: item.kind == .still ? "mappin.and.ellipse" : "play")
            }.buttonStyle(StudioButton(small: true))
            if item.kind == .still {
                SendToAI(shots: [Shot(url: item.url, created: item.created, loadPreview: false)],
                         placement: .tile, showing: $sending)
            }
            Spacer(minLength: 0)
            Button {
                LibraryActions.star([item], keep: !item.kept, index: .shared)
            } label: {
                Image(systemName: item.kept ? "star.fill" : "star")
                    .foregroundStyle(item.kept ? FoveoTheme.accent : FoveoTheme.secondary)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }.buttonStyle(QuietButton()).help(item.kept ? "Unstar" : "Star").accessibilityLabel(item.kept ? "Unstar" : "Star")
        }
        .padding(.top, 2)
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
        let shot = Shot(url: item.url, created: item.created)
        if item.kind == .gif { Actions.edit(shot) }
        else { FoveoStudioWindow.edit(shot) }
    }

    static func openTitle(_ kind: LibraryIndex.Item.Kind) -> String {
        switch kind {
        case .still: "Annotate"
        case .video: "Review"
        case .gif: "Open"
        }
    }

    static func openSymbol(_ kind: LibraryIndex.Item.Kind) -> String {
        switch kind {
        case .still: "pencil.tip"
        case .video: "film.stack"
        case .gif: "play.rectangle"
        }
    }

    static func openHelp(_ kind: LibraryIndex.Item.Kind) -> String {
        switch kind {
        case .still: "Pin and annotate"
        case .video: "Pick keyframes, pin moments and redact"
        case .gif: "Open in its default app"
        }
    }

    /// Stills and recordings go to an agent (a recording as its keyframes). GIFs get Copy File and Reveal.
    static func canSend(_ items: [LibraryIndex.Item]) -> Bool {
        !items.isEmpty && items.allSatisfy { $0.kind != .gif }
    }

    static func reveal(_ items: [LibraryIndex.Item]) {
        guard Outside.allows("finder") else { return }
        NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url))
    }

    static func star(_ items: [LibraryIndex.Item], keep: Bool, index: LibraryIndex) {
        for item in items {
            Usage.setKeep(item.url, keep)
            ShotStore.shared.fileChanged(item.url)
        }
        index.scheduleRescan()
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
            menu.addItem(ClosureMenuItem(title: one.kind == .video ? "Review & Pin" : "Open") { LibraryActions.open(one) })
            if one.kind == .video {
                let shot = Shot(url: one.url, created: one.created, loadPreview: false)
                menu.addItem(ClosureMenuItem(title: "Open in Default App") { Actions.openInDefaultApp(shot) })
                menu.addItem(ClosureMenuItem(title: "Reveal in Finder") { Actions.reveal(shot) })
            }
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
