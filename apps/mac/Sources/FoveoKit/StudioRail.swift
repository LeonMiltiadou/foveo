import AppKit
import SwiftUI

/// The version this copy of Foveo is, as its bundle says (`CFBundleShortVersionString`, `CFBundleVersion`,
/// and optional `FoveoGitCommit`). Nil when running outside the app bundle.
enum AppVersion {
    static func current(_ bundle: Bundle = .main) -> String? {
        (bundle.infoDictionary?["CFBundleShortVersionString"] as? String)?.nilIfBlank
    }

    static func build(_ bundle: Bundle = .main) -> String? {
        (bundle.infoDictionary?["CFBundleVersion"] as? String)?.nilIfBlank
    }

    static func commit(_ bundle: Bundle = .main) -> String? {
        (bundle.infoDictionary?["FoveoGitCommit"] as? String)?.nilIfBlank
    }

    /// Human-readable version including build number and optional short commit:
    /// e.g. `"0.2.0 (142 · 57b67ac)"` when commit is present, or `"0.2.0 (142)"` otherwise.
    static func display(_ bundle: Bundle = .main) -> String? {
        format(version: current(bundle), build: build(bundle), commit: commit(bundle))
    }

    static func format(version: String?, build: String? = nil, commit: String? = nil) -> String? {
        guard let version = version?.nilIfBlank else { return nil }
        let details = [build?.nilIfBlank, commit?.nilIfBlank].compactMap { $0 }
        guard !details.isEmpty else { return version }
        return "\(version) (\(details.joined(separator: " · ")))"
    }
}

/// Where pins go, in the words the sidebar's Hub card and the menu bar's pill use.
struct HubStatus: Equatable {
    enum State: Equatable { case active, offline, setup }

    struct Agent: Equatable, Hashable {
        let name: String
        /// Reading one of your batches right now.
        let reading: Bool
    }

    let state: State
    /// "Hub active", "Hub offline", "No agent yet".
    let title: String
    /// "devbox · Tailscale", "This Mac".
    let place: String
    /// The agents this Hub serves, by name, when known.
    let agents: [Agent]
    /// The menu bar's short form: "Hub · devbox", "Hub offline", "Connect an agent".
    let pill: String

    /// How a remote Hub is reached, when its address says so.
    static func transport(for destination: String) -> String? {
        guard let host = URL(string: destination)?.host?.lowercased() else { return nil }
        if host.hasSuffix(".ts.net") { return "Tailscale" }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, octets[0] == 100, (64...127).contains(octets[1]) { return "Tailscale" }
        if host.hasSuffix(".local") { return "Local network" }
        return nil
    }

    @MainActor init(_ activity: InboxActivity) {
        let location = activity.location
        place = activity.remote ? ([location] + [Self.transport(for: activity.destination)].compactMap { $0 })
            .joined(separator: " · ") : location
        let readers = Set(activity.recent.filter { $0.status == .read }.compactMap(\.reader))
        agents = activity.online ? activity.agentNames.map { Agent(name: $0, reading: readers.contains($0)) } : []
        if activity.ready {
            state = .active
            title = "Hub active"
            pill = "Hub · \(location)"
        } else if activity.remote {
            state = .offline
            title = "Hub offline"
            pill = "Hub offline"
        } else {
            state = .setup
            title = "No agent yet"
            pill = "Connect an agent"
        }
    }
}

/// The Foveo window's left rail: the mark and version, Capture & Pin with Record beside it, the Library and
/// Agent sections (AI Inbox, Hands), then Shortcuts, Settings and the Hub at the foot.
struct StudioRail: View {
    static let width: CGFloat = 218

