import Carbon

/// The stop backstop while a plan runs: ⌃⌥⌘. stops it even when the takeover tap is unavailable.
/// Registered only while a plan is running, so it never holds a shortcut otherwise.
@MainActor
enum HandsStopHotKey {
    static let id: UInt32 = 0xF0E1
    static let label = "⌃⌥⌘."

    static func register(_ handler: @escaping () -> Void) {
        HotKeys.shared.register(id: id, keyCode: UInt32(kVK_ANSI_Period), modifiers: UInt32(controlKey | optionKey | cmdKey), handler)
    }

    static func unregister() { HotKeys.shared.unregister(id: id) }
}
