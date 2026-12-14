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
        window.title = "Welcome to Foveo"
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

/// Two calm steps: allow Screen Recording, then make a first capture.
struct WelcomeView: View {
    @State var permitted: Bool
    @State var login: Bool
    @State var requestedPermission = false
    @State var loginFailed = false
    var setLogin: (Bool) -> Bool = { $0 }
    let finish: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                FoveoMark(size: 30)
                Text("Foveo").font(.title2.bold())
            }
            Spacer(minLength: 14)
            Text(permitted ? "Make your first capture" : "Welcome to Foveo")
                .font(.system(size: 26, weight: .semibold)).padding(.bottom, 7)
            Text(permitted ? "Select an area, drop a numbered pin, and send it to your agent."
                 : "Foveo needs Screen Recording to freeze the screen while you capture. Nothing leaves your Mac until you send it.")
                .font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Group {
                if permitted { CapturePinSendLoop() } else { PermissionRow(granted: permitted) }
            }
            .frame(maxWidth: .infinity).frame(height: 112).padding(.vertical, 18)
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
                            Text("Start capturing")
                            Keycap(HotKeys.Key.pin.label, inverted: true)
                        }
                    } else {
                        Text("Open System Settings")
                    }
                }.buttonStyle(StudioButton(primary: true)).keyboardShortcut(.defaultAction)
                if !permitted, requestedPermission {
                    Button("Reopen Foveo") { ScreenCapturePermission.relaunch(resumeWelcome: true) }
                        .buttonStyle(StudioButton())
                    Text("Already allowed? Reopen to apply.").font(.callout).foregroundStyle(.secondary)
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
        .animation(.easeOut(duration: 0.25), value: permitted)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !Outside.isInert else { return }
            let granted = CGPreflightScreenCaptureAccess()
            if permitted != granted {
                permitted = granted
                NotificationCenter.default.post(name: .foveoSettingsChanged, object: nil)
            }
        }
    }
}

/// A calm picture of the System Settings row to switch on.
private struct PermissionRow: View {
    let granted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield").foregroundStyle(.secondary)
                Text("Privacy & Security  ›  Screen & System Audio Recording")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 14).frame(height: 32)
            Hairline()
            HStack(spacing: 10) {
                FoveoMark(size: 26)
                Text("Foveo").font(.system(size: 13, weight: .medium))
                Spacer()
                Toggle("", isOn: .constant(granted)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, 14).frame(height: 48)
        }
        .studioCard(radius: 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("In System Settings, turn on Foveo under Screen Recording")
    }
}

/// Capture → Pin → Send, highlighting each step in turn. Still when Reduce Motion is on.
private struct CapturePinSendLoop: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.1)) { context in
            let step = reduceMotion ? -1 : Int(context.date.timeIntervalSinceReferenceDate / 1.1) % 3
            HStack(spacing: 0) {
                stage(0, active: step, title: "Capture") {
                    ViewfinderCorners().stroke(FoveoTheme.ink, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .frame(width: 30, height: 30)
                }
                arrow
                stage(1, active: step, title: "Pin") { PinBadge(number: 1, size: 30) }
                arrow
                stage(2, active: step, title: "Send") {
                    Image(systemName: "paperplane.fill").font(.system(size: 22)).foregroundStyle(FoveoTheme.accent)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxHeight: .infinity)
            .studioCard()
            .animation(.easeInOut(duration: 0.35), value: step)
        }
    }

    private var arrow: some View {
        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
    }

    private func stage<Icon: View>(_ index: Int, active: Int, title: String, @ViewBuilder icon: () -> Icon) -> some View {
        let on = active == index || active < 0
        return VStack(spacing: 10) {
            icon().frame(height: 32)
                .scaleEffect(active == index ? 1.08 : 1)
            Text(title).font(.headline).foregroundStyle(on ? FoveoTheme.ink : FoveoTheme.tertiary)
        }
        .frame(maxWidth: .infinity)
        .opacity(on ? 1 : 0.55)
    }
}
