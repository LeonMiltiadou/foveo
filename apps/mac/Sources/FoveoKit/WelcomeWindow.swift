import SwiftUI

@MainActor
final class WelcomeWindow: NSWindowController, NSWindowDelegate {
    private static var shared: WelcomeWindow?

    static func show() {
        guard Outside.allows("welcome") else { return }
        let controller = shared ?? WelcomeWindow()
        shared = controller
        NSApp.activate()
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init() {
        let height: CGFloat = 520
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: height),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Foveo Setup Guide"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = RGBA.slate.ns
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        let settings = SettingsModel()
        let content = WelcomeView(permitted: CGPreflightScreenCaptureAccess(), login: settings.openAtLogin) {
            [weak window] login in
            if settings.openAtLogin != login { settings.openAtLogin = login }
            window?.close()
        }
        window.contentView = NSHostingView(rootView: content.frame(width: 600, height: height))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError() }
    func windowWillClose(_ notification: Notification) { Self.shared = nil }
}

enum WelcomeStep: Int, CaseIterable {
    case welcome = 1, connect, ready

    var next: Self? { Self(rawValue: rawValue + 1) }
    var previous: Self? { Self(rawValue: rawValue - 1) }
    var title: String {
        switch self {
        case .welcome: "Welcome to Foveo"
        case .connect: "Connect AI & Chrome"
        case .ready: "Ready to capture"
        }
    }
}

struct WelcomeView: View {
    @State var permitted: Bool
    @State var login: Bool
    @State var setup = BridgeSetup()
    @State var step = WelcomeStep.welcome
    let finish: (Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                FoveoMark(size: 34)
                Text("Foveo").font(.title2.bold())
                Spacer()
                ForEach(WelcomeStep.allCases, id: \.self) { item in
                    if item != .welcome { Circle().fill(.tertiary).frame(width: 3, height: 3) }
                    Text("\(item.rawValue)").font(.headline.monospacedDigit())
                        .foregroundStyle(item == step ? FoveoTheme.canvas : .secondary)
                        .frame(width: 26, height: 26)
                        .background(item == step ? FoveoTheme.cyan : FoveoTheme.card, in: Circle())
                }
            }
            .padding(.top, 22).padding(.bottom, 20)
            Text(step.title).font(.system(size: 28, weight: .bold))
                .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 10)
            switch step {
            case .welcome: welcome
            case .connect: BridgeControls(setup: setup, welcome: true)
            case .ready:
                Text("Choose a shortcut. Your capture lands on the floating stack.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                CaptureTiles().padding(.vertical, 28)
                Toggle("Open Foveo when I log in", isOn: $login).toggleStyle(.switch)
                    .padding(16).studioCard(fill: FoveoTheme.panel)
            }
            Spacer(minLength: 8)
            Divider()
            HStack {
                if let previous = step.previous {
                    Button("Back") { step = previous }.buttonStyle(StudioButton())
                }
                Spacer()
                if step == .connect {
                    Button("Skip for now") { step = .ready }.buttonStyle(.plain).foregroundStyle(.secondary)
                        .padding(.trailing, 10)
                }
                Button(step == .ready ? "Start Using Foveo" : "Next") {
                    if let next = step.next { step = next } else { finish(login) }
                }
                .buttonStyle(StudioButton(primary: true)).keyboardShortcut(.defaultAction)
            }.padding(.vertical, 17).disabled(setup.checking)
        }
        .padding(.horizontal, 32).studioChrome()
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !Outside.isInert else { return }
            let granted = CGPreflightScreenCaptureAccess()
            if permitted != granted {
                permitted = granted
                NotificationCenter.default.post(name: .foveoSettingsChanged, object: nil)
            }
        }
    }

    @ViewBuilder private var welcome: some View {
        Text("Show exactly what you mean with a screenshot and a few notes.")
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        HStack(spacing: 0) {
            stage("viewfinder", "Capture")
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            stage("1.circle", "Pin a note")
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            stage("paperplane", "Send to AI or copy")
        }
        .padding(.vertical, 28).studioCard(fill: FoveoTheme.panel).padding(.vertical, 24)
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Screen Recording").font(.headline)
                Text("Allow Foveo to freeze your screen while you choose what to capture.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if permitted {
                Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("Allow Screen Recording…") { ScreenCapturePermission.openSettings() }
                    .buttonStyle(StudioButton())
            }
        }
    }

    private func stage(_ symbol: String, _ title: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 32, weight: .medium)).foregroundStyle(FoveoTheme.cyan)
                .frame(height: 36)
            Text(title).font(.headline)
        }.frame(maxWidth: .infinity)
    }
}
