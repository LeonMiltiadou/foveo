import AppKit
import ServiceManagement
import SwiftUI

extension Notification.Name {
    /// Posted when a setting changes that the app has to act on (shortcuts, the stack's timing).
    static let foveoSettingsChanged = Notification.Name("FoveoSettingsChanged")
}

/// Settings that need something to happen when they change, not just a stored value.
@MainActor
final class SettingsModel: ObservableObject {
    @Published var saveFolder = ScreenshotPrefs.macOSFolder

    var shrinkAfter: Double {
        get { AppSettings.shrinkDelay }
        set { AppSettings.shrinkDelay = newValue; changed("shrinkDelay", newValue) }
    }

    var copyOnCapture: Bool {
        get { AppSettings.copyOnCapture }
        set { AppSettings.copyOnCapture = newValue; changed("copyOnCapture", newValue) }
    }

    var takeOverArea: Bool {
        get { AppSettings.takeOverArea }
        set { AppSettings.takeOverArea = newValue; changed("takeOverArea", newValue) }
    }

    var hideNativeThumbnail: Bool {
        get { !ScreenshotPrefs.nativeThumbnailEnabled }
        set {
            ScreenshotPrefs.setNativeThumbnail(!newValue)
            AppSettings.keepNativeThumbnail = !newValue
            changed("hideNativeThumbnail", newValue)
        }
    }

    func shortcutEnabled(_ key: HotKeys.Key) -> Bool {
        AppSettings.isShortcutEnabled(key)
    }

    func setShortcutEnabled(_ key: HotKeys.Key, _ enabled: Bool) {
        AppSettings.setShortcutEnabled(key, enabled)
        changed("shortcut.\(key.storageKey)", enabled)
    }

    var openAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                Log.app.error("login-item.failed enabled=\(newValue) error=\(error.localizedDescription, privacy: .public)")
            }
            changed("openAtLogin", newValue)
        }
    }

    var cleanupUsedDays: Int {
        get { AppSettings.cleanupUsedDays }
        set { AppSettings.cleanupUsedDays = newValue; changed("cleanupUsedDays", newValue) }
    }

    var cleanupUntouchedDays: Int {
        get { AppSettings.cleanupUntouchedDays }
        set { AppSettings.cleanupUntouchedDays = newValue; changed("cleanupUntouchedDays", newValue) }
    }

    var savesToLibrary: Bool { saveFolder.standardizedFileURL == Library.root.standardizedFileURL }

    func useLibrary() { setFolder(Library.root) }

    func chooseFolder() {
        guard Outside.allows("choose-folder") else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        panel.directoryURL = saveFolder
        if panel.runModal() == .OK, let url = panel.url { setFolder(url) }
    }

    private func setFolder(_ url: URL) {
        ScreenshotPrefs.setScreenshotFolder(url)
        saveFolder = ScreenshotPrefs.macOSFolder
        changed("saveFolder", saveFolder.path)
    }

    /// Tells the app to act on a changed setting, and logs what changed.
    private func changed(_ name: String, _ value: Any) {
        Log.app.info("setting.changed name=\(name, privacy: .public) value=\(String(describing: value), privacy: .public)")
        // The key's name only: values can be paths or keys.
        ActivityLog.record(.settingChanged, ["name": name])
        objectWillChange.send()
        NotificationCenter.default.post(name: .foveoSettingsChanged, object: nil)
    }
}

enum SettingsSection: String, CaseIterable {
    case general, shortcuts, connections, library, about

    /// Reads the tab saved by any earlier version of Foveo.
    init(stored rawValue: String) {
        switch rawValue {
        case "bridge", "connections": self = .connections
        case "shortcuts": self = .shortcuts
        case "library": self = .library
        case "about": self = .about
        default: self = .general
        }
    }

    var title: String {
        switch self {
        case .general: "General"
        case .shortcuts: "Shortcuts"
        case .connections: "Connections"
        case .library: "Library"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .shortcuts: "command"
        case .connections: "point.3.connected.trianglepath.dotted"
        case .library: "photo.on.rectangle"
        case .about: "info.circle"
        }
    }
}

