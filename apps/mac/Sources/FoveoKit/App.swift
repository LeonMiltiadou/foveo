import AppKit
import ServiceManagement

/// The app's front door. `main.swift` only calls `FoveoApp.run()`, so everything else can live in
/// FoveoKit, where the tests can reach it.
public enum FoveoApp {
    @MainActor
    public static func run() {
        if AppIdentity.current.isDev { return DevCopy.run() }
        // A Dev check that somehow started as the real app must not go on to act like it.
        if CommandLine.arguments.contains("--dev-check") {
            print("--dev-check needs the Foveo Dev bundle (scripts/dev.sh check)")
            exit(2)
        }
        if CommandLine.arguments.contains("--uninstall") {
            Uninstall.run()
            exit(0)
        }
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

/// Undoes everything Foveo changed on this Mac. Called by scripts/uninstall.sh.
@MainActor
enum Uninstall {
    static func run() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
            print("• Removed Foveo from Login Items")
        }
        BridgeSettings.removePairings()
        ScreenshotPrefs.restoreOriginals()
        print("• Put the macOS screenshot settings back the way they were")
        NativeShortcuts.restoreOriginal()
        print("• Gave ⇧⌘4 back to macOS")
    }
}

extension FoveoApp {
    public static func serveDesktop() async throws {
        guard !AppIdentity.current.isDev else { return }
        let client = try BridgeClient(url: BridgeClient.endpoint(BridgeSettings.defaultURL), manualToken: "")
        try await client.verifyLocalBridge()
        while let line = readLine() {
            if let data = try await client.relay(line) {
                try FileHandle.standardOutput.write(contentsOf: data + Data([10]))
            }
        }
    }
}
