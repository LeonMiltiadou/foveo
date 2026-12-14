import SwiftUI

struct MenuBarPanel: View {
    static let copyCloseDelay: Duration = .milliseconds(450)

    @ObservedObject var index: LibraryIndex
    @ObservedObject var store: ShotStore
    @State var activity = InboxActivity()
    @State private var copied: String?
    @State private var copyTask: Task<Void, Never>?
    var close: () -> Void
    var send: (Shot) -> Void

    @discardableResult
    static func copyAndScheduleClose(
        _ open: BatchSummary,
        to pasteboard: NSPasteboard? = nil,
        delay: Duration = copyCloseDelay,
        setCopied: @escaping @MainActor (String?) -> Void,
        close: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        Clipboard.write(string: open.prompt, to: pasteboard)
        setCopied(open.id)
        return Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            setCopied(nil)
            close()
        }
    }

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

    private var statusBar: some View {
        let open = activity.recent.first { $0.status != .resolved }
        return HStack(spacing: 8) {
            Button {
                close()
                if open == nil && !activity.ready {
                    FoveoStudioWindow.show(.settings, section: .connections)
                } else {
                    FoveoStudioWindow.show(.inbox)
                }
            } label: {
                HStack(spacing: 7) {
                    if let open {
                        Circle().fill(open.statusColor).frame(width: 6, height: 6)
                        Text("\(open.batchId) \(open.label)")
                            .font(.callout.weight(.medium)).monospacedDigit()
                            .foregroundStyle(FoveoTheme.ink).lineLimit(1)
                        Text("· \(activity.location)")
                            .font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    } else {
                        Circle().fill(activity.ready ? FoveoTheme.ready : FoveoTheme.queued).frame(width: 6, height: 6)
                        Text(activity.ready ? "Ready · \(activity.location)" : "Connect AI")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(FoveoTheme.ink)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if open == nil {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open AI Inbox")

            if let open {
                Button {
                    copyTask?.cancel()
                    copyTask = Self.copyAndScheduleClose(
                        open,
                        setCopied: { copied = $0 },
                        close: close
                    )
                } label: {
                    Text(copied == open.id ? "Copied" : "Copy")
                }
                .buttonStyle(StudioButton(small: true))
                .accessibilityLabel("Copy Prompt")
                .help("Copy prompt for \(open.batchId)")
            }
        }
        .padding(.leading, 11).padding(.trailing, open == nil ? 11 : 6)
        .frame(height: 38)
        .studioCard(radius: 9, fill: FoveoTheme.panel)
        .onDisappear { copyTask?.cancel() }
    }

    var body: some View {
        let items = Self.recent(index.items, stack: store.shots + store.recent)
        VStack(alignment: .leading, spacing: 10) {
            CaptureTiles { key in
                close()
                DispatchQueue.main.async {
                    CaptureController.shared.capture(key)
                }
            }

            if items.isEmpty {
                Text("Recent captures appear here.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).frame(height: 52)
                    .studioCard(radius: 9, fill: FoveoTheme.panel)
            } else {
                HStack(spacing: 8) {
                    ForEach(items) { item in
                        RecentCapture(item: item, close: close, send: send)
                    }
                }
            }

            statusBar

            Hairline()

            HStack(spacing: 4) {
                Button { openStudio() } label: {
                    HStack(spacing: 5) { Text("Studio"); Keycap("⌘L") }
                        .padding(.horizontal, 8).frame(height: 26)
                }.keyboardShortcut("l")
                Spacer()
                Button { close(); SettingsWindowController.show() } label: {
                    HStack(spacing: 5) { Text("Settings"); Keycap("⌘,") }
                        .padding(.horizontal, 8).frame(height: 26)
                }.keyboardShortcut(",")
                Spacer()
                Button { NSApp.terminate(nil) } label: {
                    Text("Quit").padding(.horizontal, 8).frame(height: 26)
                }.keyboardShortcut("q")
            }
            .buttonStyle(QuietButton()).font(.callout.weight(.medium))
        }
        .padding(14).frame(width: 380).studioChrome(FoveoTheme.card)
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
                    .frame(width: 82, height: 54).clipped().contentShape(Rectangle())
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
