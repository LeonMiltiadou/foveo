import SwiftUI

/// The menu bar popover: the mark and Hub status, Capture & Pin as a coral hero beside Record, Area, Window and
/// Full Screen, a strip of recent captures, what your agents are reading, and Open Studio and Settings.
struct MenuBarPanel: View {
    static let copyCloseDelay: Duration = .milliseconds(450)
    static let width: CGFloat = 340
    static let recentCount = 4

    @ObservedObject var index: LibraryIndex
    @ObservedObject var store: ShotStore
    @State var activity = InboxActivity()
    var handsSession: HandsSession? = nil
    var handsActions: HandsSessionControlActions? = nil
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
        let newest = items.lazy.filter { $0.kind != .gif }.prefix(recentCount)
        // The stack orders a shot it holds, but the index keeps its pins and redactions.
        let indexed = Dictionary(items.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        return Array((newest + pending).sorted { $0.created > $1.created }
            .filter { seen.insert($0.url).inserted }.prefix(recentCount))
            .map { indexed[$0.url] ?? $0 }
    }

    /// The live line above the footer: the agent reading a batch while the Hub is up, else how many are open,
    /// else caught up on the recent batches. Nothing before the first batch.
    enum AgentLine: Equatable {
        case reading(agent: String, title: String, open: Int)
        case open(Int)
        case caughtUp
    }

    @MainActor static func agentLine(_ activity: InboxActivity, items: [LibraryIndex.Item]) -> AgentLine? {
        guard !activity.recent.isEmpty else { return nil }
        // A read receipt outlives the connection: only a live Hub says an agent is reading now.
        if activity.online, let reading = activity.recent.first(where: { $0.status == .read }) {
            let title = StudioInbox.title(for: reading, captures: activity.captures(for: reading, in: items))
            return .reading(agent: StudioInbox.agent(for: reading) ?? "Your agent", title: title, open: activity.openCount)
        }
        return activity.openCount > 0 ? .open(activity.openCount) : .caughtUp
    }

    private func openInbox() {
        close()
        FoveoStudioWindow.show(.inbox)
    }

    private func capture(_ key: HotKeys.Key) {
        close()
        DispatchQueue.main.async { CaptureController.shared.capture(key) }
    }

