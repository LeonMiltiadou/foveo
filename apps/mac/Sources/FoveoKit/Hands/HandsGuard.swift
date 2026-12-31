import AppKit
import Carbon
import IOKit

/// What Hands never touches, and what it asks about first. No setting, decision or mode turns off a
/// hard stop; ask-first apps need the person's Allow in the pill once per session.
enum HandsGuard {
    /// The built-in lists, from the schema's x-rules.guards so both hubs report the same ones in status.
    private static let guards = HandsValidator.rules["guards"] as? JSONObject ?? [:]
    private static func list(_ group: String, _ name: String) -> Set<String> {
        Set(((guards[group] as? JSONObject)?[name] as? [String]) ?? [])
    }

    /// Login window, SecurityAgent, authentication and permission prompts.
    static let systemSecurity = list("hardStopApps", "system_security")
    /// Password managers and Keychain Access: never driven, like a password field.
    static let passwordManagers = list("hardStopApps", "password_managers")

    static let terminals = list("askFirstApps", "terminals")
    static let systemSettings = list("askFirstApps", "system_settings")
    /// Messages, WhatsApp, Mail, Slack and the like: one wrong step sends something in the person's name.
    static let messaging = list("askFirstApps", "messaging_and_mail")

    /// Panes of System Settings that are hard stops even though the app itself is only ask-first.
    static let privatePanes = guards["privateSettingsPanes"] as? [String] ?? []

    enum Stop: String {
        case secureInput = "secure_input"
        case secureField = "secure_field"
        case systemSecurity = "system_security"
        case foveo = "foveo_ui"
        case browser = "browser_window"
        case browserUnavailable = "browser_unavailable"
        case passwordManager = "password_manager"
    }

    static var secureInputOn: Bool { IsSecureEventInputEnabled() }

    /// The application currently holding macOS Secure Event Input, read via public IOKit
    /// (`IOConsoleUsers` -> `kCGSSessionSecureInputPID`) with a frontmost-app fallback.
    struct SecureInputOwner: Equatable, Sendable {
        let pid: pid_t
        let app: String
        let bundle: String
        let inferredFromFrontmost: Bool
    }

    /// Pure parser for the active console user's `kCGSSessionSecureInputPID` from IOKit's
    /// `IOConsoleUsers` property array.
    static func parseSecureInputPID(from consoleUsers: [[String: Any]]) -> pid_t? {
        guard !consoleUsers.isEmpty else { return nil }
        let active = consoleUsers.first(where: { ($0["kCGSessionOnConsoleKey"] as? Bool) == true }) ?? consoleUsers[0]
        if let pid = active["kCGSSessionSecureInputPID"] as? Int, pid > 0 { return pid_t(pid) }
        if let pid = active["kCGSSessionSecureInputPID"] as? NSNumber, pid.int32Value > 0 { return pid_t(pid.int32Value) }
        return nil
    }

