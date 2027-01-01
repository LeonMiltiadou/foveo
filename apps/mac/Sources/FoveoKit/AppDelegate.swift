import AppKit
import Combine
import Carbon

/// What happens at launch, in order. Foveo Dev runs only the hidden stack: everything else touches
/// the Mac you're using (menu bar, Dock, screenshot settings, files, global keys) or the real app's things.
enum LaunchStep: CaseIterable {
    case mainMenu, stackPanel, statusItem, dockBadge, dockPolicy, nativeThumbnail, adoptDesktopShots
    case restoreStack, localInbox, hands, watchScreenshots, tidying, libraryIndex, warmUpGrabber, observeSettings, excludeStackFromCaptures
    case shortcuts, updater, welcome

    static let touchesTheMac: Set<LaunchStep> = [
        .statusItem, .dockBadge, .dockPolicy, .nativeThumbnail, .adoptDesktopShots, .localInbox, .hands,
        .watchScreenshots, .tidying, .libraryIndex, .warmUpGrabber, .observeSettings, .shortcuts, .updater, .welcome,
    ]

    static func plan(dev: Bool) -> [LaunchStep] { dev ? [.stackPanel] : allCases }
}

/// What happens on quit. Foveo Dev never took ⇧⌘4, so it never hands it back either.
enum QuitStep {
    case handBackAreaShortcut, log

    static func plan(dev: Bool) -> [QuitStep] { dev ? [.log] : [.handBackAreaShortcut, .log] }
}

