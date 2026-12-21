import AppKit

/// A small native form Foveo can safely practise on: the "Try it on a sample" rehearsal in Settings, and
/// the fixture the Hands tests drive through real Accessibility. Plain AppKit controls, so the tree is the
/// same one any Mac app exposes. Foveo's own windows are a hard stop everywhere else; this one is allowed
/// only while it is open.
@MainActor
final class HandsLab: NSObject, NSWindowDelegate {
    let window: NSWindow
    let name = NSTextField()
    let email = NSTextField()
    let subscribe = NSButton(checkboxWithTitle: "Subscribe to updates", target: nil, action: nil)
    let plan = NSPopUpButton(frame: .zero, pullsDown: false)
    let save = NSButton(title: "Save", target: nil, action: nil)
    let password = NSSecureTextField()
    let status = NSTextField(labelWithString: "Not saved yet")
    private(set) var saves = 0
    var onClose: (() -> Void)?

    var windowID: CGWindowID { CGWindowID(window.windowNumber) }
    var target: String { "window:\(windowID)" }

    override init() {
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 300), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Hands sample"
        window.isReleasedWhenClosed = false
        window.delegate = self
        name.placeholderString = "Your name"
        name.setAccessibilityLabel("Name")
        email.placeholderString = "you@example.com"
        email.setAccessibilityLabel("Email")
        password.setAccessibilityLabel("Password")
        plan.addItems(withTitles: ["Basic", "Pro", "Team"])
        plan.setAccessibilityLabel("Plan")
        save.bezelStyle = .push
        save.target = self
        save.action = #selector(saved)
        status.setAccessibilityLabel("Status")
        Self.link(save, to: status)

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Name"), name],
            [NSTextField(labelWithString: "Email"), email],
            [NSTextField(labelWithString: "Plan"), plan],
            [NSTextField(labelWithString: "Password"), password],
            [NSGridCell.emptyContentView, subscribe],
            [status, save],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false
        name.widthAnchor.constraint(equalToConstant: 240).isActive = true
        let content = NSView()
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            grid.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        window.contentView = content
    }

    @objc private func saved() {
        saves += 1
        status.stringValue = "Saved \(name.stringValue.isEmpty ? "" : "for \(name.stringValue)")".trimmingCharacters(in: .whitespaces)
    }

    /// Connects a native push button to its status label on both the control and its backing cell.
    /// AppKit exposes the cell in Accessibility and does not forward `setAccessibilityLinkedUIElements` there.
    static func link(_ button: NSButton, to status: NSTextField) {
        let target: Any
        if let unignored = NSAccessibility.unignoredDescendant(of: status) {
            target = unignored
        } else if let cell = status.cell {
            target = cell
        } else {
            target = status
        }
        button.setAccessibilityLinkedUIElements([target])
        button.cell?.setAccessibilityLinkedUIElements([target])
    }

    /// Shows the window without taking focus from the app you are in, and allows Hands on it.
    func show(activate: Bool = false) {
        window.center()
        if activate { window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
        HandsGuard.allowOwn(windowID, true)
    }

    /// True once the system lists this window and serves its Accessibility tree: the earliest Hands can
    /// bind to it. Showing a window and being able to drive it are not the same moment.
    func waitUntilDrivable(timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if HandsWindows.list().contains(where: { $0.id == windowID }),
               HandsWindows.element(for: windowID, pid: getpid()) != nil { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    func close() {
        HandsGuard.allowOwn(windowID, false)
        window.orderOut(nil)
        onClose?()
    }

    func windowWillClose(_ notification: Notification) {
        HandsGuard.allowOwn(windowID, false)
        onClose?()
    }

    /// The rehearsal: a practice plan that fills the form one field at a time, slowly enough to practise
    /// taking over (move the mouse), resuming from the pill, and stopping with Esc twice.
    static func rehearsalPlan(target: String, pause: Int = 900) -> JSONObject {
        [
            "target": target,
            "intent": "Practising on the sample form",
            "finish": "none",
            "steps": [
                ["do": "fill", "target": ["role": "textbox", "name": "Name"], "text": "Ada Lovelace"],
                ["do": "wait", "ms": pause],
                ["do": "fill", "target": ["role": "textbox", "name": "Email"], "text": "ada@example.com"],
                ["do": "wait", "ms": pause],
                ["do": "select", "target": ["role": "combobox", "name": "Plan"], "option": "Pro"],
                ["do": "wait", "ms": pause],
                ["do": "toggle", "target": ["role": "checkbox", "name": "Subscribe to updates"], "on": true],
                ["do": "wait", "ms": pause],
                ["do": "press", "target": ["role": "button", "name": "Save"]],
            ] as [JSONObject],
        ]
    }
}

/// How a rehearsal ended, as Settings words it. Never a bare status code.
struct HandsRehearsalOutcome: Equatable {
    let status: String
    let reason: String

    var message: String {
        switch (status, reason) {
        case ("done", _): return "Done. That is all a plan looks like."
        case ("stopped_by_user", "accessibility_revoked"), (_, "needs_accessibility"):
            return "Foveo needs Accessibility to practise. Turn it on in System Settings, then try again."
        case ("stopped_by_user", _): return "Stopped. Nothing after that step ran."
        case (_, "window_closed"): return "The sample window closed before it finished. Try again."
        case (_, "sample_window"): return "The sample window did not open. Try again."
        case (_, "secure_input"): return "Secure typing is on in another app, so Foveo paused. Close any password prompt and try again."
        case (_, "foveo_ui"), (_, "denied"): return "Foveo was not allowed to use the sample window. Try again."
        case (_, ""): return "The sample stopped early. Try again."
        default: return "The sample stopped early (\(reason.replacingOccurrences(of: "_", with: " "))). Try again."
        }
    }
}

/// Runs the rehearsal straight on the executor (no hub, no agent): the pill, the takeover and the stop
/// work exactly as in a real plan.
@MainActor
final class HandsRehearsal: HandsExecutorSink, @unchecked Sendable {
    private(set) var lab: HandsLab?
    private let executor: HandsMacExecutor
    private let trusted: () -> Bool
    private var previous: HandsExecutorSink?
    var finished: ((HandsRehearsalOutcome) -> Void)?
    /// Milliseconds between fields so there is time to practise taking over.
    var pause = 900

    init(executor: HandsMacExecutor, trusted: @escaping () -> Bool = { AXIsProcessTrusted() }) {
        self.executor = executor
        self.trusted = trusted
    }

    var isRunning: Bool { lab != nil }

    func start() {
        guard lab == nil, Outside.allows("hands-rehearsal") else { return }
        // Without Accessibility there is nothing to practise with: say so, and never open a window that
        // would just sit there.
        guard trusted() else {
            finished?(HandsRehearsalOutcome(status: "error", reason: "needs_accessibility"))
            return
        }
        let lab = HandsLab()
        self.lab = lab
        lab.show(activate: false)
        previous = executor.sink
        executor.sink = self
        // The window only counts once the system lists it and serves its Accessibility tree. Starting the
        // plan any sooner binds to a window that is "not there yet" and ends at once.
        Task { @MainActor [weak self, weak lab] in
            guard let self, let lab, self.lab === lab else { return }
            guard await lab.waitUntilDrivable() else {
                self.end(HandsRehearsalOutcome(status: "error", reason: "sample_window"))
                return
            }
            self.executor.receive(["id": "rehearsal", "kind": "run", "plan_id": "rehearsal-\(UUID().uuidString.prefix(8))",
                                   "plan": HandsLab.rehearsalPlan(target: lab.target, pause: self.pause), "approval": "builtin", "ask": [Int]()])
        }
    }

    nonisolated func result(_ body: JSONObject) {
        let result = body["result"] as? JSONObject
        let status = result?.string("status").nonEmpty ?? "error"
        let reason = result?.string("reason").nonEmpty ?? body.string("error")
        DispatchQueue.main.async { [weak self] in
            self?.end(HandsRehearsalOutcome(status: status, reason: reason))
        }
    }

    private func end(_ outcome: HandsRehearsalOutcome) {
        executor.sink = previous
        finished?(outcome)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.lab?.close()
            self?.lab = nil
        }
    }

    nonisolated func event(_ body: JSONObject) -> Bool { true }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
