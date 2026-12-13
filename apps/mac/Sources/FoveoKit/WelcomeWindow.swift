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
        let height = min(640, (NSScreen.main?.visibleFrame.height ?? 700) - 48)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: height),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Foveo Setup Guide"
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

struct WelcomeView: View {
    @State var permitted: Bool
    @State var login: Bool
    @State var setup = BridgeSetup()
    let finish: (Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 16) {
                        FoveoMark().scaleEffect(2).frame(width: 46, height: 46)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Welcome to Foveo").font(.largeTitle.bold())
                            Text("Capture a screenshot, mark it up and share it.").foregroundStyle(.secondary)
                        }
                    }.padding(.bottom, 4)
                    step(1, "Screen Recording") {
                        if permitted {
                            Label("Permission granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            HStack {
                                Text("Freeze the screen to select an area.").foregroundStyle(.secondary)
                                Spacer()
                                Button("Turn On Screen Recording…") { ScreenCapturePermission.openSettings() }
                            }
                        }
                    }
                    Divider()
                    step(2, "Connect AI", optional: true) {
                        BridgeControls(setup: setup, welcome: true)
                    }
                    Divider()
                    step(3, "Take your first screenshot") {
                        HStack(spacing: 10) {
                            shortcut(.four, "Area")
                            shortcut(.eight, "Window")
                            shortcut(.nine, "Screen")
                        }
                        Text("Find each shot at the bottom left. Hover to copy, edit or send it to AI.")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 28).padding(.vertical, 18)
            }
            Divider()
            HStack {
                Toggle("Open Foveo when I log in", isOn: $login)
                Spacer()
                Button("Start Using Foveo") { finish(login) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
            }.padding(.horizontal, 28).padding(.vertical, 16)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !Outside.isInert, !permitted else { return }
            permitted = CGPreflightScreenCaptureAccess()
            if permitted { NotificationCenter.default.post(name: .foveoSettingsChanged, object: nil) }
        }
    }

    private func step<Content: View>(_ number: Int, _ title: String, optional: Bool = false,
                                     @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(String(number)).font(.headline).foregroundStyle(Color.accentColor)
                .frame(width: 26, height: 26).background(Color.accentColor.opacity(0.13), in: Circle())
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title).font(.title3.bold())
                    if optional { Text("Optional").font(.callout).foregroundStyle(.secondary) }
                }.frame(height: 26)
                content()
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func shortcut(_ key: HotKeys.Key, _ title: String) -> some View {
        HStack {
            Text(key.label).fontWeight(.semibold)
            Text(title).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).padding(.vertical, 7).background(Color.accentColor.opacity(0.12), in: Capsule())
    }
}
