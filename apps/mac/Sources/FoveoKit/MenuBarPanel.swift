import SwiftUI

/// The menu bar popover: a confident Capture & Pin, a quiet row of other captures, recent
/// captures as thumbnails, and a calm Hub line at the bottom.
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

    /// The bottom line: an invitation when no agent is connected, never a warning.
    private var statusBar: some View {
        let open = activity.recent.first { $0.status != .resolved }
        return HStack(spacing: 8) {
            Button {
                close()
                if open == nil && !activity.ready {
                    SettingsWindowController.show(.connections)
                } else {
                    FoveoStudioWindow.show(.inbox)
                }
            } label: {
                HStack(spacing: 7) {
                    if let open {
                        StatusDot(status: open.status, size: 10)
                        Text("\(open.batchId) \(open.label)")
                            .font(.callout.weight(.medium)).monospacedDigit()
                            .foregroundStyle(FoveoTheme.ink).lineLimit(1)
                        Text("· \(activity.location)")
                            .font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    } else if activity.ready {
                        Circle().fill(FoveoTheme.accent).frame(width: 6, height: 6)
                        Text(activity.hubStatus)
                            .font(.callout).foregroundStyle(FoveoTheme.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    } else {
                        Text(activity.hubStatus)
                            .font(.callout.weight(.medium)).foregroundStyle(FoveoTheme.ink)
                        Image(systemName: "arrow.right").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(FoveoTheme.accent)
                    }
                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open == nil && !activity.ready ? "Settings → Connections" : "Open Inbox")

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
                .accessibilityLabel("Copy")
                .help("Copy the prompt for \(open.batchId)")
            }
        }
        .padding(.horizontal, 4)
        .onDisappear { copyTask?.cancel() }
    }

    var body: some View {
        let items = Self.recent(index.items, stack: store.shots + store.recent)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                FoveoMark(size: 20)
                Text("Foveo").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { close(); SettingsWindowController.show() } label: {
                    Image(systemName: "gearshape").frame(width: 26, height: 26)
                }
                .buttonStyle(QuietButton()).keyboardShortcut(",").help("Settings ⌘,").accessibilityLabel("Settings")
                Button { NSApp.terminate(nil) } label: {
                    Image(systemName: "power").frame(width: 26, height: 26)
                }
                .buttonStyle(QuietButton()).keyboardShortcut("q").help("Quit Foveo ⌘Q").accessibilityLabel("Quit Foveo")
            }
            .foregroundStyle(FoveoTheme.secondary)

            CaptureTiles(capture: { key in
                close()
                DispatchQueue.main.async {
                    CaptureController.shared.capture(key)
                }
            }, openFoveo: { openStudio() })
            .background {
                // ⌘L still opens Foveo while the popover is up.
                Button("") { openStudio() }.keyboardShortcut("l").opacity(0).allowsHitTesting(false)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Recent captures").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
                    Spacer()
                    if !items.isEmpty {
                        Button("Show all") { openStudio() }
                            .buttonStyle(.plain).font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(FoveoTheme.accent)
                    }
                }
                if items.isEmpty {
                    Text("Your captures appear here.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).frame(height: 58)
                        .background(FoveoTheme.panel, in: RoundedRectangle(cornerRadius: 10))
                } else {
                    HStack(spacing: 8) {
                        ForEach(items) { item in
                            RecentCapture(item: item, close: close, send: send)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }

            Hairline()
            statusBar
        }
        .padding(14).frame(width: 372).studioChrome(FoveoTheme.card)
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
                    .frame(width: 80, height: 58).clipped().contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Annotate \(item.shortName)")
            if hover {
                HStack {
                    RoundIcon(symbol: copied ? "checkmark" : "doc.on.doc", help: "Copy") {
                        copied = LibraryActions.copy([item])
                    }
                    RoundIcon(symbol: "paperplane.fill", help: "Send to agent") {
                        send(Shot(url: item.url, created: item.created, loadPreview: false))
                    }
                }.padding(.bottom, 6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 9)).studioCard(radius: 9, fill: FoveoTheme.card)
        .onHover { hover = $0; if !hover { copied = false } }
    }
}