    /// Identifies the app holding Secure Event Input via public IOKit (zero subprocesses, zero private APIs).
    /// Falls back to the frontmost running application when IOKit omits or zeroes the PID.
    static func secureInputOwner() -> SecureInputOwner? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        if root != IO_OBJECT_NULL {
            defer { IOObjectRelease(root) }
            if let prop = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [[String: Any]],
               let pid = parseSecureInputPID(from: prop),
               let running = NSRunningApplication(processIdentifier: pid) {
                return SecureInputOwner(
                    pid: pid,
                    app: running.localizedName ?? "another app",
                    bundle: running.bundleIdentifier ?? "",
                    inferredFromFrontmost: false
                )
            }
        }
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        return SecureInputOwner(
            pid: front.processIdentifier,
            app: front.localizedName ?? "another app",
            bundle: front.bundleIdentifier ?? "",
            inferredFromFrontmost: true
        )
    }

    /// Actionable message naming the holding app and how to escape or clear Secure Event Input.
    /// Uses neutral phrasing when the owner was only inferred from the frontmost application.
    static func secureInputDetail(owner: SecureInputOwner?, fallbackApp: String? = nil) -> String {
        let rawApp = owner?.app ?? fallbackApp ?? ""
        let app = HandsAX.clean(rawApp, 60)
        guard !app.isEmpty else { return text[.secureInput] ?? "Secure typing is active." }
        if owner?.inferredFromFrontmost == true {
            return "Secure typing is active on this Mac (frontmost app: \(app), though another app may be holding Secure Event Input). Foveo will not type, click, or take pictures while it is active. Switch away with open <other app>, or ask the person to close any password box or disable Secure Keyboard Entry."
        }
        return "Secure typing is active in \(app) (a password box is focused). Foveo will not type, click, or take pictures in \(app) while it is active. Switch away with open <other app>, or ask the person to click out of the password box in \(app)."
    }

    /// Window numbers of Foveo's own windows Hands may drive: only the "Try it on a sample" rehearsal and
    /// the HandsLab test fixture. Main thread only.
    nonisolated(unsafe) static var ownAllowed = Set<CGWindowID>()
    private static let allowLock = NSLock()

    static func allowOwn(_ id: CGWindowID, _ allowed: Bool) {
        allowLock.withLock { if allowed { ownAllowed.insert(id) } else { ownAllowed.remove(id) } }
    }

    static func isOwnAllowed(_ id: CGWindowID) -> Bool { allowLock.withLock { ownAllowed.contains(id) } }

    static func isFoveo(_ bundle: String) -> Bool { bundle.hasPrefix("io.github.leonmiltiadou.foveo") }

    /// What Hands may do with a browser's windows.
    enum Browsers {
        case allowed
        /// Foveo for Chrome is connected, so Chrome's windows are its alone.
        case chromeTaken
        /// With `clients: driver-only`, no browser yet: tabs cannot stop for the person, and windows are no way round that.
        case refused
    }

    /// A hard stop for this window, or nil. Chrome windows belong to Foveo for Chrome while it is connected
    /// (`chromeTaken`). Without it, and in every other Chromium browser (Dia, Arc, Edge, Brave), they are ordinary
    /// Mac windows, so an agent is never blind.
    static func stop(pid: pid_t, window: CGWindowID, title: String, browsers: Browsers) -> Stop? {
        stop(bundle: HandsWindows.bundleID(pid), own: pid == getpid(), window: window, title: title, browsers: browsers)
    }

    static func stop(bundle: String, own: Bool, window: CGWindowID, title: String, browsers: Browsers) -> Stop? {
        if own || isFoveo(bundle) {
            return isOwnAllowed(window) ? nil : .foveo
        }
        if systemSecurity.contains(bundle) { return .systemSecurity }
        if passwordManagers.contains(bundle) { return .passwordManager }
        switch browsers {
        case .allowed: break
        case .chromeTaken: if HandsWindows.chromeBrowsers.contains(bundle) { return .browser }
        case .refused: if HandsMacExecutor.webBrowsers.contains(bundle) { return .browserUnavailable }
        }
        if systemSettings.contains(bundle) {
            let lower = title.lowercased()
            if privatePanes.contains(where: lower.contains) { return .systemSecurity }
        }
        return nil
    }

    /// A hard stop for an app before Foveo opens it: Foveo itself, the login window, security prompts and
    /// password managers.
    static func stop(app bundle: String, browsers: Browsers = .allowed) -> Stop? {
        if browsers == .refused, HandsMacExecutor.webBrowsers.contains(bundle) { return .browserUnavailable }
        if isFoveo(bundle) || bundle == Bundle.main.bundleIdentifier { return .foveo }
        if systemSecurity.contains(bundle) { return .systemSecurity }
        if passwordManagers.contains(bundle) { return .passwordManager }
        return nil
    }

    static func askFirst(pid: pid_t) -> Bool { askFirst(bundle: HandsWindows.bundleID(pid)) }

    /// Terminals, System Settings, and messaging and mail apps: the person allows them in the pill first.
    static func askFirst(bundle: String) -> Bool {
        terminals.contains(bundle) || systemSettings.contains(bundle) || messaging.contains(bundle)
    }

    /// The pill's reason for an ask-first app, by what kind of app it is.
    static func askFirstWhy(app: String, bundle: String) -> String {
        if messaging.contains(bundle) { return "\(app) can send messages or mail in your name, so it asks first." }
        if systemSettings.contains(bundle) { return "\(app) changes how this Mac works, so it asks first." }
        return "\(app) is a terminal: commands there can change anything, so it asks first."
    }

    static let browserUnavailableText = "Hands cannot use Chrome or another browser in this setup yet, by tab or by window. Do not try again. Use another tool for web pages."

    static let text: [Stop: String] = [
        .secureInput: "Secure typing is on (a password prompt is open). Foveo hands it to the person and never types there.",
        .secureField: "That is a password field. Foveo hands it to the person and never types there.",
        .systemSecurity: "Hands never acts on the login window, security prompts or privacy settings.",
        .foveo: "That window is part of Foveo itself.",
        .browser: "Chrome windows are driven by Foveo for Chrome. Use a tab: target from hands_status.",
        .browserUnavailable: browserUnavailableText,
        .passwordManager: "Hands never drives a password manager or Keychain Access. The person uses it.",
    ]
}
