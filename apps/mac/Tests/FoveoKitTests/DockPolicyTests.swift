import AppKit
import Foundation
import Testing
@testable import FoveoKit

/// A stand-in for the app: records what the controller asks of the Dock, and never touches the real one.
@MainActor
final class SpyApplier: DockPolicyApplier {
    var policy: NSApplication.ActivationPolicy
    var isHidden = false
    var windows: [WindowTraits] = []
    private(set) var set: [NSApplication.ActivationPolicy] = []
    private(set) var broughtForward = 0

    init(policy: NSApplication.ActivationPolicy = .accessory) { self.policy = policy }

    func setPolicy(_ policy: NSApplication.ActivationPolicy) { self.policy = policy; set.append(policy) }
    func bringForward() { broughtForward += 1 }
}

private extension WindowTraits {
    static let studio = WindowTraits(isTitled: true)
    static let editor = WindowTraits(isTitled: true)
    static let settings = WindowTraits(isTitled: true)
    static let welcome = WindowTraits(isTitled: true)
    /// The standard About panel: a plain titled panel at the normal level.
    static let about = WindowTraits(isTitled: true)
    static let minimizedStudio = WindowTraits(isTitled: true, isVisible: false, isMiniaturized: true)
    static let closedStudio = WindowTraits(isTitled: true, isVisible: false)
    static let stack = WindowTraits(isTitled: false, isNonactivating: true)
    static let handsPill = WindowTraits(isTitled: false, isNonactivating: true)
    static let menuBarPopover = WindowTraits(isTitled: false)
    static let sendPopover = WindowTraits(isTitled: false)
    static let captureOverlay = WindowTraits(isTitled: false, isNormalLevel: false)
    static let alert = WindowTraits(isTitled: true, isNormalLevel: false)
}

@MainActor
@Suite struct DockPolicyTests {
    private func controller(_ mode: DockVisibility, windows: [WindowTraits] = [],
                            policy: NSApplication.ActivationPolicy = .accessory,
                            allowed: Bool = true) -> (DockPolicyController, SpyApplier) {
        let spy = SpyApplier(policy: policy)
        spy.windows = windows
        return (DockPolicyController(applier: spy, mode: { mode }, allowed: { allowed }), spy)
    }

    // MARK: Which windows count

    @Test func realWindowsCountAndOverlaysNever() {
        for real in [WindowTraits.studio, .editor, .settings, .welcome, .about] {
            #expect(DockPolicy.countsAsOpen(real))
        }
        for overlay in [WindowTraits.stack, .handsPill, .menuBarPopover, .sendPopover, .captureOverlay, .alert] {
            #expect(!DockPolicy.countsAsOpen(overlay))
        }
        #expect(DockPolicy.countsAsOpen(.minimizedStudio), "a minimized window keeps its Dock icon so you can bring it back")
        #expect(!DockPolicy.countsAsOpen(.closedStudio))
    }

    @Test func traitsReadRealWindows() {
        let titled = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        titled.isReleasedWhenClosed = false
        #expect(DockPolicy.isRealWindow(WindowTraits(titled)))
        let pill = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        pill.isReleasedWhenClosed = false
        #expect(!DockPolicy.isRealWindow(WindowTraits(pill)))
        let overlay = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        overlay.isReleasedWhenClosed = false
        overlay.level = .screenSaver
        #expect(!DockPolicy.isRealWindow(WindowTraits(overlay)))
    }

    // MARK: The pure rule, every mode against every state

    @Test func policyForEveryModeAndWindowState() {
        let states: [(String, [WindowTraits], Bool)] = [
            ("idle", [], false),
            ("overlays only", [.stack, .handsPill, .menuBarPopover, .sendPopover, .captureOverlay], false),
            ("Studio open", [.studio, .stack], true),
            ("Editor open", [.editor], true),
            ("Settings open", [.settings, .stack], true),
            ("Welcome open", [.welcome], true),
            ("minimized", [.minimizedStudio, .stack], true),
            ("last window closed", [.closedStudio, .stack], false),
        ]
        for (name, windows, open) in states {
            #expect(windows.contains(where: DockPolicy.countsAsOpen) == open, "\(name)")
            #expect(DockPolicy.desiredPolicy(mode: .whenWindowOpen, hasOpenWindow: open) == (open ? .regular : .accessory), "\(name)")
            #expect(DockPolicy.desiredPolicy(mode: .menuBarOnly, hasOpenWindow: open) == .accessory, "\(name)")
            #expect(DockPolicy.desiredPolicy(mode: .always, hasOpenWindow: open) == .regular, "\(name)")
        }
    }

    @Test func launchPolicyStartsOutOfTheDockUnlessAlways() {
        #expect(DockPolicy.launchPolicy(mode: .whenWindowOpen) == .accessory)
        #expect(DockPolicy.launchPolicy(mode: .menuBarOnly) == .accessory)
        #expect(DockPolicy.launchPolicy(mode: .always) == .regular)
    }

    // MARK: The controller

