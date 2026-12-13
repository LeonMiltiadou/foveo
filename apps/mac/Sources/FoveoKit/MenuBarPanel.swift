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
        VStack(spacing: 7) {
            HStack {
                Button { close(); FoveoStudioWindow.show(.inbox) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "tray").font(.callout)
                        Text("AI Inbox").font(.callout.weight(.semibold))
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                }.buttonStyle(.plain).help("Open AI Inbox")
                Spacer()
                if activity.receiptsUnavailable && !activity.recent.isEmpty {
                    Text("Last known").font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 0) {
                if activity.recent.isEmpty {
                    Text(activity.receiptsUnavailable ? "Receipts unavailable. Retrying…" : "Sent captures appear here with read receipts.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).frame(height: 44)
                } else {
                    let rows = Array(activity.recent.prefix(3))
                    ForEach(rows) { batch in
                        if batch.id != rows.first?.id { Hairline() }
                        HStack(spacing: 8) {
                            Text(batch.batchId).fontWeight(.medium).frame(minWidth: 28, alignment: .leading)
                            Text(batch.pinCount == 0 ? "Screenshot" : "\(batch.pinCount) pin\(batch.pinCount == 1 ? "" : "s")")
                                .font(.callout).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            StatusLabel(title: batch.label, color: batch.statusColor)
                            if batch.status != .resolved {
                                Button {
                                    Clipboard.write(string: batch.prompt)
                                    copied = batch.id
                                } label: {
                                    Image(systemName: copied == batch.id ? "checkmark" : "doc.on.doc")
                                        .font(.caption).frame(width: 24, height: 24)
                                }.buttonStyle(QuietButton()).accessibilityLabel("Copy Prompt").help("Copy Prompt")
                            }
                        }.frame(height: 36)
                    }
                }
            }.monospacedDigit().padding(.horizontal, 12).padding(.vertical, 2)
                .frame(maxWidth: .infinity).studioCard(fill: FoveoTheme.panel)
                .task(id: copied) {
                    guard copied != nil else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled { copied = nil }
                }
        }
    }

    var body: some View {
        let items = Self.recent(index.items, stack: store.shots + store.recent)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                FoveoMark(size: 24)
                Text("Foveo").font(.system(size: 15, weight: .semibold))
                Spacer(minLength: 8)
                ConnectionButton(activity: activity, close: close)
            }
            CaptureTiles { key in
                close()
                DispatchQueue.main.async {
                    CaptureController.shared.capture(key)
                }
            }
            inbox
            VStack(alignment: .leading, spacing: 7) {
                Text("Recent Captures").font(.callout.weight(.semibold))
                if items.isEmpty {
                    Text("Your recent captures will appear here.").font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).frame(height: 54).studioCard(fill: FoveoTheme.panel)
                } else {
                    HStack(spacing: 8) {
                        ForEach(items) { item in
                            RecentCapture(item: item, close: close, send: send)
                        }
                    }
                }
            }
            Hairline()
            HStack(spacing: 6) {
                Button { openStudio() } label: {
                    HStack(spacing: 5) { Text("Open Studio"); Keycap("⌘L") }
                        .padding(.horizontal, 8).frame(height: 28)
                }.keyboardShortcut("l")
                Spacer()
                Button { close(); SettingsWindowController.show() } label: {
                    HStack(spacing: 5) { Text("Settings"); Keycap("⌘,") }
                        .padding(.horizontal, 8).frame(height: 28)
                }.keyboardShortcut(",")
                Spacer()
                Button { NSApp.terminate(nil) } label: {
                    Text("Quit").padding(.horizontal, 8).frame(height: 28)
                }.keyboardShortcut("q")
            }
            .buttonStyle(QuietButton()).font(.callout.weight(.medium))
        }
        .padding(16).frame(width: 380).studioChrome(FoveoTheme.card)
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
                    .frame(width: 81, height: 54).clipped().contentShape(Rectangle())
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
