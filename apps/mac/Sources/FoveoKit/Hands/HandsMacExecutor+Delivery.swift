import AppKit
import ApplicationServices

extension HandsMacExecutor {
    struct Delivery {
        let route: String
        let receiver: String
        static let foreground = Delivery(route: "foreground_only", receiver: "")
    }

    // Issued only for an exact live object. A redraw, process restart or
    // window replacement needs another preview, even for an identical name.
    struct Receiver {
        let window: ReturnWindow
        let element: AXUIElement
        let application: NSRunningApplication
        let fingerprint: String
        let id = UUID().uuidString
    }

    func delivery(_ step: JSONObject, node: HandsNode?, in bound: Bound) -> Delivery {
        Self.onOwner(bound.pid) {
            let verb = step.string("do")
            let route: String
            let element: AXUIElement
            guard let app = NSRunningApplication(processIdentifier: bound.pid), !app.isTerminated,
                  HandsAX.windowID(bound.window) == bound.id else { return .foreground }
            if verb == "wait" || verb == "assert" {
                route = "read"
                element = bound.window
            } else {
                guard let node, bound.panel == nil, !HandsGuard.secureInputOn,
                      !Self.webBrowsers.contains(bound.bundle), !isChromium(bound.pid),
                      bound.bundle != "com.apple.finder", !Self.inWebArea(node.element),
                      HandsWindows.sheetElements(of: bound.window).isEmpty,
                      let fresh = currentChoice(node, in: bound), fresh.enabled,
                      owns(fresh.element, in: bound), let frame = fresh.frame,
                      windowFrame(bound)?.intersects(frame) == true else { return .foreground }
                element = fresh.element
                switch verb {
                case "fill":
                    guard ["AXTextField", "AXTextArea"].contains(fresh.axRole),
                          fresh.role == "textbox", !keyboardWindow(bound),
                          settable(element, kAXValueAttribute), Self.readBack(element) != nil else { return .foreground }
                    route = "ax_value"
                case "press", "toggle":
                    guard fresh.axRole == "AXCheckBox", fresh.checked != nil,
                          actions(element).contains(kAXPressAction as String) else { return .foreground }
                    route = "ax_action"
                default: return .foreground
                }
            }
            let window = ReturnWindow(bound)
            let fingerprint = node?.fingerprint ?? ""
            return stateLock.withLock {
                if let known = receivers.first(where: { $0.window.same(as: window) && !$0.application.isTerminated && $0.application.isEqual(app) &&
                    $0.fingerprint == fingerprint && CFEqual($0.element, element) }) {
                    return Delivery(route: route, receiver: route + ":" + known.id)
                }
                let new = Receiver(window: window, element: element, application: app, fingerprint: fingerprint)
                if receivers.count >= 128 { receivers.removeFirst() }
                receivers.append(new)
                return Delivery(route: route, receiver: route + ":" + new.id)
            }
        }
    }

    // A strict write cannot enter any pointer, activation or keyboard fallback.
    func quietWrite(_ step: JSONObject, node: HandsNode?, in bound: Bound, receiver: String,
                    settle: HandsSettle, checkApproval: () -> Outcome?) -> Outcome {
        let refused = Outcome(status: "not_run", stop: "background_unavailable")
        guard ["fill", "press", "toggle"].contains(step.string("do")),
              let node, gate.isRunning, !receiver.isEmpty,
              delivery(step, node: node, in: bound).receiver == receiver,
              let fresh = currentChoice(node, in: bound), keyboardMenu(bound) == nil else { return refused }
        if step.string("do") == "fill" {
            let edit = fill(step.string("text"), into: fresh, bound: bound, settle: settle, quiet: Self.settleQuiet,
                        formatted: nil, backgroundOnly: true, checkApproval: checkApproval)
            return editorResult(edit, field: fresh, in: bound)
        }
        guard let before = fresh.checked else { return refused }
        let desired = step["on"] as? Bool ?? !before
        if before == desired { return Outcome(effect: "confirmed") }
        return changeChoice(fresh, to: desired, in: bound, settle: settle, quiet: Self.settleQuiet, checkApproval: checkApproval)
    }
}
