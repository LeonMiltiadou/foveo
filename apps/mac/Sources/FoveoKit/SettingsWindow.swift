import AppKit
import ServiceManagement
import SwiftUI

/// Foveo › Settings (⌘,). Everything you'd tweak once and forget, kept out of the menu bar menu.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: SettingsWindowController?
    static let size = CGSize(width: 520, height: 490)

    static func showBridge() {
        UserDefaults.standard.set("bridge", forKey: DefaultsKey.settingsTab)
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

private struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    /// Reopens on the tab you last looked at.
    @AppStorage(DefaultsKey.settingsTab) private var tab = "general"

    var body: some View {
        TabView(selection: $tab) {
            general.tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            library.tabItem { Label("Library", systemImage: "folder") }.tag("library")
            BridgeSettingsView().tabItem { Label("Connect AI", systemImage: "scope") }.tag("bridge")
            shortcuts.tabItem { Label("Shortcuts", systemImage: "keyboard") }.tag("shortcuts")
        }
        .frame(width: SettingsWindowController.size.width, height: SettingsWindowController.size.height)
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
            } footer: {
                Text("When idle, the stack shrinks into a little box in its corner. Click it to open the stack again.")
            }

            Section {
                Toggle("Keep an activity log on this Mac", isOn: Binding(get: { model.activityLog }, set: { model.activityLog = $0 }))
                Button("Show Activity Log in Finder") { NSWorkspace.shared.activateFileViewerSelecting([ActivityLog.fileURL]) }
                    .disabled(!FileManager.default.fileExists(atPath: ActivityLog.fileURL.path))
            } footer: {
                Text("Notes which features you use and how (a key, a button, a menu), and which app each shot was taken in, so Foveo can be tuned to how you really work. Never file names, window titles or anything in your shots, and it never leaves this Mac.")
            }

            Section {
                Toggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: { model.openAtLogin = $0 }))
                Toggle("Show the macOS floating thumbnail too", isOn: Binding(get: { model.nativeThumbnail }, set: { model.nativeThumbnail = $0 }))
            } footer: {
                Text("Leave the macOS thumbnail off: with it on, macOS waits for its own preview to vanish before saving, so shots reach the stack late.")
            }
        }
        .formStyle(.grouped)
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
                    Button("Show in Finder") { NSWorkspace.shared.open(model.saveFolder) }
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
            Text(keys)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
        }
    }

    private func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }
}
