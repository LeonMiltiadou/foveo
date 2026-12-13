import SwiftUI

@MainActor
final class WelcomeWindow: NSWindowController, NSWindowDelegate {
    private static var shared: WelcomeWindow?

    static var isVisible: Bool { shared?.window?.isVisible == true }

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
        let content = WelcomeView(permitted: CGPreflightScreenCaptureAccess(), login: settings.openAtLogin,
                                  setLogin: { settings.openAtLogin = $0; return settings.openAtLogin }) { [weak window] in
            window?.close()
            DispatchQueue.main.async { CaptureController.shared.start(.area, pin: true) }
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
    case permission = 1, capture
    init(permitted: Bool) { self = permitted ? .capture : .permission }
}

struct WelcomeView: View {
    @State var permitted: Bool
    @State var login: Bool
    @State var requestedPermission = false
    @State var loginFailed = false
    var setLogin: (Bool) -> Bool = { $0 }
    let finish: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                FoveoMark(size: 34)
                Text("Foveo").font(.title2.bold())
                Spacer()
                Text("Step \(WelcomeStep(permitted: permitted).rawValue) of 2").foregroundStyle(.secondary)
                ForEach(WelcomeStep.allCases, id: \.self) { step in
                    Capsule().fill(step.rawValue == 1 || permitted ? FoveoTheme.cyan : FoveoTheme.card)
                        .frame(width: 24, height: 5)
                }
            }
            Spacer()
            Text(permitted ? "Show your AI what to change" : "Give your AI a closer look")
                .font(.system(size: 28, weight: .bold)).padding(.bottom, 9)
            Text(permitted ? "Drag to capture an area. Click a detail to pin your first note."
                 : "Allow Screen Recording so Foveo can freeze the screen while you choose an area.")
                .font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if permitted {
                    stage("viewfinder", "Capture")
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    stage("1.circle.fill", "Pin a note")
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    stage("paperplane.fill", "Send to AI")
                } else {
                    Image(systemName: "macwindow").font(.system(size: 40)).foregroundStyle(FoveoTheme.cyan)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Screen Recording").font(.headline)
                        Text(requestedPermission ? "Already turned on Foveo? Reopen the app to apply the change."
                             : "Turn on Foveo in System Settings, then come back here.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(.leading, 12)
                    Spacer()
                }
            }.padding(.horizontal, 24).frame(height: 114).studioCard(fill: FoveoTheme.panel).padding(.vertical, 24)
            HStack {
                Button {
                    if permitted { finish() }
                    else {
                        requestedPermission = true
                        ScreenCapturePermission.openSettings()
                    }
                } label: {
                    Label(permitted ? "Try Capture & Pin for AI" : "Allow Screen Recording…",
                          systemImage: permitted ? "viewfinder" : "lock.open")
                }.buttonStyle(StudioButton(primary: true)).keyboardShortcut(.defaultAction)
                if permitted { Keycap(HotKeys.Key.pin.label) }
                else if requestedPermission {
                    Button("Reopen Foveo") { ScreenCapturePermission.relaunch(resumeWelcome: true) }
                        .buttonStyle(StudioButton())
                }
            }
            Spacer()
            Divider()
            Toggle("Open Foveo when I log in", isOn: Binding(get: { login }, set: { requested in
                login = setLogin(requested)
                loginFailed = login != requested
            })).toggleStyle(.switch).controlSize(.small).padding(.top, 19)
            if loginFailed {
                Text("Couldn’t change Login Items. Check System Settings.").font(.callout).foregroundStyle(.secondary)
            }
        }.padding(32).studioChrome()
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !Outside.isInert else { return }
            let granted = CGPreflightScreenCaptureAccess()
            if permitted != granted {
                permitted = granted
                NotificationCenter.default.post(name: .foveoSettingsChanged, object: nil)
            }
        }
    }

    private func stage(_ symbol: String, _ title: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 30, weight: .medium)).foregroundStyle(FoveoTheme.cyan)
            Text(title).font(.headline)
        }.frame(maxWidth: .infinity)
    }
}
