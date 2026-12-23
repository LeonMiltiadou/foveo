import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// During activation the focused window can be ready before its keypad.
    /// Wait only for a complete read. Never send a probe key or steal focus.
    func initialKeypad(_ bound: Bound) -> HandsCalculator? {
        let until = ContinuousClock.now + .milliseconds(500)
        let stamp = gate.inputStamp
        let pauses = gate.observe().pauses
        repeat {
            guard gate.isRunning, !gate.recentInput, gate.inputStamp == stamp,
                  gate.observe().pauses == pauses, calculatorReady(bound) else { return nil }
            if let pad = HandsCalculator.read(bound), pad.hasDigits { return pad }
            Thread.sleep(forTimeInterval: 0.035)
        } while ContinuousClock.now < until
        return nil
    }

    private func calculatorReady(_ bound: Bound) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == bound.pid,
              app.bundleIdentifier == bound.bundle, app.bundleURL?.path == "/System/Applications/Calculator.app",
              HandsAX.openMenus(pid: bound.pid).isEmpty, menuWatch.menus(pid: bound.pid).isEmpty,
              keyboardWindow(bound), !HandsGuard.secureInputOn else { return false }
        // No focused child is normal on the keypad. Never redirect input
        // intended for another window, an editor or a selection to a button.
        if let owner = HandsAX.focusedElement(pid: bound.pid) {
            guard HandsAX.pid(owner) == bound.pid, let node = HandsAX.node(owner), !node.secure,
                  SelectionMark.read(owner) == nil else { return false }
            // Calculator can expose an AXUnknown placeholder with no window
            // relationship. It never receives the action. Reject any other owner.
            if node.axRole == "AXUnknown" {
                for attribute in [kAXWindowAttribute, kAXTopLevelUIElementAttribute] {
                    if let window = HandsAX.related(owner, attribute), !CFEqual(window, bound.window) { return false }
                }
            } else {
                guard owns(owner, in: bound), ["AXWindow", "AXGroup", "AXStaticText", "AXButton"].contains(node.axRole) else { return false }
            }
        }
        return true
    }

    func calculate(_ input: String, display: [String], in bound: Bound, settle: HandsSettle) -> Outcome {
        let pauses = gate.observe().pauses
        var expected = display
        let partial = Outcome(status: "failed", stop: "fill_unverified",
                              detail: "Calculator may have received part of the expression. Check the display before continuing.")
        for (index, symbol) in input.enumerated() {
            guard let pad = HandsCalculator.read(bound), pad.display == expected,
                  let button = pad.button(symbol, in: bound), actions(button.element).contains(kAXPressAction as String),
                  calculatorReady(bound) else {
                return Outcome(status: "failed", stop: "target_changed", detail: "Check the Calculator display before continuing.")
            }
            if gate.recentInput { _ = gate.pauseByYou(.key) }
            guard gate.isRunning, gate.observe().pauses == pauses else {
                // Never resume in the middle of an expression or run its next step.
                return index == 0 || gate.isStopped ? Outcome(status: "not_run", interrupted: true) : partial
            }
            let sentAction = HandsAX.performActionResult(
                button.element,
                kAXPressAction as CFString,
                timeout: 1.5,
                abort: { [gate] in gate.isStopped }
            )
            if sentAction.aborted { return Outcome(status: "unknown", interrupted: true) }
            let sent = sentAction.error
            // Read only. A timeout or an unchanged display never earns a second press.
            let deadline = ContinuousClock.now + .milliseconds(600)
            var updated: [String]?
            repeat {
                settle.wait(quiet: Self.settleQuiet)
                if gate.recentInput { _ = gate.pauseByYou(.key) }
                guard gate.isRunning, gate.observe().pauses == pauses else {
                    return gate.isStopped ? Outcome(status: "unknown", interrupted: true) : partial
                }
                guard keyboardWindow(bound) else { return focusFailure(bound, "Check the calculation before continuing.") }
                if let next = HandsCalculator.read(bound), next.display != expected {
                    updated = next.display
                    break
                }
            } while ContinuousClock.now < deadline
            guard sent == .success, let updated else { return partial }
            expected = updated
        }
        return Outcome(effect: "confirmed", evidence: "display_changed")
    }
}
