import AppKit
import ServiceManagement
import SwiftUI

/// Foveo › Settings (⌘,). Everything you'd tweak once and forget, kept out of the menu bar menu.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: SettingsWindowController?
    static let size = CGSize(width: 760, height: 514)

    static func showBridge() {
        guard Outside.allows("settings-window") else { return }
        UserDefaults.standard.set(SettingsSection.bridge.rawValue, forKey: DefaultsKey.settingsTab)
        show()
    }

    static func show() {
        guard Outside.allows("settings-window") else { return }
        let controller = shared ?? SettingsWindowController()
        shared = controller
        NSApp.activate()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init() {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        window.title = "Foveo Settings"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(model: SettingsModel()))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    // Discard any unsaved pairing details when Settings closes.
    func windowWillClose(_ notification: Notification) { Self.shared = nil }

    required init?(coder: NSCoder) { fatalError() }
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
    case general, bridge, library, shortcuts, advanced

    var title: String {
        switch self {
        case .general: "General"
        case .bridge: "AI & Chrome"
        case .library: "Library & Cleanup"
        case .shortcuts: "Shortcuts"
        case .advanced: "Advanced"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .bridge: "scope"
        case .library: "square.grid.2x2"
        case .shortcuts: "keyboard"
        case .advanced: "slider.horizontal.3"
        }
    }
}

private struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @AppStorage(DefaultsKey.settingsTab) private var section = SettingsSection.general

    var body: some View {
        SettingsContent(model: model, section: $section)
            .frame(width: SettingsWindowController.size.width, height: SettingsWindowController.size.height)
    }
}

struct SettingsContent: View {
    @ObservedObject var model: SettingsModel
    @Binding var section: SettingsSection
    @State var setup = BridgeSetup()

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                SidebarHeader(title: "Foveo")
                ForEach(SettingsSection.allCases, id: \.self) { option in
                    Button { section = option } label: {
                        HStack(spacing: 9) {
                            Image(systemName: option.symbol).frame(width: 20)
                            Text(option.title)
                            Spacer()
                        }.padding(.horizontal, 11).frame(height: 34)
                            .foregroundStyle(section == option ? FoveoTheme.ink : Color.primary)
                            .background(section == option ? FoveoTheme.cyan.opacity(0.16) : .clear,
                                        in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).padding(.horizontal, 10)
                    .accessibilityAddTraits(section == option ? .isSelected : [])
                }
                Spacer()
            }
            .frame(width: 202).background(Color.primary.opacity(0.035))
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(section.title).font(.title.bold()).padding(.horizontal, 20).padding(.top, 20)
                switch section {
                case .general: general
                case .bridge: BridgeSettingsView(setup: setup)
                case .library: library
                case .shortcuts: shortcuts
                case .advanced: advanced
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .tint(FoveoTheme.ink)
    }

    private static func shrinkLabel(_ seconds: Double) -> String {
        switch seconds {
        case 1: return "After 1 second"
        case 0: return "Never"
        default: return "After \(Int(seconds)) seconds"
        }
    }

    // MARK: General

    private var general: some View {
        Form {
            Section {
                Picker("Shrink the stack", selection: Binding(get: { model.shrinkAfter }, set: { model.shrinkAfter = $0 })) {
                    ForEach(AppSettings.shrinkChoices, id: \.self) { seconds in
                        Text(Self.shrinkLabel(seconds)).tag(seconds)
                    }
                }
                Toggle("Copy new shots to the clipboard", isOn: Binding(get: { model.copyOnCapture }, set: { model.copyOnCapture = $0 }))
            } header: {
                Text("After capture")
            } footer: {
                Text("Click the corner badge to bring the stack back.")
            }

            Section {
                Toggle("Open Foveo when I log in", isOn: $model.openAtLogin)
                Toggle("Show the macOS floating thumbnail too", isOn: Binding(get: { model.nativeThumbnail }, set: { model.nativeThumbnail = $0 }))
            } header: {
                Text("macOS")
            } footer: {
                Text("The macOS thumbnail delays new captures until it disappears.")
            }
        }
        .formStyle(.grouped)
    }

