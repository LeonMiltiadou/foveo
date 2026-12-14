import AppKit
import ServiceManagement
import SwiftUI

/// All entry points share Studio's settings pane.
@MainActor
enum SettingsWindowController {
    static let size = CGSize(width: 760, height: 514)
    static func showBridge() { FoveoStudioWindow.show(.settings, section: .connections) }
    static func show() { FoveoStudioWindow.show(.settings) }
}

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
    case connections, preferences

    init(stored rawValue: String) {
        switch rawValue {
        case "bridge", "connections": self = .connections
        case "general", "library", "shortcuts", "advanced", "preferences": self = .preferences
        default: self = .connections
        }
    }

    var title: String {
        switch self {
        case .connections: "Connections"
        case .preferences: "Preferences"
        }
    }

    var symbol: String {
        switch self {
        case .connections: "scope"
        case .preferences: "gearshape"
        }
    }
}

struct SettingsContent: View {
    @ObservedObject var model: SettingsModel
    @Binding var section: SettingsSection
    @State var setup = BridgeSetup()
    @ObservedObject var updater: Updater = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Settings").font(FoveoTheme.title).frame(height: 68)
            HStack(spacing: 4) {
                ForEach(SettingsSection.allCases, id: \.self) { option in
                    Button { section = option } label: {
                        Text(option.title).font(.callout.weight(section == option ? .semibold : .regular))
                            .foregroundStyle(section == option ? FoveoTheme.ink : FoveoTheme.secondary)
                            .lineLimit(1).fixedSize().padding(.horizontal, 12).frame(height: 30)
                    }.buttonStyle(QuietButton(selected: section == option))
                        .accessibilityAddTraits(section == option ? .isSelected : [])
                }
            }.padding(.bottom, 14)
            Hairline()
            Group {
                switch section {
                case .connections: BridgeSettingsView(setup: setup)
                case .preferences: preferences
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: 820, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .studioChrome()
    }

    private static func shrinkLabel(_ seconds: Double) -> String {
        switch seconds {
        case 1: return "After 1 second"
        case 0: return "Never"
        default: return "After \(Int(seconds)) seconds"
        }
    }

    private func settingsSection<Content: View>(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            VStack(spacing: 0) { content() }
                .padding(.horizontal, 16)
                .studioCard()
            if let footer {
                Text(footer).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 12)
            control()
        }.frame(minHeight: 40)
    }

    private var preferences: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                settingsSection("Capture & Stack", footer: "Click the corner badge to bring the stack back.") {
                    row("Shrink the stack") {
                        Picker("", selection: Binding(get: { model.shrinkAfter }, set: { model.shrinkAfter = $0 })) {
                            ForEach(AppSettings.shrinkChoices, id: \.self) { seconds in
                                Text(Self.shrinkLabel(seconds)).tag(seconds)
                            }
                        }.labelsHidden().fixedSize()
                    }
                    Hairline()
                    row("Copy new shots to clipboard") {
                        Toggle("", isOn: Binding(get: { model.copyOnCapture }, set: { model.copyOnCapture = $0 }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    Hairline()
                    row("Use Foveo for \(HotKeys.Key.four.label)") {
                        Toggle("", isOn: Binding(get: { model.takeOverArea }, set: { model.takeOverArea = $0 }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    Hairline()
                    row("Hide macOS floating thumbnail") {
                        Toggle("", isOn: Binding(get: { model.hideNativeThumbnail }, set: { model.hideNativeThumbnail = $0 }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    Hairline()
                    row("Open Foveo when I log in") {
                        Toggle("", isOn: $model.openAtLogin)
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }

                settingsSection("Shortcuts", footer: "Toggle off any global shortcut you want to leave for other apps.") {
                    ForEach(HotKeys.Key.allCases, id: \.self) { key in
                        if key != HotKeys.Key.allCases.first { Hairline() }
                        row(key.summary) {
                            HStack(spacing: 10) {
                                Keycap(key.label)
                                Toggle(key.summary, isOn: Binding(
                                    get: { model.shortcutEnabled(key) },
                                    set: { model.setShortcutEnabled(key, $0) }
                                ))
                                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            }
                        }
                    }
                }

                let libraryFooter = "Loose top-level shots move to Trash after the chosen window. Starred, edited, and folder shots stay."
                settingsSection("Library & Auto-Cleanup", footer: libraryFooter) {
                    row("Save folder") {
                        HStack(spacing: 6) {
                            Image(systemName: "folder").foregroundStyle(.secondary)
                            Text(displayPath(model.saveFolder)).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Hairline()
                    HStack(spacing: 8) {
                        if !model.savesToLibrary {
                            Button("Use Foveo Library") { model.useLibrary() }
                        }
                        Button("Choose Folder…") { model.chooseFolder() }
                        Button("Move Desktop Shots…") { Library.offerToClearDesktop(store: .shared) }
                        Spacer()
                        Button("Show in Finder") { if Outside.allows("finder") { NSWorkspace.shared.open(model.saveFolder) } }
                    }.buttonStyle(StudioButton(small: true)).padding(.vertical, 10)
                    Hairline()
                    row("Copied, dragged, or sent") {
                        Picker("", selection: Binding(get: { model.cleanupUsedDays }, set: { model.cleanupUsedDays = $0 })) {
                            Text("Clear after 1 day").tag(1)
                            Text("Clear after 3 days").tag(3)
                            Text("Clear after 7 days").tag(7)
                            Text("Keep forever").tag(0)
                        }.labelsHidden().fixedSize()
                    }
                    Hairline()
                    row("Never used") {
                        Picker("", selection: Binding(get: { model.cleanupUntouchedDays }, set: { model.cleanupUntouchedDays = $0 })) {
                            Text("Clear after 7 days").tag(7)
                            Text("Clear after 14 days").tag(14)
                            Text("Clear after 30 days").tag(30)
                            Text("Keep forever").tag(0)
                        }.labelsHidden().fixedSize()
                    }
                }

                settingsSection("Updates") {
                    row("Automatically check for updates") {
                        Toggle("", isOn: Binding(
                            get: { updater.automaticallyChecksForUpdates },
                            set: { updater.automaticallyChecksForUpdates = $0 }
                        ))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    Hairline()
                    row("Version \(appVersion)") {
                        Button("Check for Updates") { updater.checkForUpdates() }
                            .buttonStyle(StudioButton(small: true))
                            .disabled(updater.isActive && !updater.canCheckForUpdates)
                    }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Uninstall Foveo").fontWeight(.medium)
                        Text("Restores macOS screenshot settings and keeps your captures.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Uninstall…", role: .destructive) { Uninstaller.confirmAndRun() }
                        .buttonStyle(StudioButton(small: true))
                }.padding(.horizontal, 16).padding(.vertical, 12).studioCard()
            }.padding(.vertical, 16).padding(.horizontal, 1)
        }
        .onAppear { model.saveFolder = ScreenshotPrefs.macOSFolder }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.saveFolder = ScreenshotPrefs.macOSFolder
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    private func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }
}
