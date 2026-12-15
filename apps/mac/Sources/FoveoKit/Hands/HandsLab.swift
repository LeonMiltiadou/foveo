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

    /// Shows the window without taking focus from the app you are in, and allows Hands on it.
    func show(activate: Bool = false) {
        window.center()
        if activate { window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
        HandsGuard.allowOwn(windowID, true)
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

    /// The rehearsal: a calm plan that fills the form one field at a time, slowly enough to practise
    /// taking over (move the mouse), resuming from the pill, and stopping with Esc twice.
    static func rehearsalPlan(target: String) -> JSONObject {
        [
            "target": target,
            "intent": "Practising on the sample form",
            "pace": "calm",
            "finish": "none",
            "steps": [
                ["do": "fill", "target": ["role": "textbox", "name": "Name"], "text": "Ada Lovelace"],
                ["do": "wait", "ms": 900],
                ["do": "fill", "target": ["role": "textbox", "name": "Email"], "text": "ada@example.com"],
                ["do": "wait", "ms": 900],
                ["do": "select", "target": ["role": "combobox", "name": "Plan"], "option": "Pro"],
                ["do": "wait", "ms": 900],
                ["do": "toggle", "target": ["role": "checkbox", "name": "Subscribe to updates"], "on": true],
                ["do": "wait", "ms": 900],
                ["do": "press", "target": ["role": "button", "name": "Save"]],
            ] as [JSONObject],
        ]
    }
}

/// Runs the rehearsal straight on the executor (no hub, no agent): the pill, the takeover and the stop
/// work exactly as in a real plan.
@MainActor
final class HandsRehearsal: HandsExecutorSink, @unchecked Sendable {
    private var lab: HandsLab?
    private let executor: HandsMacExecutor
    private var previous: HandsExecutorSink?
    var finished: ((String) -> Void)?

    init(executor: HandsMacExecutor) { self.executor = executor }

    var isRunning: Bool { lab != nil }

    func start() {
        guard lab == nil, Outside.allows("hands-rehearsal") else { return }
        let lab = HandsLab()
        self.lab = lab
        lab.show(activate: false)
        previous = executor.sink
        executor.sink = self
        executor.receive(["id": "rehearsal", "kind": "run", "plan_id": "rehearsal-\(UUID().uuidString.prefix(8))",
                          "plan": HandsLab.rehearsalPlan(target: lab.target), "approval": "builtin", "ask": [Int]()])
    }

    nonisolated func result(_ body: JSONObject) {
        let status = ((body["result"] as? JSONObject)?.string("status")) ?? "error"
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.executor.sink = self.previous
            self.finished?(status)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                self?.lab?.close()
                self?.lab = nil
            }
        }
    }

    nonisolated func event(_ body: JSONObject) -> Bool { true }
}
