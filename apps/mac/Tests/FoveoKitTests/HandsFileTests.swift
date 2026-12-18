import AppKit
import Testing
@testable import FoveoKit

/// Only on ephemeral Macs. No input override, file-writing shortcut handler or
/// preselection in Finder. The filesystem is the witness, never the driver.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" &&
                            ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"))
struct HandsFileTests {
    private let files = FileManager.default
    private let executor = HandsMacExecutor(liveInput: true)
    private let sink = HandsLabHarness.Sink()

    init() {
        executor.tidies = false
        executor.sink = sink
        sink.onEvent = { [weak executor] event in
            if event.string("kind") == "decision.request" {
                executor?.receive(["kind": "decide", "plan_id": event.string("plan_id"),
                                   "step": event["step"] ?? 1, "decision": "allow"])
            }
        }
    }

    private func fixture() throws -> URL {
        let folder = files.temporaryDirectory.appendingPathComponent("Sample-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func wait(_ ready: () -> Bool) async throws {
        let end = Date().addingTimeInterval(6)
        while !ready(), Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        let reached = ready()
        try #require(reached, "Expected application state did not appear")
    }

    private func key(_ name: String) -> JSONObject { ["do": "key", "key": name] }

    @discardableResult
    private func run(_ window: AXUIElement, _ steps: [JSONObject], ask: [Int] = []) async throws -> JSONObject {
        let id = try #require(HandsAX.windowID(window))
        let plan: JSONObject = ["target": "window:\(id)", "steps": steps, "intent": "Edit the disposable sample",
                                "pace": "fast", "finish": "none"]
        executor.receive(["kind": "run", "plan_id": UUID().uuidString, "id": UUID().uuidString,
                          "approval": "builtin", "ask": ask, "plan": plan])
        let result = try await sink.next()
        let effects = (result["steps"] as? [JSONObject] ?? []).map { $0.string("effect") }
        print("File journey", steps.map { $0.string("do") + $0.string("key") },
              result.string("status"), result.string("reason"), result.string("error"), effects)
        return result
    }

    private func look(_ window: AXUIElement) async throws -> [String] {
        let id = try #require(HandsAX.windowID(window))
        executor.receive(["id": UUID().uuidString, "kind": "look", "input": ["target": "window:\(id)"] as JSONObject])
        let result = try await sink.next()
        let lines = result.string("outline").components(separatedBy: "\n")
        // Keep paths, titles, document text and the contents of the sidebar out of logs.
        print("Outline", result["partial"] as? Bool == true ? "partial" : "complete",
              lines.filter { $0.contains("[g") }.map { String($0.split(separator: " ").first ?? "") }.prefix(50))
        return lines
    }

    private func ref(_ line: String) throws -> JSONObject {
        let start = try #require(line.range(of: "[g"))
        let tail = line[start.lowerBound...].dropFirst()
        return ["ref": String(tail.prefix { $0 != "]" })]
    }

    private func editor(_ folder: URL) async throws -> NSRunningApplication {
        let file = folder.appendingPathComponent("Seed.txt")
        try "seed".write(to: file, atomically: true, encoding: .utf8)
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.addsToRecentItems = false
        let bundle = "com.apple.TextEdit"
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).map(\.processIdentifier)
        let app = try await NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                                    configuration: options)
        try #require(app.bundleIdentifier == bundle && !existing.contains(app.processIdentifier))
        return app
    }

    private func finder(_ folder: URL) async throws -> AXUIElement {
        try #require(NSWorkspace.shared.open(folder))
        let finder = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        try await wait {
            guard finder.isActive, let window = HandsAX.focusedWindow(pid: finder.processIdentifier) else { return false }
            return HandsAX.string(window, kAXTitleAttribute) == folder.lastPathComponent
        }
        return try #require(HandsAX.focusedWindow(pid: finder.processIdentifier))
    }

    @Test(.timeLimit(.minutes(1)))
    func switchBackToDocument() async throws {
        let folder = try fixture()
        defer { try? files.removeItem(at: folder) }
        let app = try await editor(folder)
        defer { _ = app.forceTerminate() }
        let pid = app.processIdentifier
        try await wait { app.isActive && HandsAX.focusedElement(pid: pid).flatMap { HandsAX.string($0, kAXValueAttribute) } == "seed" }
        let window = try #require(HandsAX.focusedWindow(pid: pid))
        _ = try await finder(folder)
        try #require(!app.isActive)
        try await run(window, [key("Meta+a"), ["do": "type", "text": "replacement"]])
        try await wait { HandsAX.focusedElement(pid: pid).flatMap { HandsAX.string($0, kAXValueAttribute) } == "replacement" }
    }

    @Test(.timeLimit(.minutes(1)))
    func nameNewDocument() async throws {
        let folder = try fixture()
        defer { try? files.removeItem(at: folder) }
        let app = try await editor(folder)
        defer { _ = app.forceTerminate() }
        let pid = app.processIdentifier
        try await wait { app.isActive && HandsAX.focusedWindow(pid: pid) != nil }
        let seed = try #require(HandsAX.focusedWindow(pid: pid))
        try await run(seed, [key("Meta+n")])
        try await wait { HandsAX.focusedWindow(pid: pid).map { !CFEqual($0, seed) } == true }
        let document = try #require(HandsAX.focusedWindow(pid: pid))
        try await run(document, [["do": "type", "text": "Sample 123"], key("Meta+s")])
        try await wait { !HandsWindows.sheetElements(of: document).isEmpty }
        let sheet = try #require(HandsWindows.sheetElements(of: document).first)
        try await wait { HandsAX.focusedElement(pid: pid).map { HandsAX.isInside($0, sheet) } == true }
        let lines = try await look(document)
        #expect(lines.contains { $0.contains("button \"Save\"") })
        #expect(lines.contains { $0.contains("button \"Cancel\"") })
        let field = try #require(lines.first { $0.contains("textbox") && $0.contains("focused") })
        let target = try ref(field)
        try await run(document, [["do": "fill", "target": target, "text": "SampleName"]])
        try await wait { HandsAX.focusedElement(pid: pid).flatMap { HandsAX.string($0, kAXValueAttribute) } == "SampleName" }
        try await run(document, [key("Escape")])
        try await wait { HandsWindows.sheetElements(of: document).isEmpty }
        #expect(try files.contentsOfDirectory(atPath: folder.path) == ["Seed.txt"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["duplicate", "rename", "cancel"])
    func editOneItem(_ operation: String) async throws {
        let folder = try fixture()
        defer { try? files.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Original.txt")
        let other = folder.appendingPathComponent("Neighbour.txt")
        let original = Data("a unique sample".utf8)
        try original.write(to: source)
        try Data("untouched".utf8).write(to: other)
        let window = try await finder(folder)
        try await run(window, [key("Meta+2")])
        try await Task.sleep(for: .milliseconds(400))
        let lines = try await look(window)
        let item = try #require(lines.first { $0.contains("Original") && $0.contains("[g") })
        let press: JSONObject = ["do": "press", "target": try ref(item)]
        func names() throws -> [String] {
            try files.contentsOfDirectory(atPath: folder.path).filter { $0 != ".DS_Store" }.sorted()
        }
        defer {
            #expect((try? Data(contentsOf: other)) == Data("untouched".utf8))
        }
        if operation == "duplicate" {
            let result = try await run(window, [press, key("Meta+d")], ask: [2])
            if (result["steps"] as? [JSONObject])?.contains(where: { ["sent", "unverified"].contains($0.string("effect")) }) == true {
                #expect(result.string("status") != "done")
            }
            try await wait { (try? names().count) == 3 }
            let copy = try #require(try names().first { $0 != "Original.txt" && $0 != "Neighbour.txt" })
            try await Task.sleep(for: .milliseconds(400))
            #expect(try names().count == 3)
            let duplicate = folder.appendingPathComponent(copy)
            #expect(try Data(contentsOf: duplicate) == original)
            #expect(try Data(contentsOf: source) == original)
            let attributes = try files.attributesOfItem(atPath: duplicate.path)
            let before = try files.attributesOfItem(atPath: source.path)
            #expect(attributes[.systemFileNumber] as? NSNumber != before[.systemFileNumber] as? NSNumber)
        } else {
            try await run(window, [press, key("Enter"), key("Meta+a"), ["do": "type", "text": "Renamed"],
                                   key(operation == "cancel" ? "Escape" : "Enter")])
            let name = operation == "cancel" ? "Original.txt" : "Renamed.txt"
            try await wait { (try? names()) == ["Neighbour.txt", name] }
            #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == original)
        }
    }
}
