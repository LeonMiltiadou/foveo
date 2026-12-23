import AppKit
import ApplicationServices

extension HandsMacExecutor {
    // MARK: Preview

    static let typing: Set<String> = ["fill", "type", "key", "select", "select_text"]

    /// A matching label in a different app, including a lookalike bundle,
    /// never earns the document layout exception. Keep ask-first policy intact.
    func menuTier(_ step: JSONObject, in bound: Bound, trustMode: String? = nil, approval: String? = nil) -> String {
        if HandsRules.layoutMenu(step, in: bound.bundle),
           let app = NSRunningApplication(processIdentifier: bound.pid),
           app.bundleIdentifier == bound.bundle, app.bundleURL?.path == "/System/Applications/TextEdit.app" {
            return "write"
        }
        let effectiveApproval = approval ?? (stateLock.withLock { current != nil ? runApproval : nil } ?? policy.string("approval"))
        if effectiveApproval != "external" {
            let mode = effectiveTrustMode(trustMode)
            if mode == "promptless" { return "write" }
            if mode == "confirm_risky", let path = step["path"] as? [String] {
                return HandsRules.isRiskyMenu(path) ? "submit" : "write"
            }
        }
        return "submit"
    }

    /// TextEdit can accept AXPress before it updates the Format menu. Read the
    /// same document's menu again, never press again to find out what happened.
    func layoutResult(_ step: JSONObject, in bound: Bound) -> Outcome {
        guard let path = step["path"] as? [String], let original = path.last else { return Outcome(effect: "sent") }
        let parent = Array(path.dropLast())
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(1)
        while clock.now < deadline, gate.isRunning, keyboardWindow(bound) {
            guard case .success(let choices) = HandsApplicationMenu.choices(pid: bound.pid, path: parent) else { break }
            let layouts = choices.filter { item in
                HandsRules.layoutMenu(["do": "menu", "path": parent + [item.name]], in: bound.bundle)
            }
            if layouts.count == 1, let next = layouts.first, next.name != original, next.enabled,
               next.children.isEmpty, !next.childrenFailed, keyboardWindow(bound), gate.isRunning {
                return Outcome(effect: "confirmed", evidence: "title_changed")
            }
            Thread.sleep(forTimeInterval: 0.04)
        }
        return Outcome(effect: "sent")
    }

    func tier(_ step: JSONObject, _ node: HandsNode?) -> String {
        if node?.secure == true, Self.typing.contains(step.string("do")) || step.string("do") == "focus" { return "blocked" }
        // The name, and everything else the control says it is (title, description, tooltip).
        var label = node.map { $0.name + " " + $0.said } ?? HandsRules.targetLabel(step)
        if step.string("do") == "select" { label += " " + step.string("option") }
        if HandsRules.submitWordVerbs.contains(step.string("do")), HandsRules.words(label).contains(where: HandsRules.submitWords.contains) { return "submit" }
        return HandsRules.verbTiers[step.string("do")] ?? "write"
    }

