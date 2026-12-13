import AppKit
import ServiceManagement
import SwiftUI

/// All entry points share Studio's settings pane.
@MainActor
enum SettingsWindowController {
    static let size = CGSize(width: 760, height: 514)
    static func showBridge() { FoveoStudioWindow.show(.settings, section: .bridge) }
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

    var activityLog: Bool {
        get { UserDefaults.standard.bool(forKey: DefaultsKey.activityLog) }
        set { UserDefaults.standard.set(newValue, forKey: DefaultsKey.activityLog); changed("activityLog", newValue) }
    }

    var takeOverArea: Bool {
        get { AppSettings.takeOverArea }
        set { AppSettings.takeOverArea = newValue; changed("takeOverArea", newValue) }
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

    var nativeThumbnail: Bool {
        get { ScreenshotPrefs.nativeThumbnailEnabled }
        set {
            ScreenshotPrefs.setNativeThumbnail(newValue)
            AppSettings.keepNativeThumbnail = newValue
            changed("nativeThumbnail", newValue)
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
        panel.directoryURL = ScreenshotPrefs.captureFolder(for: saveFolder)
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
    case bridge, general, library

    init(stored rawValue: String) {
        switch rawValue {
        case "shortcuts", "advanced": self = .general
        default: self = Self(rawValue: rawValue) ?? .bridge
        }
    }

    var title: String {
        switch self {
        case .bridge: "AI & Chrome"
        case .general: "General"
        case .library: "Library"
        }
    }

    var symbol: String {
        switch self {
        case .bridge: "scope"
        case .general: "gearshape"
        case .library: "square.grid.2x2"
        }
    }
}

struct SettingsContent: View {
    @ObservedObject var model: SettingsModel
    @Binding var section: SettingsSection
    @State var setup = BridgeSetup()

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
                case .bridge: BridgeSettingsView(setup: setup)
                case .general: general
                case .library: library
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

    // MARK: General

    private var general: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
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
                }

                settingsSection("Shortcuts") {
                    ForEach(HotKeys.Key.allCases, id: \.self) { key in
                        if key != HotKeys.Key.allCases.first { Hairline() }
                        row(key.summary) { Keycap(key.label) }
                    }
                }

                settingsSection("System", footer: "The macOS thumbnail delays new captures until it disappears.") {
                    row("Open Foveo when I log in") {
                        Toggle("", isOn: $model.openAtLogin)
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    Hairline()
                    row("Show the macOS floating thumbnail") {
                        Toggle("", isOn: Binding(get: { model.nativeThumbnail }, set: { model.nativeThumbnail = $0 }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                    Hairline()
                    row("Keep a local activity log") {
                        HStack(spacing: 10) {
                            if FileManager.default.fileExists(atPath: ActivityLog.fileURL.path) {
                                Button("Show in Finder") {
                                    guard Outside.allows("finder") else { return }
                                    NSWorkspace.shared.activateFileViewerSelecting([ActivityLog.fileURL])
                                }.buttonStyle(StudioButton(small: true))
                            }
                            Toggle("", isOn: $model.activityLog)
                                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        }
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
    }

    // MARK: Library

    private var library: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                let saveFooter = ScreenshotPrefs.isSeparateLibrary(model.saveFolder.path)
                    ? "Foveo saves to Pictures › Foveo. Choose Use Foveo Library to include macOS screenshots in the stack."
                    : "New shots save here. Shots inside subfolders are never cleared."
                settingsSection("Save folder", footer: saveFooter) {
                    row("macOS saves to") {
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
                        Spacer()
                        Button("Show in Finder") { if Outside.allows("finder") { NSWorkspace.shared.open(model.saveFolder) } }
                    }.buttonStyle(StudioButton(small: true)).padding(.vertical, 10)
                }

                settingsSection("Auto-cleanup", footer: "Moves loose top-level shots to Trash. Starred, edited, and folder shots stay.") {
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
                    Hairline()
                    HStack {
                        Button("Move Desktop Screenshots Into Library…") { Library.offerToClearDesktop(store: .shared) }
                            .buttonStyle(StudioButton(small: true))
                        Spacer()
                    }.padding(.vertical, 10)
                }
            }.padding(.vertical, 20).padding(.horizontal, 1)
        }
        .onAppear { model.saveFolder = ScreenshotPrefs.macOSFolder }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.saveFolder = ScreenshotPrefs.macOSFolder
        }
    }

    private func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }
}
