import Foundation

/// Every UserDefaults key Foveo uses, in one place.
enum DefaultsKey {
    /// Keep a private, on-this-Mac diary of what you use (see `ActivityLog`).
    static let activityLog = "activityLog"
    static let shrinkDelay = "fadeDelay"            // stored under its old name so existing choices carry over
    static let copyOnCapture = "copyOnCapture"
    /// Days before an untouched loose shot is cleared (the key predates "used" shots having their own).
    static let tidyAfterDays = "tidyAfterDays"
    static let cleanupUsedDays = "cleanupUsedDays"
    static let takeOverArea = "takeOverArea"
    static let disabledShortcuts = "disabledShortcuts"
    static let keepNativeThumbnail = "leaveNativeThumbnail"
    static let welcomed = "welcomed.v2"
    static let libraryAdopted = "library.adopted"
    static let askedScreenRecording = "askedScreenRecording"
    static let stackShots = "stack.shots"
    static let stackRecent = "stack.recent"
    static let settingsTab = "settings.tab"
    static let dockVisibility = "dockVisibility"
    static let dismissedLargeFiles = "largeFileNotice.dismissed"

    /// Where we keep a system setting's value from before Foveo first changed it.
    static func original(_ name: String) -> String { "original.\(name)" }
}

/// Foveo's own settings. System settings it changes live in `ScreenshotPrefs` and `NativeShortcuts`.
enum AppSettings {
    private static var d: UserDefaults { .standard }

    /// Defaults for settings that aren't simply false or zero. Takes a store so tests can use a throwaway one.
    static func registerDefaults(in defaults: UserDefaults = .standard) {
        defaults.register(defaults: [
            DefaultsKey.shrinkDelay: 10.0,
            DefaultsKey.tidyAfterDays: 14,
            DefaultsKey.cleanupUsedDays: 3,
            DefaultsKey.takeOverArea: false,
            DefaultsKey.dockVisibility: DockVisibility.default.rawValue,
        ])
    }

    /// Seconds the Shrink picker offers. 0 means never. The registered default is 10; a saved choice stays.
    static let shrinkChoices: [Double] = [1, 2, 5, 10, 0]

    /// Seconds of quiet before the stack shrinks into a little box. 0 means never.
    static var shrinkDelay: Double {
        get { d.double(forKey: DefaultsKey.shrinkDelay) }
        set { d.set(newValue, forKey: DefaultsKey.shrinkDelay) }
    }

    /// Also put every new capture on the clipboard.
    static var copyOnCapture: Bool {
        get { d.bool(forKey: DefaultsKey.copyOnCapture) }
        set { d.set(newValue, forKey: DefaultsKey.copyOnCapture) }
    }

    /// Days before loose captures in the inbox get tidied away. 0 means never.
    /// Days before a loose shot you never used is cleared. 0 means never.
    static var cleanupUntouchedDays: Int {
        get { d.integer(forKey: DefaultsKey.tidyAfterDays) }
        set { d.set(newValue, forKey: DefaultsKey.tidyAfterDays) }
    }

    /// Days after its last copy or drag before a loose shot is cleared. 0 means never.
    static var cleanupUsedDays: Int {
        get { d.integer(forKey: DefaultsKey.cleanupUsedDays) }
        set { d.set(newValue, forKey: DefaultsKey.cleanupUsedDays) }
    }

    /// Foveo handles ⇧⌘4 (frozen screen, loupe) instead of macOS.
    static var takeOverArea: Bool {
        get { d.bool(forKey: DefaultsKey.takeOverArea) }
        set { d.set(newValue, forKey: DefaultsKey.takeOverArea) }
    }

    /// When Foveo shows in the Dock and ⌘Tab. An unknown saved value falls back to the default.
    static var dockVisibility: DockVisibility {
        get { dockVisibility(in: d) }
        set { d.set(newValue.rawValue, forKey: DefaultsKey.dockVisibility) }
    }

    static func dockVisibility(in defaults: UserDefaults) -> DockVisibility {
        defaults.string(forKey: DefaultsKey.dockVisibility).flatMap(DockVisibility.init(rawValue:)) ?? .default
    }

    static func isShortcutEnabled(_ key: HotKeys.Key, in defaults: UserDefaults = .standard) -> Bool {
        if key == .four { return defaults.bool(forKey: DefaultsKey.takeOverArea) }
        let disabled = Set(defaults.stringArray(forKey: DefaultsKey.disabledShortcuts) ?? [])
        return !disabled.contains(key.storageKey)
    }

    static func setShortcutEnabled(_ key: HotKeys.Key, _ enabled: Bool, in defaults: UserDefaults = .standard) {
        if key == .four {
            defaults.set(enabled, forKey: DefaultsKey.takeOverArea)
            return
        }
        var disabled = Set(defaults.stringArray(forKey: DefaultsKey.disabledShortcuts) ?? [])
        if enabled { disabled.remove(key.storageKey) } else { disabled.insert(key.storageKey) }
        defaults.set(disabled.sorted(), forKey: DefaultsKey.disabledShortcuts)
    }

    /// You turned the macOS floating thumbnail back on, so don't switch it off at launch.
    static var keepNativeThumbnail: Bool {
        get { d.bool(forKey: DefaultsKey.keepNativeThumbnail) }
        set { d.set(newValue, forKey: DefaultsKey.keepNativeThumbnail) }
    }

    /// The setup guide has been shown, so later launches stay quiet.
    static var hasSeenWelcome: Bool {
        get { d.bool(forKey: DefaultsKey.welcomed) }
        set { d.set(newValue, forKey: DefaultsKey.welcomed) }
    }

    /// The one-time switch from saving on the Desktop to the library has been considered.
    static var libraryAdopted: Bool {
        get { d.bool(forKey: DefaultsKey.libraryAdopted) }
        set { d.set(newValue, forKey: DefaultsKey.libraryAdopted) }
    }
}