    private var header: some View {
        let hub = HubStatus(activity)
        return HStack(spacing: 8) {
            FoveoMark(size: 24).shadow(color: .black.opacity(0.22), radius: 2, y: 1.5)
            Text("Foveo").font(.system(size: 14, weight: .semibold))
            Button {
                close()
                FoveoStudioWindow.showSettings(.connections)
            } label: {
                HStack(spacing: 6) {
                    switch hub.state {
                    case .active: LiveDot(size: 6)
                    case .offline: Circle().strokeBorder(MacChrome.faint, lineWidth: 1.2).frame(width: 7, height: 7)
                    case .setup: Image(systemName: "powerplug").font(.system(size: 9.5))
                    }
                    Text(hub.pill).lineLimit(1)
                }
                .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(FoveoTheme.secondary)
                .padding(.horizontal, 8).frame(height: 21)
                .background(MacChrome.fill2, in: Capsule())
                .overlay(Capsule().strokeBorder(MacChrome.line, lineWidth: 0.5))
                .fixedSize()
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Settings → Connections · \(activity.title)")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
        .background {
            // ⌘Q still quits while the popover is up; Quit itself lives in the right-click menu.
            Button("") { NSApp.terminate(nil) }.keyboardShortcut("q").opacity(0).allowsHitTesting(false)
        }
    }

    private var hero: some View {
        HStack(spacing: 6) {
            Button { capture(.pin) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .top) {
                        Image(systemName: "viewfinder").font(.system(size: 14, weight: .semibold))
                            .frame(width: 26, height: 26).background(.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 7))
                        Spacer(minLength: 0)
                        CoralKeys(keys: HotKeys.Key.pin.label, boxed: true)
                    }
                    .padding(.bottom, 4)
                    Text(HotKeys.Key.pin.title).font(.system(size: 13, weight: .bold))
                    Text("Select, pin, send to your agent").font(.system(size: 10.5)).opacity(0.85)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .buttonStyle(HeroCapture())
            .help("Capture & Pin \(HotKeys.Key.pin.label)")
            .accessibilityLabel("Capture & Pin")
            .layoutPriority(1)

            Button {
                close()
                SystemScreenshotToolbar.open()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Image(systemName: "record.circle").font(.system(size: 14, weight: .medium))
                        .foregroundStyle(FoveoTheme.accent)
                        .frame(width: 26, height: 26).background(FoveoTheme.accentSoft, in: RoundedRectangle(cornerRadius: 7))
                        .padding(.bottom, 4)
                    Text("Record").font(.system(size: 13, weight: .semibold)).foregroundStyle(FoveoTheme.ink)
                    Text("Screen or window").font(.system(size: 10.5)).foregroundStyle(MacChrome.faint)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .buttonStyle(RaisedButton(radius: 11))
            .frame(width: 118)
            .help("Record your screen or a window")
            .accessibilityLabel("Record Screen")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var trio: some View {
        HStack(spacing: 6) {
            ForEach([HotKeys.Key.four, .eight, .nine], id: \.self) { key in
                TrioTile(title: key == .nine ? "Full Screen" : key.title, symbol: key.symbol, shortcut: key.label) {
                    capture(key)
                }
            }
        }
    }

    @ViewBuilder
    private func agentBar(_ line: AgentLine) -> some View {
        let open = activity.recent.first { $0.status != .resolved }
        HStack(spacing: 8) {
            switch line {
            case .reading(let agent, let title, _):
                BlinkDot(color: FoveoTheme.accent, size: 6)
                (Text(agent).fontWeight(.semibold) + Text(" is reading \(title)")).lineLimit(1).truncationMode(.tail)
            case .open(let count):
                Circle().fill(FoveoTheme.accent).frame(width: 6, height: 6)
                (Text("\(count) open").fontWeight(.semibold) + Text(" in your AI Inbox")).lineLimit(1)
            case .caughtUp:
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(FoveoTheme.ready)
                Text("All caught up on recent batches.").lineLimit(1)
            }
            Spacer(minLength: 4)
            if let open {
                Button {
                    copyTask?.cancel()
                    copyTask = Self.copyAndScheduleClose(open, setCopied: { copied = $0 }, close: close)
                } label: {
                    Image(systemName: copied == open.id ? "checkmark" : "doc.on.doc").font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MacChrome.coralText).frame(width: 22, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy")
                .help("\(open.label): copy the prompt for \(open.batchId)")
            }
            if case .reading(_, _, let count) = line {
                Button("\(count) open", action: openInbox).buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MacChrome.coralText).fixedSize()
            } else if case .open = line {
                Button("Open", action: openInbox).buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MacChrome.coralText).fixedSize()
            }
        }
        .font(.system(size: 11.5))
        .padding(.horizontal, 9).frame(height: 32)
        .background(line == .caughtUp ? FoveoTheme.readySoft : FoveoTheme.accentSoft, in: RoundedRectangle(cornerRadius: 9))
        .onDisappear { copyTask?.cancel() }
    }

    private var connectBar: some View {
        Button {
            close()
            FoveoStudioWindow.showSettings(.connections)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "powerplug").font(.system(size: 11)).foregroundStyle(FoveoTheme.secondary)
                (Text("Connect an agent").fontWeight(.semibold).foregroundColor(FoveoTheme.ink)
                 + Text(" to send pins").foregroundColor(FoveoTheme.secondary)).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(MacChrome.faint)
            }
            .font(.system(size: 11.5))
            .padding(.horizontal, 9).frame(height: 32)
            .background(MacChrome.fill, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Settings → Connections · \(activity.title)")
    }

    private var footer: some View {
        HStack(spacing: 6) {
            FooterButton(title: "Open Studio", symbol: "arrow.up.right.square", keys: "⌘L") { openStudio() }
                .keyboardShortcut("l")
            FooterButton(title: "Settings", symbol: "slider.horizontal.3", keys: "⌘,") {
                close()
                FoveoStudioWindow.showSettings()
            }
            .keyboardShortcut(",")
        }
    }

    var body: some View {
        let items = Self.recent(index.items, stack: store.shots + store.recent)
        VStack(alignment: .leading, spacing: 8) {
            header
            HandsSessionBanner(
                snapshot: (handsSession ?? HandsService.shared.session).snapshot,
                compact: true,
                actions: handsActions ?? .live,
                onResume: close
            )
            hero
            trio
            HStack {
                Text("RECENT").font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(MacChrome.faint)
                Spacer()
                if !items.isEmpty {
                    Button("Show all") { openStudio() }
                        .buttonStyle(.plain).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MacChrome.coralText)
                }
            }
            .padding(.horizontal, 2).padding(.top, 2)
            if items.isEmpty {
                Text("Your captures appear here.")
                    .font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                    .frame(maxWidth: .infinity).frame(height: 52)
                    .background(MacChrome.fill, in: RoundedRectangle(cornerRadius: 8))
            } else {
                HStack(alignment: .top, spacing: 6) {
                    ForEach(0..<Self.recentCount, id: \.self) { slot in
                        if slot < items.count {
                            RecentCapture(item: items[slot], close: close, send: send)
                        } else {
                            Color.clear.frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            if !activity.ready && activity.recent.isEmpty {
                connectBar
            } else if let line = Self.agentLine(activity, items: index.items) {
                agentBar(line)
            }
            Hairline().padding(.top, 2)
            footer
        }
        .padding(10).frame(width: Self.width)
        .background(MacChrome.glass)
        .foregroundStyle(FoveoTheme.ink, FoveoTheme.secondary, MacChrome.faint)
        .tint(FoveoTheme.accent)
        .modifier(ObserveInbox(activity: activity, showBatches: true))
    }
}

/// The menu bar's coral hero card.
private struct HeroCapture: ButtonStyle {
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11)
        configuration.label
            .foregroundStyle(.white)
            .background(shape.fill(MacChrome.coralCardGradient).shadow(color: FoveoTheme.accent.opacity(0.5), radius: 9, y: 6))
            .overlay(alignment: .top) { Color.white.opacity(0.3).frame(height: 1).padding(.horizontal, 8) }
            .overlay(shape.strokeBorder(MacChrome.coralEdge, lineWidth: 0.5))
            .brightness(configuration.isPressed ? -0.05 : hover ? 0.04 : 0)
            .scaleEffect(configuration.isPressed ? 0.99 : 1)
            .contentShape(shape)
            .onHover { hover = $0 }
            .animation(.easeOut(duration: FoveoThemeTokens.Motion.hoverMs / 1000), value: hover)
    }
}

/// Area, Window or Full Screen with its shortcut under it.
private struct TrioTile: View {
    let title: String
    let symbol: String
    let shortcut: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 14))
                    .foregroundStyle(hover ? FoveoTheme.accent : FoveoTheme.secondary).frame(height: 17)
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(FoveoTheme.ink).lineLimit(1)
                Text(shortcut).font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(FoveoTheme.secondary)
                    .padding(.horizontal, 4).frame(height: 15)
                    .background(MacChrome.kbd, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(MacChrome.line2, lineWidth: 0.5))
            }
            .frame(maxWidth: .infinity).padding(.top, 8).padding(.bottom, 7)
            .background(hover ? MacChrome.fill2 : MacChrome.fill, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(MacChrome.line, lineWidth: 0.5))
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: FoveoThemeTokens.Motion.hoverMs / 1000), value: hover)
        .help("\(title) \(shortcut)")
        .accessibilityLabel(title)
    }
}

