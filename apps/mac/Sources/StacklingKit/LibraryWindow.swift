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
        window.title = "Stackling"
        window.minSize = NSSize(width: 720, height: 460)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("StacklingLibrary")
        super.init(window: window)
        window.delegate = self
        let host = NSHostingView(rootView: LibraryView())
        host.sizingOptions = []
        window.contentView = host
        if window.frame.origin == .zero { window.center() }
    }

    required init?(coder: NSCoder) { fatalError() }
}

struct LibraryView: View {
    @ObservedObject private var index = LibraryIndex.shared
    @State private var selection: Set<URL>
    @State private var notice: String?
    @State private var noticeID = 0

    /// `selection` starts with shots already chosen, for an off-screen render of the actions.
    init(selection: Set<URL> = []) {
        _selection = State(initialValue: selection)
    }

    /// Newest first, including shots already filed into folders.
    private var shown: [LibraryIndex.Item] { index.items }

    private var selectedItems: [LibraryIndex.Item] { index.items.filter { selection.contains($0.url) } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Recent").font(.headline)
            Text("Newest first").font(.callout).foregroundStyle(.secondary)
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .id(noticeID)
            }
            Spacer()
            if selectedItems.isEmpty {
                ActionPill(symbol: "folder", title: "Show in Finder", help: "Open the library folder") {
                    guard Outside.allows("finder") else { return }
                    NSWorkspace.shared.open(Library.root)
                }
            } else {
                ActionPill(symbol: "doc.on.doc", title: "Copy", help: "Copy the selected shots") {
                    show(LibraryActions.copy(selectedItems) ? "Copied" : "Couldn't prepare images")
                }
                ActionPill(symbol: "square.stack", title: "Put Back", help: "Put the selected shots back on the stack") {
                    LibraryActions.addToStack(selectedItems)
                    show("Put back on the stack")
                }
                ActionPill(symbol: "arrow.up.forward.app", title: "Open", help: "Open the selected shot") {
                    if let item = selectedItems.first, selectedItems.count == 1 {
                        LibraryActions.open(item)
                    }
                }
                .disabled(selectedItems.count != 1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        if index.items.isEmpty && !index.isScanning {
            EmptyLibrary()
        } else {
            LibraryGrid(items: shown, selection: $selection, notify: show)
        }
    }

    private func show(_ message: String) {
        noticeID += 1
        let id = noticeID
        notice = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { if noticeID == id { notice = nil } }
    }
}

private struct EmptyLibrary: View {
    var body: some View {
        VStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84)
            Text("Your shots will live here").font(.title2.weight(.semibold))
            Text("Take a screenshot and it waits on the stack. It stays in this tray, newest first, including shots already in folders.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 440)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(30)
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
    @State private var thumbnail: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(selected ? 0.12 : 0.06))
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fit).padding(6)
                }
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
                        .help("Marked keep before. Cleanup still skips it")
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3))

            Text(item.shortName).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                .help(item.name)
            HStack(spacing: 4) {
                if let plan = item.cleanup, item.isLeavingSoon() {
                    Label("Goes \(Cleanup.when(plan.date)) · \(plan.reason == .used ? "used" : "never used")", systemImage: "hourglass")
                        .foregroundStyle(.orange)
                        .help("Cleanup clears this loose inbox shot soon")
                } else {
                    if let folder = item.folder { Label(folder, systemImage: "folder").lineLimit(1) }
                    Text(item.created, format: .dateTime.day().month().hour().minute())
                }
            }
            .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .task(id: item.url) {
            if let url = Export.url(for: item.url) { thumbnail = await Thumbnails.image(for: url) }
        }
    }
}


/// Small thumbnails for the library grid, made on this Mac and kept in memory.
@MainActor
enum Thumbnails {
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 800
        return cache
    }()
    private static let size = CGSize(width: 260, height: 170)

    static func image(for url: URL) async -> NSImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: 2, representationTypes: .thumbnail)
        guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage else { return nil }
        cache.setObject(image, forKey: url as NSURL)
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
