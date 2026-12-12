import AppKit
import ServiceManagement

/// The app's front door. `main.swift` only calls `StacklingApp.run()`, so everything else can live in
/// StacklingKit, where the tests can reach it.
public enum StacklingApp {
    @MainActor
    public static func run() {
        if AppIdentity.current.isDev { return DevCopy.run() }
        // A Dev check that somehow started as the real app must not go on to act like it.
        if CommandLine.arguments.contains("--dev-check") {
            print("--dev-check needs the Stackling Dev bundle (scripts/dev.sh check)")
            exit(2)
        }
        if CommandLine.arguments.contains("--uninstall") {
            Uninstall.run()
            exit(0)
        }
        RenameMigration.runIfNeeded()
        AppSettings.registerDefaults()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        Log.app.info("launch version=\(version, privacy: .public)")
        ActivityLog.recordLaunch(version: version)
        app.run()
    }
}

/// Undoes everything Stackling changed on this Mac. Called by scripts/uninstall.sh.
@MainActor
enum Uninstall {
    static func run() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
            print("• Removed Stackling from Login Items")
        }
        ScreenshotPrefs.restoreOriginals()
        print("• Put the macOS screenshot settings back the way they were")
        NativeShortcuts.restoreOriginal()
        print("• Gave ⇧⌘4 back to macOS")
    }
}
