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
        let width: CGFloat = 560
        let height: CGFloat = 436
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Foveo Setup Guide"
        window.backgroundColor = FoveoTheme.background
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        let settings = SettingsModel()
        let content = WelcomeView(permitted: CGPreflightScreenCaptureAccess(), login: settings.openAtLogin,
                                  setLogin: { settings.openAtLogin = $0; return settings.openAtLogin }) { [weak window] in
            AppSettings.hasSeenWelcome = true
            window?.close()
            DispatchQueue.main.async { CaptureController.shared.start(.area, pin: true) }
        }
        window.contentView = NSHostingView(rootView: content.frame(width: width, height: height))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError() }
    func windowWillClose(_ notification: Notification) {
        AppSettings.hasSeenWelcome = true
        Self.shared = nil
    }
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
                FoveoMark(size: 28)
                Text("Foveo").font(.title2.bold())
                Spacer()
                Text("Step \(WelcomeStep(permitted: permitted).rawValue) of 2").foregroundStyle(.secondary)
                ForEach(WelcomeStep.allCases, id: \.self) { step in
                    Capsule().fill(step.rawValue == 1 || permitted ? FoveoTheme.ink : FoveoTheme.inset)
                        .frame(width: 20, height: 3)
                }
            }
            Spacer(minLength: 12)
            Text(permitted ? "Make your first capture" : "Welcome to Foveo")
                .font(.system(size: 26, weight: .semibold)).padding(.bottom, 7)
            Text(permitted ? "Drag an area, drop a numbered pin, and send straight to AI."
                 : "Allow Screen Recording so Foveo can freeze the screen while you capture.")
                .font(.system(size: 15)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if permitted {
                    stage("viewfinder", "Capture")
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    stage("1.circle.fill", "Pin a note")
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    stage("paperplane", "Send to AI")
                } else {
                    Image(systemName: "macwindow").font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Screen Recording").font(.headline)
                        Text(requestedPermission ? "Already enabled Foveo? Reopen the app to apply."
                             : "Enable Foveo in System Settings, then return here.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(.leading, 10)
                    Spacer()
                }
            }.padding(.horizontal, 22).frame(height: 102).studioCard().padding(.vertical, 20)
            HStack(spacing: 10) {
                Button {
                    if permitted { finish() }
                    else {
                        requestedPermission = true
                        ScreenCapturePermission.openSettings()
                    }
                } label: {
                    if permitted {
                        HStack(spacing: 8) {
                            Image(systemName: "viewfinder")
                            Text("Capture & Pin")
                            Keycap(HotKeys.Key.pin.label, inverted: true)
                        }
                    } else {
                        Text("Allow Screen Recording…")
                    }
                }.buttonStyle(StudioButton(primary: true)).keyboardShortcut(.defaultAction)
                if !permitted, requestedPermission {
                    Button("Reopen Foveo") { ScreenCapturePermission.relaunch(resumeWelcome: true) }
                        .buttonStyle(StudioButton())
                }
            }
            Spacer(minLength: 16)
            Hairline()
            Toggle("Open Foveo when I log in", isOn: Binding(get: { login }, set: { requested in
                login = setLogin(requested)
                loginFailed = login != requested
            })).toggleStyle(.switch).controlSize(.small).padding(.top, 16)
            if loginFailed {
                Text("Couldn’t change Login Items. Check System Settings.").font(.callout).foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
        }.padding(28).studioChrome()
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
            if symbol == "1.circle.fill" {
                PinBadge(number: 1, size: 32)
            } else {
                Image(systemName: symbol).font(.system(size: 26, weight: .regular)).frame(height: 32)
            }
            Text(title).font(.headline)
        }.frame(maxWidth: .infinity)
    }
}
