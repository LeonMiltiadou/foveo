import SwiftUI

struct MenuBarPanel: View {
    @ObservedObject var index: LibraryIndex
    @ObservedObject var store: ShotStore
    @State var setup = BridgeSetup()
    var close: () -> Void
    var send: (Shot) -> Void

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

    static func status(_ setup: BridgeSetup) -> String {
        if setup.checking { return "Checking…" }
        guard setup.connected else { return "Connect AI →" }
        if setup.remote, let host = URL(string: setup.saved)?.host { return "Connected · \(host)" }
        let names = setup.agents.filter(setup.enabled.contains)
        return names.isEmpty ? "Connect AI →" : "Ready · " + names.joined(separator: ", ")
    }

    var body: some View {
        let items = Self.recent(index.items, stack: store.shots + store.recent)
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                FoveoMark(size: 26)
                Text("Foveo").font(.title3.bold())
                Spacer(minLength: 14)
                Button {
                    close()
                    SettingsWindowController.showBridge()
                } label: {
                    StatusPill(title: Self.status(setup), ready: setup.connected && (setup.remote || !setup.enabled.isEmpty))
                }.buttonStyle(.plain).help("AI & Chrome settings")
            }
            CaptureTiles { key in
                close()
                DispatchQueue.main.async {
                    switch key {
                    case .four: CaptureController.shared.start(.area)
                    case .eight: CaptureController.shared.start(.window)
                    case .nine: CaptureController.shared.captureFullScreen()
                    }
                }
            }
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
                Button { close(); LibraryWindowController.show() } label: {
                    HStack(spacing: 4) { Text("Library"); Keycap("⌘L") }
                }.keyboardShortcut("l")
                Spacer()
                Button("Setup Guide") { close(); WelcomeWindow.show() }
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
        .task { await setup.refresh() }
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