    @AppStorage(BrowserLink.key) private var lastBrowserLink: String?
    @ObservedObject var index: LibraryIndex
    let state: StudioState
    let activity: InboxActivity
    /// Hands is turned on: its row carries a small green On.
    var handsOn = false
    var version: String?
    var notify: (String) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Color.clear.frame(height: 24)
            brand
            quickActions
            VStack(alignment: .leading, spacing: 1) {
                group("Library")
                row("Captures", "photo.on.rectangle.angled", .captures(.all), selected: selected(.all)) {
                    count(index.items.count)
                }
                row("Videos", "play.rectangle", .captures(.videos), selected: selected(.videos)) {
                    count(LibraryFilter.videos.count(in: index.items))
                }
                row("Starred", "star", .captures(.starred), selected: selected(.starred)) {
                    count(LibraryFilter.starred.count(in: index.items))
                }
                group("Agent").padding(.top, 4)
                row("AI Inbox", "tray", .inbox, selected: state.page == .inbox) {
                    if activity.openCount > 0 {
                        Text("\(activity.openCount)")
                            .font(.system(size: 10.5, weight: .bold).monospacedDigit()).foregroundStyle(.white)
                            .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 17)
                            .background(FoveoTheme.accent, in: Capsule())
                            .background(Capsule().fill(FoveoTheme.accentSoft).padding(-3))
                            .fixedSize()
                            .accessibilityLabel("\(activity.openCount) open")
                    } else {
                        count(0)
                    }
                }
                row("Hands", "hand.point.up.left", .hands, selected: state.page == .hands) {
                    if handsOn { OnPill() }
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 1) {
                shortcuts
                row("Settings", "gearshape", .settings(state.settingsSection), selected: isSettings) {
                    Text("⌘,").font(MacChrome.mono).foregroundStyle(MacChrome.faint).fixedSize()
                }
                .help("Settings ⌘,")
            }
            let browser = activity.browser.status(hub: activity.destination, record: lastBrowserLink, online: activity.online)
            HubCard(status: HubStatus(activity), browser: browser, pairBrowser: browser == .unknown ? pairBrowser : nil) {
                state.navigate(.settings(.connections))
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 10)
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .background(WindowDragArea())
        .background(MacChrome.sidebar)
    }

    private var isSettings: Bool {
        if case .settings = state.page { return true }
        return false
    }

    private func selected(_ filter: LibraryFilter) -> Bool {
        guard case .captures(let current) = state.page else { return false }
        switch filter {
        case .videos, .starred: return current == filter
        default: return current != .videos && current != .starred
        }
    }

    private var brand: some View {
        HStack(spacing: 8) {
            FoveoMark(size: 28).shadow(color: .black.opacity(0.25), radius: 2, y: 2)
            VStack(alignment: .leading, spacing: 0) {
                Text("Foveo").font(.system(size: 15.5, weight: .bold)).tracking(-0.2)
                Text("Studio").font(.system(size: 10.5, weight: .medium)).foregroundStyle(MacChrome.faint)
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            if let version {
                Text("v\(version)").font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(FoveoTheme.secondary)
                    .padding(.horizontal, 7).frame(height: 18)
                    .background(MacChrome.fill2, in: Capsule())
                    .overlay(Capsule().strokeBorder(MacChrome.line, lineWidth: 0.5))
                    .fixedSize()
                    .help("Foveo \(AppVersion.display() ?? version)")
            }
        }
        .padding(.horizontal, 2)
    }

    private var quickActions: some View {
        HStack(spacing: 6) {
            Button { state.capture(.pin) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "viewfinder").font(.system(size: 13, weight: .semibold))
                    Text("Capture & Pin").font(.system(size: 12.5, weight: .semibold)).tracking(-0.2).lineLimit(1)
                    Spacer(minLength: 2)
                    CoralKeys(keys: HotKeys.Key.pin.label)
                }
                .padding(.horizontal, 9).frame(height: 34)
            }
            .buttonStyle(CoralButton())
            .help("Capture & Pin \(HotKeys.Key.pin.label)")
            .accessibilityLabel("Capture & Pin")
            Button { SystemScreenshotToolbar.open() } label: {
                Image(systemName: "record.circle").font(.system(size: 15, weight: .medium))
                    .foregroundStyle(FoveoTheme.accent).frame(width: 34, height: 34)
            }
            .buttonStyle(RaisedButton())
            .help("Record your screen or a window")
            .accessibilityLabel("Record Screen")
        }
    }

    private func group(_ title: String) -> some View {
        Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6)
            .foregroundStyle(MacChrome.faint).padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 3)
    }

    private func count(_ value: Int) -> some View {
        Text("\(value)").font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(MacChrome.faint)
    }

    private func row<Trailing: View>(_ title: String, _ symbol: String, _ destination: StudioPage, selected: Bool,
                                     @ViewBuilder trailing: () -> Trailing) -> some View {
        Button { state.navigate(destination) } label: {
            HStack(spacing: 9) {
                Image(systemName: symbol).font(.system(size: 13))
                    .foregroundStyle(selected ? FoveoTheme.accent : FoveoTheme.secondary).frame(width: 18)
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(FoveoTheme.ink).lineLimit(1)
                Spacer(minLength: 0)
                trailing()
            }
            .padding(.leading, 8).padding(.trailing, 8).frame(height: 30)
            .overlay(alignment: .top) {
                if selected { MacChrome.specular.frame(height: 1).padding(.horizontal, 6) }
            }
        }
        .buttonStyle(QuietButton(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var shortcuts: some View {
        Button { KeyboardShortcuts.shared.toggle(over: FoveoStudioWindow.shared?.window ?? NSApp.keyWindow) } label: {
            HStack(spacing: 9) {
                Image(systemName: "keyboard").font(.system(size: 12.5)).foregroundStyle(FoveoTheme.secondary).frame(width: 18)
                Text("Shortcuts").font(.system(size: 13, weight: .medium)).foregroundStyle(FoveoTheme.secondary)
                Spacer(minLength: 0)
                Keycap("?")
            }
            .padding(.horizontal, 8).frame(height: 30)
        }
        .buttonStyle(QuietButton())
        .help("Keyboard Shortcuts ⌘/")
    }

    /// Pairs the browser extension with the Hub this Mac uses, the same way Settings → Connections does.
    private func pairBrowser() {
        guard activity.online else { return state.navigate(.settings(.connections)) }
        Task {
            let setup = BridgeSetup()
            await setup.refresh()
            guard setup.connected else { return state.navigate(.settings(.connections)) }
            await setup.pairBrowser()
            if let notice = setup.notice { notify(notice) }
        }
    }
}

/// The Hub at the foot of the rail: whether it's up, where it runs, the agents it serves, and quick Pair Browser
/// and Connections buttons. The dot stays neutral ink; coral is for actions and emerald for resolved pins.
struct HubCard: View {
    let status: HubStatus
    var browser: BrowserStatus? = nil
    var pairBrowser: (() -> Void)? = nil
    /// Opens Settings → Connections in this window.
    var configure: () -> Void = { FoveoStudioWindow.showSettings(.connections) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Button(action: configure) {
                    HStack(spacing: 7) {
                        dot.frame(width: 10)
                        Text(status.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Settings → Connections")
                .accessibilityLabel("\(status.title), \(status.place)")
                if let pairBrowser {
                    ChromeIconButton(symbol: "link", help: "Pair Browser", size: 23, action: pairBrowser)
                        .disabled(status.state == .offline)
                }
                ChromeIconButton(symbol: "slider.horizontal.3", help: "Settings → Connections", size: 23, action: configure)
            }
            Text(status.place)
                .font(.system(size: 11)).foregroundStyle(FoveoTheme.secondary).lineLimit(1).truncationMode(.middle)
                .padding(.leading, 17).padding(.top, 1)
                .padding(.bottom, status.agents.isEmpty ? 0 : 8)
            if !status.agents.isEmpty {
                ViewThatFits(in: .horizontal) {
                    chips(status.agents)
                    chips(Array(status.agents.prefix(2)), more: status.agents.count - 2)
                    chips(Array(status.agents.prefix(1)), more: status.agents.count - 1)
                }
            }
            if let browser {
                Button(action: configure) {
                    Label(browser.title, systemImage: "globe")
                        .font(.system(size: 11, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.plain).padding(.top, 7)
                .help(browser.detail(status.place))
            }
        }
        .padding(.leading, 10).padding(.trailing, 6).padding(.top, 7).padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .raisedCard(radius: 11)
    }

    @ViewBuilder
    private var dot: some View {
        switch status.state {
        case .active: LiveDot(size: 7)
        case .offline: Circle().strokeBorder(MacChrome.faint, lineWidth: 1.5).frame(width: 8, height: 8)
        case .setup: Circle().fill(MacChrome.faint).frame(width: 7, height: 7)
        }
    }

    private func chips(_ agents: [HubStatus.Agent], more: Int = 0) -> some View {
        HStack(spacing: 4) {
            ForEach(agents, id: \.self) { agent in
                HStack(spacing: 5) {
                    BlinkDot(color: agent.reading ? FoveoTheme.accent : MacChrome.faint, size: 5, live: agent.reading)
                    Text(agent.name).lineLimit(1)
                }
                .font(.system(size: 10, weight: .medium)).foregroundStyle(FoveoTheme.ink)
                .padding(.horizontal, 7).frame(height: 18)
                .background(MacChrome.fill2, in: Capsule())
                .overlay(Capsule().strokeBorder(MacChrome.line, lineWidth: 0.5))
                .fixedSize()
                .help(agent.reading ? "\(agent.name) is reading a batch" : agent.name)
            }
            if more > 0 {
                Text("+\(more)").font(.system(size: 10, weight: .medium)).foregroundStyle(FoveoTheme.secondary).fixedSize()
            }
        }
    }
}

/// A small green "● On" beside Hands in the rail. Off shows nothing, so the rail stays quiet.
struct OnPill: View {
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(FoveoTheme.ready).frame(width: 5, height: 5)
            Text("On").font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(FoveoTheme.ready)
        .padding(.horizontal, 6).frame(height: 17)
        .background(FoveoTheme.readySoft, in: Capsule())
        .fixedSize()
        .accessibilityLabel("Hands is on")
    }
}
