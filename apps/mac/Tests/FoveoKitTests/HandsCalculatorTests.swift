import AppKit
import Testing
@testable import FoveoKit

@MainActor
struct HandsCalculatorTests {
    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                   "Fresh system Calculator in Mac CI only"), .timeLimit(.minutes(1)))
    func arithmeticReachesOnlyTheCalculatorDisplay() async throws {
        let bundle = "com.apple.calculator"
        let url = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        try #require(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty)
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.addsToRecentItems = false
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: options)
        let pid = app.processIdentifier
        try #require(app.bundleIdentifier == bundle && app.bundleURL?.path == url.path)
        defer { if !app.isTerminated { app.terminate() } }

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        var ready: AXUIElement?
        while clock.now < deadline {
            if app.isActive, let window = HandsAX.focusedWindow(pid: pid), let id = HandsAX.windowID(window),
               HandsWindows.list().contains(where: { $0.onScreen && $0.pid == pid && $0.id == id }) {
                var count = 0
                HandsAX.walk(window) { node, _, _ in
                    if node.axRole == "AXButton" { count += 1 }
                    return true
                }
                if count >= 10 { ready = window; break }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let window = try #require(ready)
        let id = try #require(HandsAX.windowID(window))

        // Inspect the app itself, independently of the outline and step evidence.
        // Button labels and individual digit keys are never the sum.
        func display() -> [String] {
            var values = [String]()
            HandsAX.walk(window, budget: 1) { node, _, _ in
                guard !node.secure, node.axRole != "AXButton" else { return false }
                if let value = HandsAX.string(node.element, kAXValueAttribute) {
                    values.append(HandsText.normalized(value))
                }
                return true
            }
            return values
        }
        func controls() -> String {
            var labels = [String]()
            HandsAX.walk(window, budget: 1) { node, _, _ in
                guard !node.secure else { return false }
                if node.axRole == "AXButton" || node.focused || node.valueText != nil {
                    labels.append("\(node.axRole) \(node.name) [\(node.identifier)] \(node.valueText ?? "")")
                }
                return true
            }
            let role = HandsAX.focusedElement(pid: pid).flatMap { HandsAX.string($0, kAXRoleAttribute) } ?? "none"
            return "focus \(role), " + labels.prefix(48).joined(separator: ", ")
        }

        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        sink.onEvent = { event in
            if event.string("kind") == "decision.request" {
                executor.receive(["kind": "decide", "decision": "deny", "step": event["step"] ?? 1])
            }
        }
        // No global keys or pointer events. Refuse even PID-directed keys if
        // another app, window or sheet took over the fixture.
        executor.inputOverride = { event, destination in
            guard destination == pid, event.type == .keyDown || event.type == .keyUp,
                  event.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty,
                  app.isActive, let current = HandsAX.focusedWindow(pid: pid), CFEqual(current, window),
                  HandsWindows.sheetElements(of: current).isEmpty else {
                Issue.record("Refused synthetic input outside the Calculator fixture")
                return
            }
            event.postToPid(pid)
        }
        defer { executor.inputOverride = nil; sink.onEvent = nil }
        func run(_ name: String, _ steps: [JSONObject]) async throws -> JSONObject {
            try #require(app.isActive && HandsAX.focusedWindow(pid: pid).flatMap(HandsAX.windowID) == id)
            executor.receive(["id": name, "kind": "run", "plan_id": name, "approval": "builtin", "ask": [Int](),
                              "plan": ["target": "window:\(id)", "intent": "Calculate a sum", "pace": "fast",
                                       "finish": "none", "steps": steps] as JSONObject])
            return try await sink.next()
        }

        let initial = controls()
        let result = try await run("sum", [
            ["do": "key", "key": "1"],
            ["do": "type", "text": "23+4"],
            ["do": "key", "key": "Enter"],
        ])
        let settled = clock.now + .seconds(2)
        var values = display()
        while !values.contains("127"), clock.now < settled {
            try await Task.sleep(for: .milliseconds(50))
            values = display()
        }
        try #require(result.string("status") == "done", "\(result) \(initial)")
        try #require(values.contains("127"), "\(values) \(result) \(controls())")
        #expect(!sink.kinds.contains("step.asking") && !sink.kinds.contains("decision.request"))

        // An unsupported suffix must not leave a partial expression behind.
        let refused = try await run("mixed", [["do": "type", "text": "45w"]])
        #expect(refused.string("status") == "stopped", "\(refused)")
        #expect(display() == values, "\(controls())")
    }
}
