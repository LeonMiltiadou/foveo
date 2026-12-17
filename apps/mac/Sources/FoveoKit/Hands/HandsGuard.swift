import AppKit
import Carbon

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
        case passwordManager = "password_manager"
    }

    static var secureInputOn: Bool { IsSecureEventInputEnabled() }

    /// Window numbers of Foveo's own windows Hands may drive: only the "Try it on a sample" rehearsal and
    /// the HandsLab test fixture. Main thread only.
    nonisolated(unsafe) static var ownAllowed = Set<CGWindowID>()
    private static let allowLock = NSLock()

    static func allowOwn(_ id: CGWindowID, _ allowed: Bool) {
        allowLock.withLock { if allowed { ownAllowed.insert(id) } else { ownAllowed.remove(id) } }
    }

    static func isOwnAllowed(_ id: CGWindowID) -> Bool { allowLock.withLock { ownAllowed.contains(id) } }

    static func isFoveo(_ bundle: String) -> Bool { bundle.hasPrefix("io.github.leonmiltiadou.foveo") }

    /// A hard stop for this window, or nil. Chrome windows belong to Foveo for Chrome while it is connected
    /// (`chromeHands`). Without it, and in every other Chromium browser (Dia, Arc, Edge, Brave), they are ordinary
    /// Mac windows, so an agent is never blind.
    static func stop(pid: pid_t, window: CGWindowID, title: String, chromeHands: Bool) -> Stop? {
        stop(bundle: HandsWindows.bundleID(pid), own: pid == getpid(), window: window, title: title, chromeHands: chromeHands)
    }

    static func stop(bundle: String, own: Bool, window: CGWindowID, title: String, chromeHands: Bool) -> Stop? {
        if own || isFoveo(bundle) {
            return isOwnAllowed(window) ? nil : .foveo
        }
        if systemSecurity.contains(bundle) { return .systemSecurity }
        if passwordManagers.contains(bundle) { return .passwordManager }
        if chromeHands, HandsWindows.chromeBrowsers.contains(bundle) { return .browser }
        if systemSettings.contains(bundle) {
            let lower = title.lowercased()
            if privatePanes.contains(where: lower.contains) { return .systemSecurity }
        }
        return nil
    }

    /// A hard stop for an app before Foveo opens it: Foveo itself, the login window, security prompts and
    /// password managers.
    static func stop(app bundle: String) -> Stop? {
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

    static let text: [Stop: String] = [
        .secureInput: "Secure typing is on (a password prompt is open). Foveo hands it to the person and never types there.",
        .secureField: "That is a password field. Foveo hands it to the person and never types there.",
        .systemSecurity: "Hands never acts on the login window, security prompts or privacy settings.",
        .foveo: "That window is part of Foveo itself.",
        .browser: "Chrome windows are driven by Foveo for Chrome. Use a tab: target from hands_status.",
        .passwordManager: "Hands never drives a password manager or Keychain Access. The person uses it.",
    ]
}