    @Test func dynamicModeFollowsTheWindows() {
        let (dock, spy) = controller(.whenWindowOpen)
        dock.refresh()
        #expect(spy.set.isEmpty, "idle in the menu bar: nothing to change")

        spy.windows = [.stack, .handsPill, .menuBarPopover]
        dock.refresh()
        #expect(spy.set.isEmpty, "overlays never bounce the Dock")

        spy.windows = [.studio, .stack]
        dock.refresh(windowOpened: true)
        #expect(spy.set == [.regular])
        #expect(spy.broughtForward == 1, "the window you opened gets focus")

        dock.refresh()
        #expect(spy.set == [.regular], "no repeat call when already regular")

        spy.windows = [.minimizedStudio, .stack]
        dock.refresh()
        #expect(spy.policy == .regular, "minimizing keeps the Dock icon")

        spy.windows = [.closedStudio, .stack]
        dock.refresh()
        #expect(spy.set == [.regular, .accessory], "closing the last window drops back to the menu bar")
        #expect(spy.broughtForward == 1)
    }

    @Test func willShowWindowSwitchesBeforeTheWindowExists() {
        let (dock, spy) = controller(.whenWindowOpen)
        dock.willShowWindow()
        #expect(spy.set == [.regular])
        #expect(spy.broughtForward == 1)
    }

    @Test func menuBarOnlyNeverShowsInTheDock() {
        let (dock, spy) = controller(.menuBarOnly, windows: [.studio, .settings, .editor], policy: .accessory)
        dock.willShowWindow()
        dock.refresh(windowOpened: true)
        #expect(spy.set.isEmpty)
        #expect(spy.policy == .accessory)
    }

    @Test func menuBarOnlyLeavesTheDockWhenChosenWithWindowsOpen() {
        let (dock, spy) = controller(.menuBarOnly, windows: [.studio], policy: .regular)
        dock.refresh()
        #expect(spy.set == [.accessory])
    }

    @Test func alwaysStaysRegularEvenWithNoWindows() {
        let (dock, spy) = controller(.always, policy: .accessory)
        dock.refresh()
        #expect(spy.set == [.regular])
        spy.windows = []
        dock.refresh()
        #expect(spy.set == [.regular], "no windows, still in the Dock")
        #expect(spy.broughtForward == 0, "nothing opened, so nothing steals focus")
    }

    @Test func hiddenAppKeepsItsDockIcon() {
        let (dock, spy) = controller(.whenWindowOpen, windows: [], policy: .regular)
        spy.isHidden = true
        dock.refresh()
        #expect(spy.set.isEmpty, "⌘H must not remove the icon you'd unhide from")
        spy.isHidden = false
        dock.refresh()
        #expect(spy.set == [.accessory])
    }

    @Test func nothingChangesWhenNotAllowed() {
        let (dock, spy) = controller(.always, allowed: false)
        dock.willShowWindow()
        dock.refresh()
        #expect(spy.set.isEmpty)
    }

    @Test func inertOutsideNeverTouchesTheDock() {
        Outside.makeInert()
        let spy = SpyApplier(policy: .accessory)
        spy.windows = [.studio]
        // The default guard: Foveo Dev and the tests are inert.
        let dock = DockPolicyController(applier: spy, mode: { .whenWindowOpen })
        dock.willShowWindow()
        dock.refresh(windowOpened: true)
        #expect(spy.set.isEmpty)
        #expect(spy.broughtForward == 0)
        #expect(Outside.blocked.contains("activation-policy"))
    }

    @Test func shuttingTheLastWindowNeverQuits() {
        let delegate = AppDelegate(dev: true)
        #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }

    @Test func dockPolicyIsAMacStep() {
        #expect(LaunchStep.touchesTheMac.contains(.dockPolicy))
        #expect(LaunchStep.plan(dev: true) == [.stackPanel], "Foveo Dev never starts the Dock policy")
        #expect(LaunchStep.plan(dev: false).contains(.dockPolicy))
    }

    // MARK: The setting

    @Test func settingDefaultsToWhenAWindowIsOpenAndPersists() throws {
        let suite = try TestPreferences.make()
        defer { suite.remove() }
        let defaults = suite.defaults
        AppSettings.registerDefaults(in: defaults)
        #expect(AppSettings.dockVisibility(in: defaults) == .whenWindowOpen)
        #expect(DockVisibility.default == .whenWindowOpen)
        for mode in DockVisibility.allCases {
            defaults.set(mode.rawValue, forKey: DefaultsKey.dockVisibility)
            #expect(AppSettings.dockVisibility(in: defaults) == mode)
        }
        defaults.set("somethingFromTheFuture", forKey: DefaultsKey.dockVisibility)
        #expect(AppSettings.dockVisibility(in: defaults) == .whenWindowOpen, "an unknown saved value falls back")
    }

    @Test func pickerOffersThreeChoicesInOrder() {
        #expect(DockVisibility.allCases.map(\.title) == ["When a window is open", "Menu bar only", "Always"])
    }

    @Test func settingChangeTellsTheApp() throws {
        let saved = AppSettings.dockVisibility
        defer { AppSettings.dockVisibility = saved }
        var posted = 0
        let token = NotificationCenter.default.addObserver(forName: .foveoSettingsChanged, object: nil, queue: nil) { _ in posted += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        let model = SettingsModel()
        model.dockVisibility = .menuBarOnly
        #expect(AppSettings.dockVisibility == .menuBarOnly)
        #expect(posted == 1)
    }
}
