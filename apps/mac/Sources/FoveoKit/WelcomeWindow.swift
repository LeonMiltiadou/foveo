import SwiftUI

@MainActor
final class WelcomeWindow: NSWindowController, NSWindowDelegate {
    private static var shared: WelcomeWindow?
    static let size = CGSize(width: 620, height: 470)

    static var isVisible: Bool { shared?.window?.isVisible == true }

    static func show() {
        guard Outside.allows("welcome") else { return }
        let controller = shared ?? WelcomeWindow()
        shared = controller
        DockPolicyController.shared.willShowWindow()
        NSApp.activate()
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Welcome to Foveo"
        window.titleVisibility = .hidden
        window.backgroundColor = MacChrome.windowNS
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        let settings = SettingsModel()
        let content = WelcomeView(permitted: CGPreflightScreenCaptureAccess(), login: settings.openAtLogin,
                                  setLogin: { settings.openAtLogin = $0; return settings.openAtLogin },
                                  skip: { [weak window] in window?.close() }) { [weak window] in
            AppSettings.hasSeenWelcome = true
            window?.close()
            DispatchQueue.main.async { CaptureController.shared.start(.area, pin: true) }
        }
        window.contentView = NSHostingView(rootView: content.frame(width: Self.size.width, height: Self.size.height))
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

/// The two pages: what Foveo does, then the one permission it needs.
enum WelcomeStep: Int, CaseIterable {
    case intro = 1, permission
    /// Coming back after allowing Screen Recording opens straight on the permission page, now ticked.
    init(permitted: Bool) { self = permitted ? .permission : .intro }
}

/// Two calm pages with page dots: "Point, don't explain.", then Screen Recording.
struct WelcomeView: View {
    @State var permitted: Bool
    @State var login: Bool
    @State var requestedPermission = false
    @State var loginFailed = false
    @State var shown: WelcomeStep? = nil
    var setLogin: (Bool) -> Bool = { $0 }
    var skip: () -> Void = {}
    let finish: () -> Void

    private var step: WelcomeStep { shown ?? WelcomeStep(permitted: permitted) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                DottedGround()
                if step == .intro { CaptureLoopArt() } else { PermissionArt(granted: permitted) }
            }
            .frame(height: 246).frame(maxWidth: .infinity)
            .background(MacChrome.sidebar)
            .clipped()
            Hairline()

            VStack(alignment: .leading, spacing: 10) {
                if step == .intro {
                    (Text("Point, ") + Text("don’t").foregroundColor(FoveoTheme.accent) + Text(" explain."))
                        .font(.system(size: 38, weight: .regular, design: .serif).italic())
                    Text("Capture any screen, drop a pin where it matters, and send it straight to your coding agent. No more paragraphs describing which button you mean.")
                        .font(.system(size: 14)).foregroundStyle(FoveoTheme.secondary).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("One permission, then you’re set.").font(.system(size: 22, weight: .semibold))
                    Text("macOS asks before any app can see your screen. Foveo only looks at the moment you capture. Nothing runs in the background and nothing leaves your Mac until you send it.")
                        .font(.system(size: 14)).foregroundStyle(FoveoTheme.secondary).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 36).padding(.top, 24)

            Spacer(minLength: 8)
            footer
        }
        .studioChrome(MacChrome.window)
        .animation(.easeOut(duration: 0.25), value: step)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !Outside.isInert else { return }
            let granted = CGPreflightScreenCaptureAccess()
            if permitted != granted {
                permitted = granted
                NotificationCenter.default.post(name: .foveoSettingsChanged, object: nil)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(WelcomeStep.allCases, id: \.self) { page in
                    Capsule().fill(page == step ? FoveoTheme.ink : MacChrome.fill3)
                        .frame(width: page == step ? 16 : 6, height: 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Page \(step.rawValue) of \(WelcomeStep.allCases.count)")
            if step == .intro {
                HStack(spacing: 7) {
                    Toggle("Open at login", isOn: Binding(get: { login }, set: { requested in
                        login = setLogin(requested)
                        loginFailed = login != requested
                    }))
                    .toggleStyle(.coral).accessibilityLabel("Open at login")
                    Text("Open at login").font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary).fixedSize()
                }
                .padding(.leading, 16)
                .help(loginFailed ? "Couldn’t change Login Items. Check System Settings." : "Open Foveo when you log in")
                if loginFailed {
                    Text("Couldn’t change Login Items").font(.system(size: 11.5)).foregroundStyle(MacChrome.coralText)
                }
            }
            Spacer(minLength: 8)
            switch step {
            case .intro:
                Button("Skip", action: skip).buttonStyle(StudioButton(ghost: true))
                Button("Continue") { shown = .permission }
                    .buttonStyle(StudioButton(primary: true)).keyboardShortcut(.defaultAction)
            case .permission:
                if permitted {
                    Label("Screen Recording is on", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12.5, weight: .medium)).foregroundStyle(FoveoTheme.ready)
                        .padding(.trailing, 6)
                    Button(action: finish) {
                        HStack(spacing: 8) { Text("Start capturing"); Keycap(HotKeys.Key.pin.label, inverted: true) }
                    }
                    .buttonStyle(StudioButton(primary: true)).keyboardShortcut(.defaultAction)
                } else if requestedPermission {
                    Text("Already allowed? Reopen to apply.").font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                    Button("Reopen Foveo") { ScreenCapturePermission.relaunch(resumeWelcome: true) }
                        .buttonStyle(StudioButton())
                    Button("Open System Settings") { ScreenCapturePermission.openSettings() }
                        .buttonStyle(StudioButton(primary: true)).keyboardShortcut(.defaultAction)
                } else {
                    Button("Back") { shown = .intro }.buttonStyle(StudioButton(ghost: true))
                    Button("Open System Settings") {
                        requestedPermission = true
                        ScreenCapturePermission.openSettings()
                    }
                    .buttonStyle(StudioButton(primary: true)).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(.leading, 36).padding(.trailing, 22).padding(.bottom, 20).padding(.top, 10)
    }
}

/// The quiet dot grid behind the welcome pictures.
private struct DottedGround: View {
    var body: some View {
        Canvas { context, size in
            let step: CGFloat = 16
            for x in stride(from: step / 2, to: size.width, by: step) {
                for y in stride(from: step / 2, to: size.height, by: step) {
                    context.fill(Path(ellipseIn: CGRect(x: x - 0.6, y: y - 0.6, width: 1.2, height: 1.2)),
                                 with: .color(MacChrome.line2))
                }
            }
        }
    }
}

/// A capture being cut out, pinned and handed to an agent, with Capture › Pin › Send stepping along.
private struct CaptureLoopArt: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.4)) { context in
            let step = reduceMotion || Outside.isInert ? 1 : Int(context.date.timeIntervalSinceReferenceDate / 1.4) % 3
            ZStack {
                screen(step: step).offset(x: -70, y: -14)
                agent(sent: step == 2).offset(x: 200, y: -40)
                HStack(spacing: 8) {
                    stepLabel("Capture", on: step == 0)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(MacChrome.faint)
                    stepLabel("Pin", on: step == 1)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(MacChrome.faint)
                    stepLabel("Send", on: step == 2)
                }
                .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 16)
            }
            .animation(.easeInOut(duration: 0.4), value: step)
        }
    }

    private func screen(step: Int) -> some View {
        let page = Color(red: 0.984, green: 0.98, blue: 0.973)
        let bar = Color(red: 0.88, green: 0.87, blue: 0.84)
        return ZStack(alignment: .topLeading) {
            page
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Circle().fill(Color(red: 0.78, green: 0.43, blue: 0.29)).frame(width: 9)
                    RoundedRectangle(cornerRadius: 2).fill(Color(white: 0.2)).frame(width: 34, height: 6)
                    Spacer()
                }
                RoundedRectangle(cornerRadius: 2).fill(Color(white: 0.22)).frame(width: 110, height: 10)
                ForEach(0..<3) { i in RoundedRectangle(cornerRadius: 2).fill(bar).frame(width: [150, 130, 140][i], height: 6) }
            }
            .padding(14)
            // The summary card being captured, with its clipped Pay button.
            VStack(alignment: .leading, spacing: 7) {
                RoundedRectangle(cornerRadius: 2).fill(Color(white: 0.25)).frame(width: 46, height: 6)
                RoundedRectangle(cornerRadius: 2).fill(bar).frame(width: 70, height: 5)
                RoundedRectangle(cornerRadius: 2).fill(bar).frame(width: 60, height: 5)
                RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.14)).frame(width: 64, height: 18)
            }
            .padding(10)
            .background(.white, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(bar))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white, lineWidth: 1.2).padding(-4).opacity(step == 0 ? 1 : 0))
            .overlay(alignment: .bottomTrailing) {
                PinBadge(number: 1, size: 18).offset(x: 4, y: -6).opacity(step >= 1 ? 1 : 0)
                    .scaleEffect(step >= 1 ? 1 : 0.5)
            }
            .offset(x: 186, y: 34)
            Color.black.opacity(step == 0 ? 0.22 : 0).allowsHitTesting(false)
        }
        .frame(width: 320, height: 172)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .shadow(color: .black.opacity(0.3), radius: 18, y: 10)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
        .scaleEffect(step == 2 ? 0.96 : 1)
    }

    private func agent(sent: Bool) -> some View {
        HStack(spacing: 8) {
            Text("CC").font(.system(size: 10, weight: .bold)).foregroundStyle(MacChrome.coralText)
                .frame(width: 26, height: 26).background(MacChrome.coralTint, in: RoundedRectangle(cornerRadius: 7))
            Text("Claude Code").font(.system(size: 12.5, weight: .semibold))
            Image(systemName: "checkmark.circle.fill").font(.system(size: 14)).foregroundStyle(FoveoTheme.ready)
                .opacity(sent ? 1 : 0).scaleEffect(sent ? 1 : 0.4)
        }
        .padding(.leading, 7).padding(.trailing, 12).padding(.vertical, 7)
        .background(MacChrome.raised, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(sent ? FoveoTheme.accent.opacity(0.35) : MacChrome.line2,
                                                                 lineWidth: sent ? 3 : 0.5))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
    }

    private func stepLabel(_ title: String, on: Bool) -> some View {
        Text(title).font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(on ? FoveoTheme.ink : MacChrome.faint)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(on ? MacChrome.window : .clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(on ? MacChrome.line2 : .clear, lineWidth: 0.5))
    }
}

