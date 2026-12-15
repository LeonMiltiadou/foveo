import AppKit

/// Whether Foveo shows in the Dock and ⌘Tab. It always stays in the menu bar.
enum DockVisibility: String, CaseIterable {
    /// Only while one of Foveo's own windows is open (the default).
    case whenWindowOpen
    /// Never: Studio (with Hands and Settings inside it) and the editors open without a Dock icon.
    case menuBarOnly
    /// Always, like a regular app.
    case always

    static let `default`: DockVisibility = .whenWindowOpen

    var title: String {
        switch self {
        case .whenWindowOpen: "When a window is open"
        case .menuBarOnly: "Menu bar only"
        case .always: "Always"
        }
    }
}

/// What a window is, as far as the Dock is concerned. Plain values, so the rule can be tested without a screen.
struct WindowTraits: Equatable {
    var isTitled: Bool
    /// The stack and the Hands pill are non-activating panels: they float over other apps and never earn a Dock icon.
    var isNonactivating: Bool
    var isNormalLevel: Bool
    var isVisible: Bool
    var isMiniaturized: Bool

    init(isTitled: Bool, isNonactivating: Bool = false, isNormalLevel: Bool = true,
         isVisible: Bool = true, isMiniaturized: Bool = false) {
        self.isTitled = isTitled
        self.isNonactivating = isNonactivating
        self.isNormalLevel = isNormalLevel
        self.isVisible = isVisible
        self.isMiniaturized = isMiniaturized
    }

    @MainActor
    init(_ window: NSWindow) {
        self.init(isTitled: window.styleMask.contains(.titled),
                  isNonactivating: window.styleMask.contains(.nonactivatingPanel),
                  isNormalLevel: window.level == .normal,
                  isVisible: window.isVisible, isMiniaturized: window.isMiniaturized)
    }
}

/// The rules: which windows count, and what policy follows.
enum DockPolicy {
    /// A window you work in: Studio (Hands and Settings live inside it), an editor, Welcome. Not the menu bar
    /// popover, the stack, capture overlays, the Send popover or the Hands pill and brackets, which are borderless
    /// or non-activating, nor alerts, which sit above normal windows.
    static func isRealWindow(_ traits: WindowTraits) -> Bool {
        traits.isTitled && !traits.isNonactivating && traits.isNormalLevel
    }

    /// A real window you can see, or one you minimized (it lives in the Dock, so the Dock icon has to stay).
    static func countsAsOpen(_ traits: WindowTraits) -> Bool {
        isRealWindow(traits) && (traits.isVisible || traits.isMiniaturized)
    }

    static func desiredPolicy(mode: DockVisibility, hasOpenWindow: Bool) -> NSApplication.ActivationPolicy {
        switch mode {
        case .always: .regular
        case .menuBarOnly: .accessory
        case .whenWindowOpen: hasOpenWindow ? .regular : .accessory
        }
    }

    /// The policy to start with, before any window exists.
    static func launchPolicy(mode: DockVisibility) -> NSApplication.ActivationPolicy {
        desiredPolicy(mode: mode, hasOpenWindow: false)
    }
}

/// What the controller needs from the app, so tests can watch it without touching the real Dock.
@MainActor
protocol DockPolicyApplier: AnyObject {
    var policy: NSApplication.ActivationPolicy { get }
    var isHidden: Bool { get }
    var windows: [WindowTraits] { get }
    func setPolicy(_ policy: NSApplication.ActivationPolicy)
    /// After the Dock icon appears: take focus and put the window you were opening in front.
    func bringForward()
}

@MainActor
final class LiveDockApplier: DockPolicyApplier {
    var policy: NSApplication.ActivationPolicy { NSApp.activationPolicy() }
    var isHidden: Bool { NSApp.isHidden }
    var windows: [WindowTraits] { NSApp.windows.map(WindowTraits.init) }

    func setPolicy(_ policy: NSApplication.ActivationPolicy) { NSApp.setActivationPolicy(policy) }

    func bringForward() {
        NSApp.activate()
        // The switch needs a turn of the run loop before the window can take keyboard focus without a second click.
        DispatchQueue.main.async {
            NSApp.activate()
            let real = NSApp.windows.filter { $0.isVisible && DockPolicy.isRealWindow(WindowTraits($0)) }
            let front = real.first(where: \.isKeyWindow) ?? real.first(where: \.isMainWindow) ?? real.first
            front?.makeKeyAndOrderFront(nil)
        }
    }
}

/// Keeps Foveo's Dock and ⌘Tab presence in step with the setting and the windows that are open.
@MainActor
final class DockPolicyController {
    static let shared = DockPolicyController()

    private let applier: DockPolicyApplier
    private let mode: () -> DockVisibility
    private let allowed: () -> Bool
    private var observers: [NSObjectProtocol] = []
    private(set) var changes: [NSApplication.ActivationPolicy] = []

    /// `allowed` is false for Foveo Dev and while `Outside` is inert, so neither ever touches the real Dock.
    init(applier: DockPolicyApplier? = nil, mode: (() -> DockVisibility)? = nil, allowed: (() -> Bool)? = nil) {
        self.applier = applier ?? LiveDockApplier()
        self.mode = mode ?? { AppSettings.dockVisibility }
        self.allowed = allowed ?? { !AppIdentity.current.isDev && Outside.allows("activation-policy") }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// Starts following windows and the setting, and settles on the right policy now.
    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let refreshNow: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didMiniaturizeNotification,
                                               NSWindow.didDeminiaturizeNotification, NSApplication.didUnhideNotification,
                                               .foveoSettingsChanged]
        for name in refreshNow {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                let opened = name == NSWindow.didBecomeKeyNotification
                MainActor.assumeIsolated { self?.refresh(windowOpened: opened) }
            })
        }
        // A closing window is still visible while it closes: look again once it has gone.
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        })
        refresh()
    }

    /// Call just before showing one of Foveo's windows, so the Dock icon is there when the window appears.
    func willShowWindow() {
        refresh(forceOpen: true, windowOpened: true)
        // If the window never appeared after all, the Dock icon goes again.
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    /// Works out the policy and applies it if it changed.
    func refresh(forceOpen: Bool = false, windowOpened: Bool = false) {
        // Hidden with ⌘H: leave things be, or the Dock icon you'd unhide from would vanish.
        guard !applier.isHidden else { return }
        let open = forceOpen || applier.windows.contains(where: DockPolicy.countsAsOpen)
        let target = DockPolicy.desiredPolicy(mode: mode(), hasOpenWindow: open)
        guard target != applier.policy, allowed() else { return }
        applier.setPolicy(target)
        changes.append(target)
        Log.app.info("dock.policy value=\(target == .regular ? "regular" : "accessory", privacy: .public)")
        if target == .regular, windowOpened { applier.bringForward() }
    }
}