    private var advanced: some View {
        Form {
            Section {
                Toggle("Keep an activity log on this Mac", isOn: $model.activityLog)
                Button("Show Activity Log in Finder") {
                    guard Outside.allows("finder") else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([ActivityLog.fileURL])
                }
                .disabled(!FileManager.default.fileExists(atPath: ActivityLog.fileURL.path))
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("Records the features you use and which app you capture. File names, window titles and image contents stay out of the log. It stays on this Mac.")
            }
            Section {
                Button("Uninstall Foveo…", role: .destructive) { Uninstaller.confirmAndRun() }
            } footer: {
                Text("Restore macOS screenshot settings and keep your captures and annotations.")
            }
        }.formStyle(.grouped)
    }

    // MARK: Library

    private var library: some View {
        Form {
            Section {
                LabeledContent("macOS saves to") {
                    HStack(spacing: 6) {
                        Image(systemName: "folder")
                        Text(displayPath(model.saveFolder)).lineLimit(1).truncationMode(.middle)
                    }
                }
                HStack {
                    if !model.savesToLibrary {
                        Button("Use Foveo Library") { model.useLibrary() }
                    }
                    Button("Choose Folder…") { model.chooseFolder() }
                    Spacer()
                    Button("Show in Finder") { if Outside.allows("finder") { NSWorkspace.shared.open(model.saveFolder) } }
                }
            } header: {
                Text("Where shots go")
            } footer: {
                if ScreenshotPrefs.isSeparateLibrary(model.saveFolder.path) {
                    Text("Foveo saves to Pictures › Foveo and leaves the other library alone. Choose Use Foveo Library to include new macOS screenshots and recordings in the stack.")
                } else {
                    Text("The Foveo Library is Pictures › Foveo. New shots stay at the top level, where cleanup can see them. Shots already in folders stay where they are.")
                }
            }

            Section {
                Picker("Shots you copied, dragged or sent", selection: Binding(get: { model.cleanupUsedDays }, set: { model.cleanupUsedDays = $0 })) {
                    Text("Go 1 day later").tag(1)
                    Text("Go 3 days later").tag(3)
                    Text("Go 7 days later").tag(7)
                    Text("Stay").tag(0)
                }
                Picker("Shots you never used", selection: Binding(get: { model.cleanupUntouchedDays }, set: { model.cleanupUntouchedDays = $0 })) {
                    Text("Go after 7 days").tag(7)
                    Text("Go after 14 days").tag(14)
                    Text("Go after 30 days").tag(30)
                    Text("Stay").tag(0)
                }
                Button("Move Desktop Screenshots Into the Library…") { Library.offerToClearDesktop(store: .shared) }
            } header: {
                Text("Clearing out")
            } footer: {
                Text("Only loose shots at the top of the library go to the Trash. Anything in a folder, anything edited, and anything still on the stack stays. The Trash keeps things for 30 days.")
            }
        }
        .formStyle(.grouped)
        .onAppear { model.saveFolder = ScreenshotPrefs.macOSFolder }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.saveFolder = ScreenshotPrefs.macOSFolder
        }
    }

    // MARK: Shortcuts

    private var shortcuts: some View {
        Form {
            Section("Capture") {
                ForEach(HotKeys.Key.allCases, id: \.self) { key in
                    shortcut(key.label, key.summary)
                }
                Toggle("Use Foveo for \(HotKeys.Key.four.label)", isOn: Binding(get: { model.takeOverArea }, set: { model.takeOverArea = $0 }))
            }
        }
        .formStyle(.grouped)
    }

    private func shortcut(_ keys: String, _ what: String) -> some View {
        LabeledContent(what) {
            Keycap(keys)
        }
    }

    private func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }
}
