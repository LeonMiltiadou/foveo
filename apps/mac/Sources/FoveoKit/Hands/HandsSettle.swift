import AppKit
import ApplicationServices

/// Settles on what the app says changed: an AXObserver on the app, its notifications counted on this
/// thread's run loop. A step is settled once the app has been quiet for a moment (capped).
final class HandsSettle {
    private var observer: AXObserver?
    private var count = 0
    private var last = Date.distantPast
    private var mark = 0
    private let pid: pid_t
    private static let notifications = [
        kAXValueChangedNotification, kAXFocusedUIElementChangedNotification, kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification, kAXTitleChangedNotification, kAXSelectedChildrenChangedNotification,
        "AXSheetCreated", kAXLayoutChangedNotification, kAXMenuOpenedNotification, kAXCreatedNotification,
        kAXSelectedTextChangedNotification,
    ]

    init(pid: pid_t) { self.pid = pid }

    func begin() {
        // The sample form serves Accessibility on this same main thread.
        // As with menu tracking, do not subscribe the app to its own AX
        // notifications. The bounded run-loop wait and readback still apply.
        if pid != getpid(), observer == nil {
            var made: AXObserver?
            let callback: AXObserverCallback = { _, _, _, info in
                guard let info else { return }
                let settle = Unmanaged<HandsSettle>.fromOpaque(info).takeUnretainedValue()
                settle.count += 1
                settle.last = Date()
            }
            if AXObserverCreate(pid, callback, &made) == .success, let made {
                let app = AXUIElementCreateApplication(pid)
                let me = Unmanaged.passUnretained(self).toOpaque()
                for name in Self.notifications { AXObserverAddNotification(made, app, name as CFString, me) }
                CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(made), .defaultMode)
                observer = made
            }
        }
        pump(0)
        mark = count
    }

    var changed: Bool { count > mark }

    private func pump(_ seconds: TimeInterval) {
        CFRunLoopRunInMode(.defaultMode, max(0, seconds), true)
    }

    /// Waits until the app has been quiet for `quiet` seconds, at most a short cap.
    func wait(quiet: TimeInterval, cap: TimeInterval = 0.9) {
        let start = Date()
        let end = start.addingTimeInterval(cap)
        while Date() < end {
            pump(0.01)
            let since = Date().timeIntervalSince(max(last, start))
            if since >= quiet { break }
        }
    }

    func end() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
    }
}
