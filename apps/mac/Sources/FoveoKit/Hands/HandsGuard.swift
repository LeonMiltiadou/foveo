import AppKit
import Carbon

/// What Hands never touches, and what it asks about first. No setting, decision or mode turns off a
/// hard stop; ask-first apps need the person's Allow in the pill once per session.
enum HandsGuard {
    /// Login window, SecurityAgent, authentication and permission prompts.
    static let systemSecurity: Set<String> = [
        "com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent",
        "com.apple.coreautha", "com.apple.CoreAuthUI", "com.apple.UserNotificationCenter", "com.apple.tccd",
        "com.apple.ScreenSaver.Engine", "com.apple.ScreenContinuity",
    ]

    static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "dev.warp.Warp",
        "com.github.wez.wezterm", "org.alacritty", "io.alacritty",
    ]

    static let passwordManagers: Set<String> = [
        "com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "com.lastpass.LastPass", "com.dashlane.dashlanephonefinal", "org.keepassxc.keepassxc",
        "in.sinew.Enpass-Desktop", "com.apple.systempreferences", "com.apple.Settings",
    ]

    /// Panes of System Settings that are hard stops even though the app itself is only ask-first.
    static let privatePanes = ["privacy", "security", "password", "touch id", "login items", "users & groups", "lock screen"]

    enum Stop: String {
        case secureInput = "secure_input"
        case secureField = "secure_field"
        case systemSecurity = "system_security"
        case foveo = "foveo_ui"
        case browser = "browser_window"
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

    /// A hard stop for this window, or nil.
    static func stop(pid: pid_t, window: CGWindowID, title: String) -> Stop? {
        let bundle = HandsWindows.bundleID(pid)
        if pid == getpid() || bundle.hasPrefix("io.github.leonmiltiadou.foveo") {
            return isOwnAllowed(window) ? nil : .foveo
        }
        if systemSecurity.contains(bundle) { return .systemSecurity }
        if HandsWindows.browsers.contains(bundle) { return .browser }
        if ["com.apple.systempreferences", "com.apple.Settings"].contains(bundle) {
            let lower = title.lowercased()
            if privatePanes.contains(where: lower.contains) { return .systemSecurity }
        }
        return nil
    }

    static func askFirst(pid: pid_t) -> Bool {
        let bundle = HandsWindows.bundleID(pid)
        return terminals.contains(bundle) || passwordManagers.contains(bundle)
    }

    static let text: [Stop: String] = [
        .secureInput: "Secure typing is on (a password prompt is open). Foveo hands it to the person and never types there.",
        .secureField: "That is a password field. Foveo hands it to the person and never types there.",
        .systemSecurity: "Hands never acts on the login window, security prompts or privacy settings.",
        .foveo: "That window is part of Foveo itself.",
        .browser: "Chrome windows are driven by Foveo for Chrome. Use a tab: target from hands_status.",
    ]
}
