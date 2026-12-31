import AppKit
import ApplicationServices

/// Notifications wake a read of the bound control. They are never themselves
/// evidence. Each step owns one observer and one monotonic readback deadline.
final class HandsSettle {
    private var observer: AXObserver?
    private var count = 0
    private var last: TimeInterval = 0
    private var mark = 0
    private let pid: pid_t
    private static let notifications = [
        kAXValueChangedNotification, kAXFocusedUIElementChangedNotification, kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification, kAXTitleChangedNotification, kAXSelectedChildrenChangedNotification,
        "AXSheetCreated", kAXLayoutChangedNotification, kAXMenuOpenedNotification, kAXCreatedNotification,
        kAXSelectedTextChangedNotification,
    ]

    init(pid: pid_t) { self.pid = pid }

    private var deadline = ProcessInfo.processInfo.systemUptime
    private var active: () -> Bool = { true }
    private(set) var planEnd: TimeInterval = .infinity

    var remaining: TimeInterval { max(0, planEnd - ProcessInfo.processInfo.systemUptime) }
    var expired: Bool { ProcessInfo.processInfo.systemUptime >= planEnd }

    func begin(target: AXUIElement? = nil, window: AXUIElement? = nil, page: AXUIElement? = nil, long: Bool = false, expires: TimeInterval = .infinity,
               active: @escaping () -> Bool = { true }) {
        end()
        self.active = active
        planEnd = expires
        deadline = min(expires, ProcessInfo.processInfo.systemUptime + (long ? 1.5 : 0.3))
        // The sample form serves Accessibility on this same main thread.
        // As with menu tracking, do not subscribe the app to its own AX
        // notifications. The bounded run-loop wait and readback still apply.
        if pid != getpid(), observer == nil {
            var made: AXObserver?
            let callback: AXObserverCallback = { _, _, _, info in
                guard let info else { return }
                let settle = Unmanaged<HandsSettle>.fromOpaque(info).takeUnretainedValue()
                settle.count += 1
                settle.last = ProcessInfo.processInfo.systemUptime
            }
            if AXObserverCreate(pid, callback, &made) == .success, let made {
                let app = AXUIElementCreateApplication(pid)
                let me = Unmanaged.passUnretained(self).toOpaque()
                for name in Self.notifications {
                    AXObserverAddNotification(made, target ?? app, name as CFString, me)
                }
                if let target, let links = HandsAX.attribute(target, "AXLinkedUIElements") as? [AXUIElement],
                   links.count == 1, let linked = links.first {
                    AXObserverAddNotification(made, linked, kAXValueChangedNotification as CFString, me)
                    if let item = HandsAX.node(linked), item.axRole != "AXStaticText",
                       item.children.count == 1, let child = item.children.first {
                        AXObserverAddNotification(made, child, kAXValueChangedNotification as CFString, me)
                    }
                }
                if let page, target.map({ !CFEqual(page, $0) }) ?? true {
                    for name in [kAXLayoutChangedNotification, kAXCreatedNotification, kAXUIElementDestroyedNotification,
                                 kAXTitleChangedNotification, "AXChildrenChanged", "AXLoadComplete"] {
                        AXObserverAddNotification(made, page, name as CFString, me)
                    }
                }
                if let page, let target, !CFEqual(page, target) {
                    // Observe immediate web containers (such as a label and enclosing form/section
                    // group) so DOM replacements inside this page wake settle without subscribing
                    // app-wide to unrelated sibling windows.
                    var container = HandsAX.parent(target)
                    for _ in 0..<2 {
                        guard let current = container, !CFEqual(current, page),
                              window.map({ !CFEqual(current, $0) }) ?? true else { break }
                        for name in [kAXLayoutChangedNotification, "AXChildrenChanged", kAXUIElementDestroyedNotification] {
                            AXObserverAddNotification(made, current, name as CFString, me)
                        }
                        container = HandsAX.parent(current)
                    }
                }
                if let window {
                    AXObserverAddNotification(made, window, "AXSheetCreated" as CFString, me)
                    if page != nil {
                        AXObserverAddNotification(made, window, kAXTitleChangedNotification as CFString, me)
                    }
                }
                CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(made), .defaultMode)
                observer = made
            }
        }
        pump(0)
        mark = count
    }

    var changed: Bool { count > mark }
    var events: Int { count }

    private func pump(_ seconds: TimeInterval) {
        CFRunLoopRunInMode(.defaultMode, max(0, seconds), true)
    }

    /// Waits until the app has been quiet for `quiet` seconds, at most a short cap.
    /// Returns `true` when the quiet interval completes at or before the cap and plan deadline.
    @discardableResult
    func wait(quiet: TimeInterval, cap: TimeInterval = 0.9) -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        let end = min(start + cap, planEnd)
        while active() {
            let remaining = end - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return false }
            pump(min(0.01, remaining))
            let now = ProcessInfo.processInfo.systemUptime
            let quietAt = max(last, start) + quiet
            if active(), now >= quietAt, quietAt <= end { return true }
        }
        return false
    }

    /// Read immediately, on wake, and once at the deadline in case AX
    /// coalesced or dropped notifications. No dispatch closure is retained.
    func reconcile(_ read: () -> String?) -> String? {
        while active(), ProcessInfo.processInfo.systemUptime < planEnd {
            if let evidence = read() { return evidence }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return active() ? read() : nil }
            pump(min(remaining, 0.025))
        }
        return nil
    }

    func end() {
        active = { true }
        planEnd = .infinity
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
    }
}
