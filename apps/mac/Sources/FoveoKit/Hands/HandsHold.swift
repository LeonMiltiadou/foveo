import AppKit

/// The person has the Mac (`HandsGate.handsOver`). Saved, so a restart of Foveo never hands it back by itself:
/// only their Resume, or the end of the session, clears it.
struct HandsHold: Codable, Equatable {
    var id = HandsHub.newId("h")
    var reason: String
    var at = HandsClock.now()

    var json: JSONObject { ["id": id, "reason": reason, "at": at] }

    static func file(in store: HandsPolicyStore) -> URL { store.handsDirectory.appendingPathComponent("held.json") }

    /// Nil only when nothing was saved. A record that cannot be read still means the Mac is the person's.
    static func load(from store: HandsPolicyStore) -> HandsHold? {
        do {
            guard let data = try PrivateFile.read(file(in: store)) else { return nil }
            return try JSONDecoder().decode(HandsHold.self, from: data)
        } catch { return HandsHold(reason: HandsGate.Reason.restart.text) }
    }

    static func save(_ hold: HandsHold?, to store: HandsPolicyStore?) {
        guard let store else { return }
        do {
            if let hold { try PrivateFile.write(JSONEncoder().encode(hold), to: file(in: store)) }
            else if FileManager.default.fileExists(atPath: file(in: store).path) { try FileManager.default.removeItem(at: file(in: store)) }
        } catch { Log.app.error("hands.hold.save_failed") }
    }
}

/// The person taking the Mac over, and giving it back. Everything here runs on the session queue, one at a time.
extension HandsMacExecutor {
    /// Nothing looks at the screen while the person has it: they may be typing a password.
    func whileFree(_ work: () throws -> JSONObject) throws -> JSONObject {
        func check() throws { if gate.current == .taken { throw Failure(code: "taken_over") } }
        try check()
        let out = try work()
        try check()
        return out
    }

    func takenOver(_ why: HandsGate.Reason) {
        // A session that ended meanwhile left nothing to hold.
        guard gate.current == .taken else { return }
        let pauses = gate.observe().pauses
        let hold = HandsHold(reason: why.text)
        let (store, again) = stateLock.withLock { () -> (HandsPolicyStore?, Bool) in
            defer { self.hold = (hold, pauses); mayReturn = false }
            return (policyStore, self.hold != nil)
        }
        HandsHold.save(hold, to: store)
        mailbox.answer("stop")
        invalidateLooks()
        report(.takenOver(why))
        // The bar already said so once; the hub still needs the new id.
        if again { announceHold() }
    }

    /// At launch, before any plan can start.
    func restoreHold(from store: HandsPolicyStore) {
        guard store.enabled else { return HandsHold.save(nil, to: store) }
        guard let saved = HandsHold.load(from: store) else { return }
        gate.restoreTaken()
        stateLock.withLock { hold = (saved, gate.observe().pauses) }
        report(.takenOver(.restart))
    }

    /// Tells a hub that has just connected.
    func announceHold() {
        guard stateLock.withLock({ hold }) != nil else { return }
        sessionChanged(["kind": "session.state", "state": "paused", "handback": "taken_over"])
    }

    /// The person's Resume: in the bar, or (naming the hold they saw) through a hub.
    func resumeHold(_ id: String? = nil) -> JSONObject {
        func refused(_ why: String) -> JSONObject { ["state": "paused", "refused": why] }
        guard let (hold, pauses) = stateLock.withLock({ self.hold }), id == nil || id == hold.id else { return refused("not_held") }
        guard !screenLocked() else { return refused("screen_locked") }
        // The plan they stopped lets go first, so none of it can carry on.
        let deadline = Date().addingTimeInterval(5)
        while isBusy, Date() < deadline { Thread.sleep(forTimeInterval: 0.03) }
        guard !isBusy else { return refused("busy") }
        // A lock or sleep since they saw this hold makes it an older one than the gate's.
        guard gate.giveBack(at: pauses) else { return refused("not_held") }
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
