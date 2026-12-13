import SwiftUI

struct MenuBarPanel: View {
    @ObservedObject var index: LibraryIndex
    @ObservedObject var store: ShotStore
    @State var activity = InboxActivity()
    @State private var copied: String?
    var close: () -> Void
    var send: (Shot) -> Void

    func openStudio(_ show: @MainActor (StudioPage?) -> Void = { FoveoStudioWindow.show($0) }) {
        close()
        show(nil)
    }

    static func recent(_ items: [LibraryIndex.Item], stack: [Shot]) -> [LibraryIndex.Item] {
        // The index can still be scanning when a capture lands.
        var seen = Set<URL>()
        let pending = stack.filter { $0.isStill && $0.exists }.map {
            LibraryIndex.Item(url: $0.url, kind: .still, created: $0.created, folder: nil)
        }
        let newest = items.lazy.filter { $0.kind == .still }.prefix(4)
        return Array((newest + pending).sorted { $0.created > $1.created }
            .filter { seen.insert($0.url).inserted }.prefix(4))
    }

    private var inbox: some View {
        VStack(spacing: 8) {
            HStack {
                Button { close(); FoveoStudioWindow.show(.inbox) } label: {
                    Label("AI Inbox", systemImage: "tray").font(.headline)
                }.buttonStyle(.plain).help("Open AI Inbox")
                if activity.receiptsUnavailable && !activity.recent.isEmpty {
                    Text("Last known").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                ConnectPill(activity: activity, close: close)
            }
            VStack(spacing: 0) {
                if activity.recent.isEmpty {
                    Text(activity.receiptsUnavailable ? "Receipts unavailable. Retrying…" : "Send a capture to see when your AI reads it.")
                        .foregroundStyle(.secondary).frame(maxHeight: .infinity)
                }
                ForEach(activity.recent.prefix(3)) { batch in
                    HStack(spacing: 8) {
                        Text(batch.batchId).bold()
                        Text(batch.pinCount == 0 ? "Screenshot" : "\(batch.pinCount) pin\(batch.pinCount == 1 ? "" : "s")")
                            .foregroundStyle(.secondary)
                        Spacer()
                        let color = batch.status == .resolved ? Color.green : batch.status == .read ? FoveoTheme.cyan : .orange
                        Text(batch.label).font(.callout.weight(.medium)).lineLimit(1).foregroundStyle(color)
                            .padding(.horizontal, 9).frame(height: 22).background(color.opacity(0.12), in: Capsule())
                        if batch.status != .resolved {
                            Button {
                                Clipboard.write(string: batch.prompt)
                                copied = batch.id
                            } label: {
                                Image(systemName: copied == batch.id ? "checkmark" : "doc.on.doc").frame(width: 24, height: 26)
                            }.buttonStyle(.plain).accessibilityLabel("Copy Prompt").help("Copy Prompt")
                        } else { Color.clear.frame(width: 24, height: 26) }
                    }.frame(height: 34)
                }
                Spacer(minLength: 0)
            }.monospacedDigit().padding(.horizontal, 12).padding(.vertical, 5)
                .frame(maxWidth: .infinity).frame(height: 112).studioCard(fill: FoveoTheme.panel)
                .task(id: copied) {
                    guard copied != nil else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled { copied = nil }
                }
        }
    }

    var body: some View {
        let items = Self.recent(index.items, stack: store.shots + store.recent)
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                FoveoMark(size: 26)
                Text("Foveo").font(.title3.bold())
                Button { close(); WelcomeWindow.show() } label: { Image(systemName: "questionmark.circle") }
                    .buttonStyle(.plain).help("Setup Guide").accessibilityLabel("Setup Guide")
                Spacer()
                Text(activity.remote ? (activity.clients.isEmpty ? "Remote Machine" : activity.clients.joined(separator: ", ")) : "This Mac")
                    .lineLimit(1).foregroundStyle(.secondary)
            }
            CaptureTiles { key in
                close()
                DispatchQueue.main.async {
                    CaptureController.shared.capture(key)
                }
            }
            inbox
            VStack(alignment: .leading, spacing: 9) {
                Text("Recent Captures").font(.headline)
                if items.isEmpty {
                    Text("Your recent screenshots will appear here.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).frame(height: 64).studioCard()
                } else {
                    HStack(spacing: 8) {
                        ForEach(items) { item in
                            RecentCapture(item: item, close: close, send: send)
                        }
                    }
                }
            }
            Divider()
            HStack(spacing: 12) {
                Button { openStudio() } label: {
                    HStack(spacing: 4) { Text("Open Studio"); Keycap("⌘L") }
                }.keyboardShortcut("l")
                Spacer()
                Button { close(); SettingsWindowController.show() } label: {
                    HStack(spacing: 4) { Text("Settings"); Keycap("⌘,") }
                }.keyboardShortcut(",")
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .buttonStyle(.plain).font(.callout.weight(.medium))
        }
        .padding(18).frame(width: 428).studioChrome()
        .modifier(ObserveInbox(activity: activity, showBatches: true))
    }
}

private struct RecentCapture: View {
    let item: LibraryIndex.Item
    let close: () -> Void
    let send: (Shot) -> Void
    @State private var hover = false
    @State private var copied = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Button {
                close()
                LibraryActions.open(item)
            } label: {
                CaptureThumbnail(item: item, mode: .fill)
                    .frame(width: 92, height: 64).clipped().contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Annotate \(item.shortName)")
            if hover {
                HStack {
                    RoundIcon(symbol: copied ? "checkmark" : "doc.on.doc", help: "Copy") {
                        copied = LibraryActions.copy([item])
                    }
                    RoundIcon(symbol: "paperplane.fill", help: "Send to AI") {
                        send(Shot(url: item.url, created: item.created, loadPreview: false))
                    }
                }.padding(.bottom, 6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8)).studioCard(radius: 8, fill: FoveoTheme.card)
        .onHover { hover = $0; if !hover { copied = false } }
    }
}