/// Open Studio or Settings, with its shortcut on the right.
private struct FooterButton: View {
    let title: String
    let symbol: String
    let keys: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(FoveoTheme.ink).lineLimit(1)
                Spacer(minLength: 4)
                Keycap(keys)
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(hover ? MacChrome.fill2 : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(title)
    }
}

/// One recent capture: a crisp 16:10 thumbnail with its recording length, redaction and pin count on it,
/// its title and "2 min". Hover offers Copy and Send.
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
                        .overlay(alignment: .topTrailing) {
                            if item.pinCount > 0 { PinCountBadge(count: item.pinCount, small: true).padding(3) }
                        }
                        .overlay(alignment: .topLeading) {
                            if item.redactionCount > 0 && item.kind != .video { RedactionBadge(size: 15).padding(3) }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if item.kind == .video && !hover { VideoPill(item: item, small: true).padding(3) }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.black.opacity(0.25), lineWidth: 0.5))
                        .background(RoundedRectangle(cornerRadius: 6).fill(MacChrome.raised)
                            .shadow(color: .black.opacity(hover ? 0.3 : 0.18), radius: hover ? 7 : 4, y: hover ? 4 : 2))
                        .offset(y: hover ? -1.5 : 0)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("\(item.kind == .video ? "Review" : "Annotate") \(item.title)")
                if hover {
                    HStack(spacing: 4) {
                        RoundIcon(symbol: copied ? "checkmark" : "doc.on.doc", help: "Copy") {
                            copied = LibraryActions.copy([item])
                        }
                        RoundIcon(symbol: "paperplane.fill", help: "Send to agent") {
                            send(Shot(url: item.url, created: item.created, loadPreview: false))
                        }
                    }
                    .scaleEffect(0.85)
                    .padding(.bottom, 2)
                }
            }
            Text(item.title).font(.system(size: 10.5, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                .padding(.top, 5)
            Text(RelativeStamp.text(for: item.created, suffix: false))
                .font(.system(size: 9.5)).foregroundStyle(MacChrome.faint).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.2), value: hover)
        .onHover { hover = $0; if !hover { copied = false } }
    }
}
