import AppKit
import Combine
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

    var dockVisibility: DockVisibility {
        get { AppSettings.dockVisibility }
        set { AppSettings.dockVisibility = newValue; changed("dockVisibility", newValue.rawValue) }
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

/// The Settings tabs inside the Foveo window. Hands is not one of them: it has its own place in the sidebar.
enum SettingsSection: String, CaseIterable {
    case general, shortcuts, connections, library, about

    /// Reads the tab saved by any earlier version of Foveo. The old Hands tab now opens General.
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

    /// The line under the pane's title.
    var summary: String {
        switch self {
        case .general: "Startup, what happens after a capture, and updates"
        case .shortcuts: "The keys that capture from anywhere"
        case .connections: "Your Hub and browser extension"
        case .library: "Where captures are saved and how long they stay"
        case .about: "Version, updates and the setup guide"
        }
    }
}

/// Studio → Settings: the title, the five tabs as one underlined row, then the tab. Lives in the Foveo window,
/// never a window of its own.
struct StudioSettingsPane: View {
    let model: SettingsModel
    let setup: BridgeSetup
    let section: SettingsSection
    let select: (SettingsSection) -> Void

    var body: some View {
        VStack(spacing: 0) {
            StudioPaneHeader(title: "Settings", subtitle: section.summary) { EmptyView() }
            tabs
            Hairline()
            SettingsContent(model: model, section: section, setup: setup)
                .id(section)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(SettingsSection.allCases, id: \.self) { tab($0) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, StudioPaneLayout.inset - 10)
        .background(WindowDragArea())
    }

    private func tab(_ tab: SettingsSection) -> some View {
        let selected = section == tab
        return Button { select(tab) } label: {
            Text(tab.title).font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? FoveoTheme.ink : FoveoTheme.secondary)
                .fixedSize()
                .padding(.horizontal, 10).padding(.top, 4).frame(height: 32)
                .overlay(alignment: .bottom) {
                    Capsule().fill(selected ? FoveoTheme.accent : .clear).frame(height: 2).padding(.horizontal, 8)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel("\(tab.title) settings")
    }
}

/// One Settings tab's contents.
struct SettingsContent: View {
    @ObservedObject var model: SettingsModel
    let section: SettingsSection
    @State var setup = BridgeSetup()
    @ObservedObject var updater: Updater = .shared
    @State private var copiedDiagnostics = false

    init(model: SettingsModel, section: SettingsSection, setup: BridgeSetup? = nil) {
        self.model = model
        self.section = section
        _setup = State(initialValue: setup ?? BridgeSetup())
    }

    var body: some View {
        Group {
            switch section {
            case .general: page { general }
            case .shortcuts: page { shortcuts }
            case .connections: BridgeSettingsView(setup: setup)
            case .library: page { library }
            case .about: about
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .studioChrome(MacChrome.window)
        .onAppear { model.saveFolder = ScreenshotPrefs.macOSFolder }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.saveFolder = ScreenshotPrefs.macOSFolder
        }
    }

    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) { content() }
                .studioReadable()
        }
    }

    private static func shrinkLabel(_ seconds: Double) -> String {
        switch seconds {
        case 1: return "After 1 second"
        case 0: return "Never"
        default: return "After \(Int(seconds)) seconds"
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4).padding(.top, -12)
    }

    private func menu<Value: Hashable>(_ selection: Binding<Value>, _ choices: [(String, Value)]) -> some View {
        Picker("", selection: selection) {
            ForEach(choices, id: \.1) { Text($0.0).tag($0.1) }
        }
        .labelsHidden().pickerStyle(.menu).fixedSize()
    }

    @ViewBuilder
    private var general: some View {
        SettingsGroup("Startup") {
            SettingsToggle("Open at login", isOn: $model.openAtLogin)
            SettingsRow("Show in Dock & ⌘Tab", detail: "Foveo always stays in the menu bar") {
                menu(Binding(get: { model.dockVisibility }, set: { model.dockVisibility = $0 }),
                     DockVisibility.allCases.map { ($0.title, $0) })
            }
        }
        SettingsGroup("After capture") {
            SettingsToggle("Copy image to clipboard",
                           isOn: Binding(get: { model.copyOnCapture }, set: { model.copyOnCapture = $0 }))
            SettingsRow("Shrink the floating stack") {
                menu(Binding(get: { model.shrinkAfter }, set: { model.shrinkAfter = $0 }),
                     AppSettings.shrinkChoices.map { (Self.shrinkLabel($0), $0) })
            }
            SettingsToggle("Hide the macOS floating thumbnail", detail: "Foveo's stack shows new captures instead",
                           isOn: Binding(get: { model.hideNativeThumbnail }, set: { model.hideNativeThumbnail = $0 }))
        }
        SettingsGroup("Updates") {
            SettingsToggle("Check for updates automatically", isOn: Binding(
                get: { updater.automaticallyChecksForUpdates },
                set: { updater.automaticallyChecksForUpdates = $0 }
            ))
            SettingsRow("Foveo \(appVersion)") {
                Button("Check Now") { updater.checkForUpdates() }
                    .buttonStyle(StudioButton(small: true))
                    .disabled(updater.isActive && !updater.canCheckForUpdates)
            }
        }
    }

    @ViewBuilder
    private var shortcuts: some View {
        SettingsGroup("Capture") {
            ForEach(HotKeys.Key.allCases, id: \.self) { key in
                SettingsRow(key.summary, symbol: key.symbol) {
                    HStack(spacing: 12) {
                        Keycap(key.label)
                        Toggle(key.summary, isOn: Binding(get: { model.shortcutEnabled(key) },
                                                          set: { model.setShortcutEnabled(key, $0) }))
                            .toggleStyle(.coral).accessibilityLabel(key.summary)
                    }
                }
            }
        }
        footnote("Turn off any shortcut you’d rather leave to other apps.")
        SettingsGroup("macOS") {
            SettingsToggle("Use Foveo for \(HotKeys.Key.four.label)", detail: "Replaces the macOS area screenshot with Foveo’s",
                           isOn: Binding(get: { model.takeOverArea }, set: { model.takeOverArea = $0 }))
        }
    }

    @ViewBuilder
    private var library: some View {
        SettingsGroup("Captures") {
            SettingsRow("Save captures to") {
                HStack(spacing: 6) {
                    Image(systemName: "folder").foregroundStyle(FoveoTheme.secondary)
                    Text(displayPath(model.saveFolder)).font(MacChrome.mono).foregroundStyle(FoveoTheme.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            HStack(spacing: 8) {
                if !model.savesToLibrary {
                    Button("Use Foveo Folder") { model.useLibrary() }.buttonStyle(StudioButton(small: true))
                }
                Button("Choose Folder…") { model.chooseFolder() }.buttonStyle(StudioButton(small: true))
                Spacer()
                Button("Show in Finder") { if Outside.allows("finder") { NSWorkspace.shared.open(model.saveFolder) } }
                    .buttonStyle(StudioButton(small: true, ghost: true))
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        SettingsGroup("Keep captures") {
            SettingsRow("Copied, dragged or sent") {
                menu(Binding(get: { model.cleanupUsedDays }, set: { model.cleanupUsedDays = $0 }),
                     [("Clear after 1 day", 1), ("Clear after 3 days", 3), ("Clear after 7 days", 7), ("Keep forever", 0)])
            }
            SettingsRow("Never used") {
                menu(Binding(get: { model.cleanupUntouchedDays }, set: { model.cleanupUntouchedDays = $0 }),
                     [("Clear after 7 days", 7), ("Clear after 14 days", 14), ("Clear after 30 days", 30), ("Keep forever", 0)])
            }
        }
        footnote("Loose captures move to the Trash after this. Starred, edited and filed captures stay.")
        SettingsGroup("Desktop") {
            SettingsRow("Screenshots on the Desktop", detail: "Move them into your capture folder") {
                Button("Move…") { Library.offerToClearDesktop(store: .shared) }.buttonStyle(StudioButton(small: true))
            }
        }
    }

    private var about: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            FoveoMark(size: 72)
            VStack(spacing: 4) {
                Text("Foveo").font(.system(size: 22, weight: .semibold))
                Text("Version \(appVersion)").font(.system(size: 12, design: .monospaced)).foregroundStyle(FoveoTheme.secondary)
            }
            Text("Point at it. Pin it. Your agent sees exactly what you mean.")
                .font(.system(size: 13)).foregroundStyle(FoveoTheme.secondary)
            HStack(spacing: 8) {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .buttonStyle(StudioButton(small: true))
                    .disabled(updater.isActive && !updater.canCheckForUpdates)
                Button("Setup Guide…") { WelcomeWindow.show() }
                    .buttonStyle(StudioButton(small: true))
            }
            .padding(.top, 4)
            Spacer(minLength: 0)
            SettingsGroup {
                SettingsRow("Diagnostic logs", detail: "Local only. No tokens, page text, or screenshots.") {
                    HStack(spacing: 8) {
                        Button("Open Logs") { DiagnosticLog.openLogsFolder() }
                            .buttonStyle(StudioButton(small: true))
                        Button(copiedDiagnostics ? "Copied" : "Copy Diagnostics") {
                            DiagnosticLog.copyDiagnosticsToClipboard(
                                appVersion: appVersion,
                                bridgeAddress: setup.saved,
                                hubVersion: setup.hubVersion,
                                handsEnabled: setup.handsEnabled
                            )
                            copiedDiagnostics = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                copiedDiagnostics = false
                            }
                        }
                        .buttonStyle(StudioButton(small: true))
                    }
                }
                SettingsRow("Uninstall Foveo", detail: "Restores macOS screenshot settings and keeps your captures") {
                    Button("Uninstall…", role: .destructive) { Uninstaller.confirmAndRun() }
                        .buttonStyle(StudioButton(small: true))
                }
            }
        }
        .padding(.horizontal, StudioPaneLayout.inset).padding(.vertical, 24)
        .frame(maxWidth: StudioPaneLayout.readableWidth + 2 * StudioPaneLayout.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"
    }

    private func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }
}