/// Wires the pieces together at launch. The menus live in Menus.swift.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ShotStore.shared
    /// Foveo Dev, read once at launch: see `LaunchStep`.
    private let dev: Bool
    private var panel: StackPanelController!
    private var watcher: ScreenshotWatcher?
    private var statusItem: NSStatusItem?
    private var statusMenu: StatusMenu?
    private var pulseWork: DispatchWorkItem?
    private var bag = Set<AnyCancellable>()
    private var tidyTimer: Timer?
    /// The launch steps that ran, for the test that Dev skips the rest.
    private(set) var ranSteps: [LaunchStep] = []

    init(dev: Bool? = nil) {
        self.dev = dev ?? AppIdentity.current.isDev
    }

    /// Clear loose inbox shots once shortly after launch, then every hour.
    private static let firstTidyDelay: TimeInterval = 10
    private static let tidyInterval: TimeInterval = 3600
    /// How long the stack has to sit still before it's written to disk.
    private static let saveDebounce = RunLoop.SchedulerTimeType.Stride.milliseconds(300)
    /// Lets the menu bar settle before the setup guide appears.
    private static let welcomeDelay: TimeInterval = 0.4

    func applicationDidFinishLaunching(_ notification: Notification) {
        var launchFields: [String: DiagnosticValue] = [
            "dev": .bool(dev),
            "version": .string(AppVersion.current() ?? "unknown"),
        ]
        if let build = AppVersion.build() { launchFields["build"] = .string(build) }
        if let commit = AppVersion.commit() { launchFields["commit"] = .string(commit) }
        DiagnosticLog.info("app", "launch", launchFields)
        for step in LaunchStep.plan(dev: dev) {
            run(step)
            ranSteps.append(step)
        }
        if dev { DevCopy.startIfAsked(store: store, panel: panel) }
    }

    private func run(_ step: LaunchStep) {
        switch step {
        case .mainMenu: MainMenu.install()
        case .stackPanel:
            panel = dev ? StackPanelController(store: store, senses: DevCopy.driver.senses(), hidden: true)
                : StackPanelController(store: store)
        case .statusItem: setUpStatusItem()
        case .dockBadge: observeDockBadge()
        case .dockPolicy: DockPolicyController.shared.start()
        case .nativeThumbnail: break
        case .adoptDesktopShots: Library.ensureRoot()
        case .restoreStack: restoreAndPersistStack()
        case .watchScreenshots:
            watcher = ScreenshotWatcher(store: store)
            watcher?.start()
        case .tidying: scheduleTidying()
        case .libraryIndex:
            // Start the library index a little after launch, so the first moments stay free.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { LibraryIndex.shared.start() }
            LargeFileNotice.schedule(in: Library.root)
        case .warmUpGrabber: Task { await ScreenGrabber.warmUp() }
        case .observeSettings: observeSettings()
        case .excludeStackFromCaptures:
            CaptureController.shared.excludedWindowNumbers = { [weak self] in
                Self.excludedFromCaptures(stack: self?.panel.windowNumberToExclude, hands: HandsService.shared.windowNumbers)
            }
        case .shortcuts: applyShortcuts()
        case .localInbox:
            if BridgeSettings.address == BridgeSettings.defaultURL {
                Task { _ = try? await LocalInbox.shared.ready() }
            }
        case .hands: HandsService.shared.start()
        case .updater: Updater.shared.start()
        case .welcome: showWelcomeOnce()
        }
    }

    private var pairing = false

    /// Foveo's own floating windows, left out of every capture: the stack, and the Hands pill and brackets.
    static func excludedFromCaptures(stack: Int?, hands: [Int]) -> [Int] { [stack].compactMap { $0 } + hands }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !dev, !pairing, Outside.allows("remote-pair"), urls.count == 1,
              let incoming = urls.first else { return }
        guard let link = try? PairLink(incoming), let host = link.url.host else {
            DiagnosticLog.warn("pairing", "url_open.invalid")
            Outside.alert(PairLink.PairError.invalid)
            return
        }
        pairing = true
        let alert = NSAlert()
        alert.messageText = "Connect Foveo to \(host)?"
        alert.informativeText = "Captures and notes you send to your agent will go to \(link.url.absoluteString). Only connect to a machine you trust."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { pairing = false; return }
        Task {
            defer { pairing = false }
            do {
                _ = try await link.connect(save: BridgeSettings.save)
                DiagnosticLog.info("pairing", "url_open.ok", [
                    "host": .string(DiagnosticFileLogger.safeHost(from: link.url) ?? host),
                ])
                if !BridgeClient.local(link.url) { LocalInbox.shared.stop() }
                FoveoStudioWindow.showSettings(.connections)
            } catch {
                DiagnosticLog.warn("pairing", "url_open.failed", [
                    "host": .string(DiagnosticFileLogger.safeHost(from: link.url) ?? host),
                    "reason": .string(String(describing: error)),
                ])
                Outside.alert(error)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        FoveoStudioWindow.shared?.state.finish() == false ? .terminateCancel : .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !dev else { return false }
        ActivityLog.via("dock") {
            if WelcomeWindow.isVisible { WelcomeWindow.show() }
            else { FoveoStudioWindow.show() }
        }
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        statusMenu?.dockMenu()
    }

    // MARK: Launch steps

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let icon: NSImage? = FoveoMark.menuBarTemplate()
        icon?.size = NSSize(width: 18, height: 18)
        icon?.isTemplate = true
        icon?.accessibilityDescription = "Foveo"
        item.button?.image = icon
        let statusMenu = StatusMenu(store: store)
        item.button?.target = statusMenu
        item.button?.action = #selector(StatusMenu.clicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        self.statusMenu = statusMenu
        statusItem = item
        NotificationCenter.default.publisher(for: .foveoHandsAttentionPulse)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.pulseStatusItem() }
            .store(in: &bag)
    }

    private func pulseStatusItem() {
        guard let button = statusItem?.button else { return }
        pulseWork?.cancel()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            button.contentTintColor = FoveoTheme.coralColor
            let restore = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.statusItem?.button?.contentTintColor = nil }
            }
            pulseWork = restore
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: restore)
            return
        }
        let delays: [(TimeInterval, Bool, CGFloat)] = [
            (0.00, true, 1.0),
            (0.28, true, 0.45),
            (0.56, true, 1.0),
            (0.84, true, 0.45),
            (1.12, true, 1.0),
            (1.50, false, 1.0),
        ]
        for (delay, tinted, alpha) in delays {
            let step = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let btn = self?.statusItem?.button else { return }
                    btn.contentTintColor = tinted ? FoveoTheme.coralColor : nil
                    btn.alphaValue = alpha
                }
            }
            if delay == 1.50 { pulseWork = step }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: step)
        }
    }

    private func observeDockBadge() {
        store.$shots
            .receive(on: RunLoop.main)
            .sink { shots in NSApp.dockTile.badgeLabel = shots.isEmpty ? nil : "\(shots.count)" }
            .store(in: &bag)
    }

    /// The native thumbnail delays saving the file and would double up with our stack.
    private func turnOffNativeThumbnailUnlessKept() {
        guard ScreenshotPrefs.nativeThumbnailEnabled else { return }
        if AppSettings.keepNativeThumbnail {
            Log.app.debug("native-thumbnail.kept reason=setting")
            return
        }
        Log.app.notice("native-thumbnail.disabled reason=launch")
        ScreenshotPrefs.setNativeThumbnail(false)
    }

    /// Puts back what was on the stack last time, then saves it whenever it changes.
    private func restoreAndPersistStack() {
        StackMemory.restore(into: store)
        Publishers.CombineLatest(store.$shots, store.$recent)
            .debounce(for: Self.saveDebounce, scheduler: RunLoop.main)
            .sink { [weak self] _, _ in
                guard let self else { return }
                StackMemory.save(self.store)
            }
            .store(in: &bag)
    }

    private func scheduleTidying() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstTidyDelay) { [weak self] in
            guard let self else { return }
            Cleanup.run(store: self.store)
        }
        tidyTimer = Timer.scheduledTimer(withTimeInterval: Self.tidyInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Cleanup.run(store: self.store)
            }
        }
    }

    private func observeSettings() {
        NotificationCenter.default.publisher(for: .foveoSettingsChanged)
            .sink { [weak self] _ in
                self?.applyShortcuts()
                self?.panel.noteActivity()
                self?.watcher?.checkLocation()
            }
            .store(in: &bag)
    }

    private func showWelcomeOnce() {
        if AppSettings.hasSeenWelcome {
            // Login items launch in the background. Direct launches open Studio.
            let event = NSAppleEventManager.shared().currentAppleEvent
            if event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue != keyAELaunchedAsLogInItem,
               !pairing { FoveoStudioWindow.show() }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.welcomeDelay) { WelcomeWindow.show() }
    }

    /// Hands ⇧⌘4 back to macOS while Foveo isn't running (quit, log out, restart), so it never goes dead.
    /// Launch takes it over again.
    func applicationWillTerminate(_ notification: Notification) {
        if !dev { LocalInbox.shared.stop() }
        for step in QuitStep.plan(dev: dev) {
            switch step {
            case .handBackAreaShortcut:
                NativeShortcuts.restoreOriginal()
            case .log:
                DiagnosticLog.notice("app", "quit")
                DiagnosticLog.flush()
                ActivityLog.record(.quit)
                ActivityLog.flush()
            }
        }
    }

    // MARK: Shortcuts

    /// Registers the capture shortcuts. ⇧⌘4 is Foveo's by default (frozen screen and loupe),
    /// or handed back to macOS if you've turned that off.
    private func applyShortcuts() {
        let keys = HotKeys.shared
        // Without Screen Recording permission Foveo can't freeze the screen, so ⇧⌘4 stays the Mac's
        // (its shots still land on the stack). The permission needs a relaunch, which takes it over.
        let permitted = CGPreflightScreenCaptureAccess()
        let takeOver = AppSettings.takeOverArea && permitted
        if takeOver {
            if NativeShortcuts.areaShortcutEnabled {
                NativeShortcuts.setAreaShortcut(enabled: false)
            }
            keys.register(.four) { CaptureController.shared.start(.area) }
        } else {
            keys.unregister(.four)
            NativeShortcuts.restoreOriginal()
        }
        if AppSettings.isShortcutEnabled(.pin) {
            keys.register(.pin) { CaptureController.shared.start(.area, pin: true) }
        } else {
            keys.unregister(.pin)
        }
        if AppSettings.isShortcutEnabled(.eight) {
            keys.register(.eight) { CaptureController.shared.start(.window) }
        } else {
            keys.unregister(.eight)
        }
        if AppSettings.isShortcutEnabled(.nine) {
            keys.register(.nine) { CaptureController.shared.captureFullScreen() }
        } else {
            keys.unregister(.nine)
        }
        Log.keys.notice("shortcuts.applied area=\(takeOver ? "foveo" : "macos", privacy: .public) permitted=\(permitted)")
    }
}