/// The native Settings window (⌘,): toolbar icon tabs for General, Shortcuts, Connections,
/// Library and About, apart from the main Foveo window.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private(set) static var shared: SettingsWindowController?
    static let size = CGSize(width: 620, height: 600)

    let tabs: SettingsTabs
    private let defaults: UserDefaults

    static func showBridge() { show(.connections) }

    static func show(_ section: SettingsSection? = nil) {
        guard Outside.allows("settings-window") else { return }
        let controller = shared ?? SettingsWindowController()
        shared = controller
        if let section { controller.select(section) }
        NSApp.activate()
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// The tab Settings opens on: the last one you used.
    static func savedSection(_ defaults: UserDefaults = .standard) -> SettingsSection {
        defaults.string(forKey: DefaultsKey.settingsTab).map(SettingsSection.init(stored:)) ?? .general
    }

    init(model: SettingsModel? = nil, setup: BridgeSetup? = nil, defaults: UserDefaults = .standard) {
        let model = model ?? SettingsModel()
        let setup = setup ?? BridgeSetup()
        self.defaults = defaults
        tabs = SettingsTabs(defaults: defaults)
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = [.crossfade, .allowUserInteraction]
        for section in SettingsSection.allCases {
            let host = NSHostingController(rootView: SettingsContent(model: model, section: section, setup: setup)
                .frame(width: Self.size.width, height: Self.size.height))
            host.sizingOptions = []
            host.view.frame = CGRect(origin: .zero, size: Self.size)
            host.preferredContentSize = Self.size
            let item = NSTabViewItem(viewController: host)
            item.label = section.title
            item.identifier = section.rawValue
            item.image = NSImage(systemSymbolName: section.symbol, accessibilityDescription: section.title)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.setContentSize(Self.size)
        super.init(window: window)
        window.delegate = self
        select(Self.savedSection(defaults))
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    var section: SettingsSection {
        SettingsSection.allCases.indices.contains(tabs.selectedTabViewItemIndex)
            ? SettingsSection.allCases[tabs.selectedTabViewItemIndex] : .general
    }

    func select(_ section: SettingsSection) {
        guard let index = SettingsSection.allCases.firstIndex(of: section) else { return }
        tabs.selectedTabViewItemIndex = index
        window?.title = section.title
        defaults.set(section.rawValue, forKey: DefaultsKey.settingsTab)
    }

    func windowWillClose(_ notification: Notification) {
        if Self.shared === self { Self.shared = nil }
    }
}

/// Keeps the window title and the remembered tab in step with the toolbar.
final class SettingsTabs: NSTabViewController {
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let raw = tabViewItem?.identifier as? String, let section = SettingsSection(rawValue: raw) else { return }
        view.window?.title = section.title
        defaults.set(section.rawValue, forKey: DefaultsKey.settingsTab)
    }
}

/// One Settings tab's contents.
struct SettingsContent: View {
    @ObservedObject var model: SettingsModel
    let section: SettingsSection
    @State var setup = BridgeSetup()
    @ObservedObject var updater: Updater = .shared

    init(model: SettingsModel, section: SettingsSection, setup: BridgeSetup? = nil) {
        self.model = model
        self.section = section
        _setup = State(initialValue: setup ?? BridgeSetup())
    }

    var body: some View {
        Group {
            switch section {
            case .general: general
            case .shortcuts: shortcuts
            case .connections: BridgeSettingsView(setup: setup)
            case .library: library
            case .about: about
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .studioChrome()
        .onAppear { model.saveFolder = ScreenshotPrefs.macOSFolder }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.saveFolder = ScreenshotPrefs.macOSFolder
        }
    }

    private static func shrinkLabel(_ seconds: Double) -> String {
        switch seconds {
        case 1: return "After 1 second"
        case 0: return "Never"
        default: return "After \(Int(seconds)) seconds"
        }
    }

    private func toggle(_ title: String, detail: String? = nil, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .toggleStyle(.switch)
    }

    private var general: some View {
        Form {
            Section {
                toggle("Open Foveo when I log in", isOn: $model.openAtLogin)
                toggle("Copy new captures to the clipboard",
                       isOn: Binding(get: { model.copyOnCapture }, set: { model.copyOnCapture = $0 }))
            }
            Section("Floating stack") {
                Picker("Shrink the stack", selection: Binding(get: { model.shrinkAfter }, set: { model.shrinkAfter = $0 })) {
                    ForEach(AppSettings.shrinkChoices, id: \.self) { seconds in
                        Text(Self.shrinkLabel(seconds)).tag(seconds)
                    }
                }
                toggle("Hide the macOS floating thumbnail",
                       isOn: Binding(get: { model.hideNativeThumbnail }, set: { model.hideNativeThumbnail = $0 }))
            }
            Section("Updates") {
                toggle("Check for updates automatically", isOn: Binding(
                    get: { updater.automaticallyChecksForUpdates },
                    set: { updater.automaticallyChecksForUpdates = $0 }
                ))
            }
        }
        .formStyle(.grouped)
    }

    private var shortcuts: some View {
        Form {
            Section {
                ForEach(HotKeys.Key.allCases, id: \.self) { key in
                    Toggle(isOn: Binding(get: { model.shortcutEnabled(key) }, set: { model.setShortcutEnabled(key, $0) })) {
                        HStack(spacing: 10) {
                            Image(systemName: key.symbol).foregroundStyle(.secondary).frame(width: 18)
                            Text(key.summary)
                            Spacer()
                            Keycap(key.label)
                        }
                    }
                    .toggleStyle(.switch)
                    .accessibilityLabel(key.summary)
                }
            } footer: {
                Text("Turn off any shortcut you’d rather leave to other apps.").font(.caption).foregroundStyle(.secondary)
            }
            Section {
                toggle("Use Foveo for \(HotKeys.Key.four.label)", detail: "Replaces the macOS area screenshot with Foveo’s.",
                       isOn: Binding(get: { model.takeOverArea }, set: { model.takeOverArea = $0 }))
            }
        }
        .formStyle(.grouped)
    }

    private var library: some View {
        Form {
            Section("Captures") {
                LabeledContent("Save captures to") {
                    HStack(spacing: 6) {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                        Text(displayPath(model.saveFolder)).lineLimit(1).truncationMode(.middle)
                    }
                }
                HStack(spacing: 8) {
                    if !model.savesToLibrary {
                        Button("Use Foveo Folder") { model.useLibrary() }
                    }
                    Button("Choose Folder…") { model.chooseFolder() }
                    Spacer()
                    Button("Show in Finder") { if Outside.allows("finder") { NSWorkspace.shared.open(model.saveFolder) } }
                }
            }
            Section {
                Picker("Copied, dragged or sent", selection: Binding(get: { model.cleanupUsedDays }, set: { model.cleanupUsedDays = $0 })) {
                    Text("Clear after 1 day").tag(1)
                    Text("Clear after 3 days").tag(3)
                    Text("Clear after 7 days").tag(7)
                    Text("Keep forever").tag(0)
                }
                Picker("Never used", selection: Binding(get: { model.cleanupUntouchedDays }, set: { model.cleanupUntouchedDays = $0 })) {
                    Text("Clear after 7 days").tag(7)
                    Text("Clear after 14 days").tag(14)
                    Text("Clear after 30 days").tag(30)
                    Text("Keep forever").tag(0)
                }
            } header: {
                Text("Keep captures")
            } footer: {
                Text("Loose captures move to the Trash after this. Starred, edited and filed captures stay.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Button("Move Desktop Screenshots…") { Library.offerToClearDesktop(store: .shared) }
            }
        }
        .formStyle(.grouped)
    }

    private var about: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            FoveoMark(size: 72)
            VStack(spacing: 4) {
                Text("Foveo").font(.system(size: 22, weight: .semibold))
                Text("Version \(appVersion)").font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            Text("Point at it. Pin it. Your agent sees exactly what you mean.")
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .buttonStyle(StudioButton(small: true))
                    .disabled(updater.isActive && !updater.canCheckForUpdates)
                Button("Setup Guide…") { WelcomeWindow.show() }
                    .buttonStyle(StudioButton(small: true))
            }
            .padding(.top, 4)
            Spacer(minLength: 0)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Uninstall Foveo").fontWeight(.medium)
                    Text("Restores macOS screenshot settings and keeps your captures.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Uninstall…", role: .destructive) { Uninstaller.confirmAndRun() }
                    .buttonStyle(StudioButton(small: true))
            }
            .padding(.horizontal, 16).padding(.vertical, 12).studioCard()
        }
        .padding(24)
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.1"
    }

    private func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }
}