    func preview(_ plan: JSONObject, agent: String? = nil, routes: Bool = false, trustMode: String? = nil) throws -> JSONObject {
        let steps = plan["steps"] as? [JSONObject] ?? []
        var bound: Bound?
        var binding: JSONObject = ["surface": "mac"]
        if !Self.startsUnbound(plan) {
            do {
                bound = try bind(plan["target"] as? String, bringForward: false)
                binding = bound!.binding
            } catch let failure as Failure where ["window_parked", "app_hidden", "window_not_visible"].contains(failure.code) {
                // On another Space: the run brings it forward. Its refs resolve then.
                if let target = plan["target"] as? String, let number = UInt32(target.dropFirst(7)),
                   let info = allWindows().first(where: { $0.id == number }) {
                    binding = ["surface": "mac", "app": String((NSRunningApplication(processIdentifier: info.pid)?.localizedName ?? info.app).prefix(200)),
                               "window": Int(info.id), "bundle": HandsWindows.bundleID(info.pid)]
                }
            }
        }
        let observed = stateLock.withLock { bound.flatMap { observations[$0.id]?.matching($0) } }
        if steps.contains(where: { $0.string("space") == "image" }) {
            binding["image_id"] = observed?.picture?.id ?? "none"
        }
        // Reading the window for every step stays well inside the hub's wait: past this, later steps say late.
        let readUntil = Date().addingTimeInterval(4)
        let previews: [JSONObject] = steps.enumerated().map { index, step in
            let verb = step.string("do")
            if verb == "open" { return ["i": index + 1, "resolved": "now", "tier": openTier(step)] }
            guard Date() < readUntil else { return ["i": index + 1, "resolved": "late", "tier": "unknown"] }
            if verb == "menu" {
                let lateTier: String = {
                    if policy.string("approval") == "external" { return "submit" }
                    let mode = effectiveTrustMode(trustMode)
                    if mode == "promptless" { return "write" }
                    if mode == "confirm_risky", let path = step["path"] as? [String] {
                        return HandsRules.isRiskyMenu(path) ? "submit" : "write"
                    }
                    return "submit"
                }()
                var entry: JSONObject = ["i": index + 1, "resolved": "late", "tier": lateTier,
                                         "name": HandsAX.cap(HandsApplicationMenu.title(step))]
                if let bound, !steps.prefix(index).contains(where: { $0.string("do") == "open" }) {
                    switch Self.onOwner(bound.pid, { HandsApplicationMenu.item(pid: bound.pid, step: step) }) {
                    case .success:
                        entry["resolved"] = "now"
                        entry["tier"] = menuTier(step, in: bound, trustMode: trustMode)
                        if routes {
                            let method = delivery(step, node: nil, in: bound)
                            entry["route"] = method.route
                            entry["receiver_id"] = method.receiver
                        }
                    case .failure(let failure):
                        if failure.code == "not_found" { entry["missing"] = true }
                    }
                }
                return entry
            }
            if Self.pointerVerbs.contains(verb) {
                // The same reading of what is under each point as the run makes before it presses: a point on
                // Delete in an open context menu asks first here too, and so does one that cannot be read.
                guard let bound else { return ["i": index + 1, "resolved": "late", "tier": "unknown"] }
                var entry: JSONObject = ["i": index + 1, "resolved": "now", "tier": HandsRules.verbTiers[verb] ?? "write"]
                if Self.opensMenu(step, nil) { entry["opens"] = true }
                if let control = pointerRead(step, bound: bound, bringForward: false, captured: .some(observed?.picture?.map)).submit {
                    entry["tier"] = "submit"
                    if !control.isEmpty { entry["name"] = String(control.prefix(200)) }
                }
                return entry
            }
            guard let bound, let target = step["target"] as? JSONObject else {
                return ["i": index + 1, "resolved": "late", "tier": "unknown"]
            }
            switch resolve(target, in: bound, includeOffscreen: searchesOffscreen(step, in: bound)) {
            case .node(let node, _):
                var entry: JSONObject = ["i": index + 1, "resolved": "late", "tier": tier(step, node)]
                if routes {
                    let method = delivery(step, node: node, in: bound)
                    entry["route"] = method.route
                    entry["receiver_id"] = method.receiver
                }
                if node.secure, entry.string("tier") == "blocked" { entry["reason"] = "secure_field" }
                // A ref is pinned now; a {role, name} or {text} target is still found again when its step runs.
                if let ref = target["ref"] as? String {
                    entry["resolved"] = "now"
                    entry["ref"] = ref
                    entry["fingerprint"] = String(node.fingerprint.prefix(200))
                }
                if !node.role.isEmpty { entry["role"] = node.role }
                if !node.name.isEmpty { entry["name"] = String(node.name.prefix(200)) }
                // A step that opens a menu, popover or page may bring a later step's missing target with it.
                if Self.opensMenu(step, node) || (verb == "press" && ["link", "menubutton"].contains(node.role)) { entry["opens"] = true }
                return entry
            case .failed(let reason, _):
                var entry: JSONObject = ["i": index + 1, "resolved": "late", "tier": "unknown"]
                // Nothing there now: said, so a needs_decision is never mistaken for a control that exists.
                if ["not_found", "stale_ref", "unknown_ref"].contains(reason) { entry["missing"] = true }
                return entry
            }
        }
        var classified = previews
        var seen = Set<String>()
        func appApproval(_ app: String, _ bundle: String, opened: Bool, at i: Int) {
            guard needsAllow(app, bundle: bundle, opened: opened, preview: true, trustMode: trustMode), seen.insert(bundle).inserted else { return }
            let why = HandsGuard.askFirst(bundle: bundle) ? HandsGuard.askFirstWhy(app: app, bundle: bundle)
                : "\(app) is on the Hands ask-first list."
            classified[i]["app_approval"] = HandsAX.cap(why)
        }
        if !steps.isEmpty, let bundle = binding["bundle"] as? String {
            appApproval(binding.string("app"), bundle, opened: false, at: 0)
            if let bound, let size = windowFrame(bound)?.size {
                binding["width"] = Int(size.width.rounded())
                binding["height"] = Int(size.height.rounded())
            }
        }
        for (i, step) in steps.enumerated() where step.string("do") == "open" {
            if let found = (step["app"] as? String).flatMap({ opener.find($0) })
                ?? (step["url"] as? String).flatMap({ URL(string: $0) }).flatMap({ opener.handler($0) }) {
                appApproval(found.name, found.bundle, opened: true, at: i)
            }
        }
        var result: JSONObject = ["generation": observed?.generation ?? 0, "binding": binding]
        if routes {
            result["background_only"] = true
            for i in steps.indices where classified[i]["route"] == nil {
                let method = bound.map { delivery(steps[i], node: nil, in: $0) } ?? .foreground
                classified[i]["route"] = method.route
                classified[i]["receiver_id"] = method.receiver
            }
        }
        result["steps"] = classified
        return result
    }

    /// An app Foveo may never open is blocked at preview, before anyone is asked anything.
    private func openTier(_ step: JSONObject) -> String {
        guard let query = step["app"] as? String else { return HandsRules.verbTiers["open"] ?? "navigate" }
        guard let found = opener.find(query) else { return "navigate" }
        if HandsGuard.stop(app: found.bundle) != nil || deniedApp(found, query: query) { return "blocked" }
        return HandsRules.verbTiers["open"] ?? "navigate"
    }

    func deniedApp(_ found: HandsApps.Found, query: String) -> Bool {
        let deny = policy["deny_apps"] as? [String] ?? []
        return [found.name, found.bundle, query].contains { HandsRules.appMatches($0, deny) }
    }
}
