import SwiftUI

/// The menu bar popover: a raised Capture & Pin card, a quiet borderless row of other captures,
/// three recent captures, and a calm Hub line at the bottom.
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
        let pending = stack.filter { ($0.isStill || $0.isVideo) && $0.exists }.map {
            LibraryIndex.Item(url: $0.url, kind: $0.isVideo ? .video : .still, created: $0.created, folder: nil)
        }
        let newest = items.lazy.filter { $0.kind != .gif }.prefix(3)
        return Array((newest + pending).sorted { $0.created > $1.created }
            .filter { seen.insert($0.url).inserted }.prefix(3))
    }

    /// The bottom line: where pins go, opening Connections. An invitation when no agent is connected,
    /// never a warning. An open batch adds one quiet Copy for its prompt.
    private func hubLine(_ target: String?) -> some View {
        (Text("Hub active").fontWeight(.semibold).foregroundColor(FoveoTheme.ink)
         + Text(target.map { " · \($0)" } ?? "").foregroundColor(FoveoTheme.secondary))
            .lineLimit(1).fixedSize()
    }

    private var statusBar: some View {
        let open = activity.recent.first { $0.status != .resolved }
        return HStack(spacing: 6) {
            Button {
                close()
                SettingsWindowController.show(.connections)
            } label: {
                HStack(spacing: 9) {
                    if activity.ready {
                        LiveDot()
                        // Never truncated: the full agent names, else "2 agents", else just the Hub.
                        ViewThatFits(in: .horizontal) {
                            hubLine(activity.targetSummary)
                            hubLine(activity.shortTarget)
                            hubLine(nil)
                        }
                    } else {
                        Image(systemName: "powerplug").font(.system(size: 11))
                            .foregroundStyle(FoveoTheme.secondary)
                            .frame(width: 22, height: 22).background(MacChrome.fill2, in: RoundedRectangle(cornerRadius: 6))
                        (Text("Connect an agent").fontWeight(.semibold).foregroundColor(FoveoTheme.ink)
                         + Text(" to send pins").foregroundColor(FoveoTheme.secondary))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .font(.system(size: 12.5))
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settings → Connections · \(activity.title)")

            if let open {
                Button {
                    copyTask?.cancel()
                    copyTask = Self.copyAndScheduleClose(open, setCopied: { copied = $0 }, close: close)
                } label: {
                    HStack(spacing: 5) {
                        StatusDot(status: open.status, size: 9)
                        Text(copied == open.id ? "Copied" : "Copy \(open.batchId)").monospacedDigit()
                    }
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(FoveoTheme.secondary)
                    .padding(.horizontal, 7).frame(height: 22)
                    .background(MacChrome.fill2, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy")
                .help("\(open.label): copy the prompt for \(open.batchId)")
            }
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(FoveoTheme.secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 9)
        .onDisappear { copyTask?.cancel() }
    }

    var body: some View {
        let items = Self.recent(index.items, stack: store.shots + store.recent)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                FoveoMark(size: 18, tile: false)
                Text("Foveo").font(.system(size: 13, weight: .semibold))
                Spacer()
                ChromeIconButton(symbol: "gearshape", help: "Settings ⌘,", size: 26) {
                    close()
                    SettingsWindowController.show()
                }
                .keyboardShortcut(",")
            }
            .padding(.horizontal, 4).padding(.top, 2).padding(.bottom, 10)
            .background {
                // ⌘Q still quits while the popover is up; Quit itself lives in the right-click menu.
                Button("") { NSApp.terminate(nil) }.keyboardShortcut("q").opacity(0).allowsHitTesting(false)
            }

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

            Hairline()
            HStack {
                Text("Recent captures").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(FoveoTheme.secondary)
                Spacer()
                if !items.isEmpty {
                    Button("Show all") { openStudio() }
                        .buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary)
                }
            }
            .padding(.horizontal, 4).padding(.top, 9).padding(.bottom, 7)
            Group {
                if items.isEmpty {
                    Text("Your captures appear here.")
                        .font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                        .frame(maxWidth: .infinity).frame(height: 64)
                        .background(MacChrome.fill, in: RoundedRectangle(cornerRadius: 8))
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(0..<3, id: \.self) { slot in
                            if slot < items.count {
                                RecentCapture(item: items[slot], close: close, send: send)
                            } else {
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 2).padding(.bottom, 10)

            Hairline()
            statusBar
        }
        .padding(10).frame(width: 340)
        .background(MacChrome.glass)
        .foregroundStyle(FoveoTheme.ink, FoveoTheme.secondary, MacChrome.faint)
        .tint(FoveoTheme.accent)
        .modifier(ObserveInbox(activity: activity, showBatches: true))
    }
}

/// One recent capture: a crisp 16:10 thumbnail (pins show as coral dots at this size), its title and
/// "3 pins · 2 min". Hover offers Copy and Send.
private struct RecentCapture: View {
    let item: LibraryIndex.Item
    let close: () -> Void
    let send: (Shot) -> Void
    @State private var hover = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottom) {
                Button {
                    close()
                    LibraryActions.open(item)
                } label: {
                    Color.white.overlay(CaptureThumbnail(item: item, mode: .fill))
                        .aspectRatio(16 / 10, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(MacChrome.line2, lineWidth: 0.5))
                        .shadow(color: .black.opacity(hover ? 0.25 : 0.15), radius: hover ? 8 : 3, y: hover ? 4 : 1)
                        .offset(y: hover ? -2 : 0)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Annotate \(item.title)")
                if hover {
                    HStack(spacing: 6) {
                        RoundIcon(symbol: copied ? "checkmark" : "doc.on.doc", help: "Copy") {
                            copied = LibraryActions.copy([item])
                        }
                        RoundIcon(symbol: "paperplane.fill", help: "Send to agent") {
                            send(Shot(url: item.url, created: item.created, loadPreview: false))
                        }
                    }
                    .padding(.bottom, 6)
                }
            }
            Text(item.title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                .padding(.top, 6)
            Text(RelativeStamp.caption(pins: item.pinCount, date: item.created, suffix: false))
                .font(.system(size: 10.5)).foregroundStyle(FoveoTheme.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.2), value: hover)
        .onHover { hover = $0; if !hover { copied = false } }
    }
}
