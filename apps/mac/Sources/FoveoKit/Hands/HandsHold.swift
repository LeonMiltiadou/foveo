import AppKit

/// The person has the Mac (`HandsGate.handsOver`). Saved, so a restart of Foveo never hands it back by itself:
/// only their Resume, or the end of the session, clears it.
extension HandsHold {
    init(reason: String) { self.init(id: HandsHub.newId("h"), reason: reason, at: HandsClock.now()) }

    var json: JSONObject { ["id": id, "reason": reason, "at": at] }

    static func file(in store: HandsPolicyStore) -> URL { store.handsDirectory.appendingPathComponent("held.json") }

    /// Nil only when nothing was saved. A record that cannot be read still means the Mac is the person's.
    static func load(from store: HandsPolicyStore) -> HandsHold? {
        do {
            guard let data = try PrivateFile.read(file(in: store)) else { return nil }
            return try JSONDecoder().decode(HandsHold.self, from: data)
        } catch { return HandsHold(reason: HandsGate.Reason.restart.text) }
    }

    @discardableResult
    static func save(_ hold: HandsHold?, to store: HandsPolicyStore?) -> Bool {
        guard let store else { return true }
        do {
            if let hold { try PrivateFile.write(JSONEncoder().encode(hold), to: file(in: store)) }
            else if FileManager.default.fileExists(atPath: file(in: store).path) { try FileManager.default.removeItem(at: file(in: store)) }
            return true
        } catch {
            Log.app.error("hands.hold.save_failed")
            return false
        }
    }
}

/// The person taking the Mac over, and giving it back. Everything here runs on the session queue, one at a time.
extension HandsMacExecutor {
    /// Nothing looks at the screen while the person has it: they may be typing a password.
    func whileFree(_ work: () throws -> JSONObject) throws -> JSONObject {
        // A takeover that began and ended during the work counts too.
        let returns = gate.returns.value
        func check() throws { if gate.current == .taken || gate.returns.value != returns { throw Failure(code: "taken_over") } }
        try check()
        let out = try work()
        try check()
        return out
    }

    /// A plan's answer, without what was read back from the Mac as they took it over. What it did still stands.
    func withoutTheirs(_ reply: JSONObject) -> JSONObject {
        guard gate.handsOver, gate.current == .taken else { return reply }
        var out = reply
        // Names of controls read near a missing or pressed one.
        out["steps"] = (reply["steps"] as? [JSONObject])?.map { step in step.filter { !["near", "hit"].contains($0.key) } }
        guard !["taken_over", "secure_field", "secure_input"].contains(reply.string("reason")) else { return out }
        out["context"] = Self.reasonText["taken_over"]
        out["image"] = nil
        out["image_meta"] = nil
        return out
    }

    /// Why a plan may not start now, or nil: nobody could stop it, or they are typing a password.
    func notNow() -> (reason: String, why: HandsGate.Reason)? {
        if !canWatch() { return ("takeover_unavailable", .unwatched) }
        if asleep.value == 1 { return ("screen_locked", .sleep) }
        if screenLocked() { return ("screen_locked", .lock) }
        if isSecureInputActive { return ("secure_input", .password) }
        return nil
    }

    func takenOver(_ why: HandsGate.Reason) {
        // A session that ended meanwhile left nothing to hold.
        guard gate.current == .taken, stateLock.withLock({ current == nil || ends == planEnds }) else { return }
        let pauses = gate.observe().pauses
        let hold = HandsHold(reason: why.text)
        let (store, again) = stateLock.withLock { () -> (HandsPolicyStore?, Bool) in
            defer { self.hold = (hold, pauses); mayReturn = false }
            return (policyStore, self.hold != nil)
        }
        keep(hold, in: store)
        mailbox.answer("stop")
        invalidateLooks()
        report(.takenOver(why == .password ? "Foveo does not type passwords. Resume once done." : Self.yours, byYou: why != .password))
        // The bar already said so once; the hub still needs the new id.
        if again { announceSession() }
    }

    /// Tries again while the hold lasts: on a disk that never takes it, only a restart of Foveo would lose it.
    private func keep(_ hold: HandsHold, in store: HandsPolicyStore?) {
        guard stateLock.withLock({ self.hold?.saved == hold }), !HandsHold.save(hold, to: store) else { return }
        sessionQueue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.keep(hold, in: store) }
    }

    /// At launch, before any plan can start.
    func restoreHold(from store: HandsPolicyStore) {
        guard store.enabled else {
            HandsHold.save(nil, to: store)
            return
        }
        guard let saved = HandsHold.load(from: store) else { return }
        gate.restoreTaken()
        stateLock.withLock { hold = (saved, gate.observe().pauses) }
        report(.takenOver(Self.yours, byYou: true))
    }

    /// Tells a hub that has just connected, which may remember a hold that is over.
    func announceSession() {
        var now = stateLock.withLock { hold == nil ? sessionMirror : ["state": "paused", "handback": "taken_over"] }
        now["kind"] = "session.state"
        sessionChanged(now)
    }

    static let yours = "You have control. Resume when you are ready."
    static let stillYours = [
        "busy": "The last step is still stopping. Press Resume again in a moment.",
        "takeover_unavailable": "Foveo can't see you use the Mac. Turn on its Accessibility permission, then Resume.",
    ]

    /// The person's Resume: in the bar, or (naming the hold they saw) through a hub.
    func resumeHold(_ id: String? = nil) -> JSONObject {
        func refused(_ why: String) -> JSONObject { ["state": "paused", "refused": why] }
        guard let (hold, pauses) = stateLock.withLock({ self.hold }), id == nil || id == hold.id else { return refused("not_held") }
        guard !screenLocked() else { return refused("screen_locked") }
        // The plan they stopped lets go first, so none of it can carry on. Never later, when they may be busy again.
        guard !isBusy else { return refused("busy") }
        guard canWatch() else { return refused("takeover_unavailable") }
        // A lock or sleep since they saw this hold makes it an older one than the gate's.
        guard gate.giveBack(at: pauses, fromTheBar: id == nil) else { return refused("not_held") }
        let store = stateLock.withLock { () -> HandsPolicyStore? in
            self.hold = nil
            holdNext.value = 0
            return policyStore
        }
        HandsHold.save(nil, to: store)
        report(.holdNewPlans(false))
        report(.resumed)
        return ["state": "thinking"]
    }
}