/// A small System Settings window, Privacy & Security › Screen & System Audio Recording, with Foveo's switch.
private struct PermissionArt: View {
    let granted: Bool

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    ForEach([Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18),
                             Color(red: 0.16, green: 0.78, blue: 0.25)], id: \.self) { Circle().fill($0).frame(width: 8) }
                }
                .padding(.bottom, 12)
                ForEach(["Wi-Fi", "Bluetooth", "Notifications", "Focus", "Privacy & Security", "Desktop & Dock"], id: \.self) { name in
                    let on = name == "Privacy & Security"
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 3).fill(on ? Color.white.opacity(0.9) : MacChrome.fill3).frame(width: 12, height: 12)
                        Text(name).font(.system(size: 10.5)).foregroundStyle(on ? .white : FoveoTheme.secondary).lineLimit(1)
                    }
                    .padding(.horizontal, 6).frame(height: 20).frame(maxWidth: .infinity, alignment: .leading)
                    .background(on ? FoveoTheme.accent : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
                Spacer(minLength: 0)
            }
            .padding(10).frame(width: 150)
            .background(MacChrome.sidebar)
            Hairline(vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold)).foregroundStyle(FoveoTheme.secondary)
                    Text("Screen & System Audio Recording").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                }
                Text("Allow the apps below to record the contents of your screen.")
                    .font(.system(size: 10)).foregroundStyle(FoveoTheme.secondary).lineLimit(2)
                VStack(spacing: 0) {
                    row(FoveoMark(size: 18), "Foveo", on: granted, focus: !granted)
                    Hairline()
                    row(Text(">_").font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundStyle(.white)
                        .frame(width: 18, height: 18).background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 4)),
                        "Terminal", on: false, focus: false)
                    Hairline()
                    row(RoundedRectangle(cornerRadius: 4).fill(Color(red: 1, green: 0.8, blue: 0.25)).frame(width: 18, height: 18),
                        "Notes", on: false, focus: false)
                }
                .background(MacChrome.group, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(MacChrome.line2, lineWidth: 0.5))
                .padding(.top, 4)
                Spacer(minLength: 0)
            }
            .padding(14)
        }
        .frame(width: 470, height: 214)
        .background(MacChrome.window)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MacChrome.line2, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.28), radius: 18, y: 10)
        .offset(y: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("In System Settings, turn on Foveo under Screen & System Audio Recording")
    }

    private func row<Icon: View>(_ icon: Icon, _ name: String, on: Bool, focus: Bool) -> some View {
        HStack(spacing: 8) {
            icon
            Text(name).font(.system(size: 11, weight: .medium))
            Spacer()
            Toggle(name, isOn: .constant(on)).toggleStyle(.coral).scaleEffect(0.85).allowsHitTesting(false)
        }
        .padding(.horizontal, 8).frame(height: 30)
        .background(focus ? MacChrome.coralTint : .clear)
    }
}
