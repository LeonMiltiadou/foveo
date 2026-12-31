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
    private let bar = HandsSession()

    init() {
        executor.tidies = false
        executor.sink = sink
        executor.session = bar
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

    private func wait(_ state: String = "application state", _ ready: () -> Bool) async throws {
        let end = Date().addingTimeInterval(6)
        while !ready(), Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        let reached = ready()
        try #require(reached, "Expected \(state) did not appear")
    }

    private func key(_ name: String) -> JSONObject { ["do": "key", "key": name] }

    static func reportGuard(_ result: JSONObject) {
        if result.string("reason") == "focus_elsewhere" {
            let detail = result.string("context")
            print("Keyboard guard", ["a menu", "selection", "field", "already sent", "during typing", "same window", "focus moved",
                                     "starting window", "different identities", "before the step", "before dispatch", "did not settle", "partial edit",
                                     "address suggestions updating", "native or unresolved", "notification", "accessibility",
                                     "address window", "focused editor is unreadable", "ownership is unreadable", "field is unavailable",
                                     "different editor", "address or caret", "input changed"]
                .filter { detail.localizedCaseInsensitiveContains($0) })
        }
    }

    @discardableResult
    private func run(_ window: AXUIElement, _ steps: [JSONObject], ask: [Int] = [], finish: String = "none", find: String? = nil, trustMode: String? = nil) async throws -> JSONObject {
        let id = try #require(HandsAX.windowID(window))
        var plan: JSONObject = ["target": "window:\(id)", "steps": steps, "intent": "Edit the disposable sample",
                                "finish": finish]
        if let find { plan["finish_find"] = find }
        var command: JSONObject = ["kind": "run", "plan_id": UUID().uuidString, "id": UUID().uuidString,
                                   "approval": "builtin", "ask": ask, "plan": plan]
        if let trustMode { command["trust_mode"] = trustMode }
        executor.receive(command)
        let result = try await sink.next()
        let effects = (result["steps"] as? [JSONObject] ?? []).map { $0.string("effect") }
        Self.reportGuard(result)
        if result.string("reason") == "target_changed" {
            let context = result.string("context")
            print("Identity guard", ["more than one", "press point", "before the press", "replacement", "original control"]
                .filter { context.localizedCaseInsensitiveContains($0) })
        }
        if steps.first?.string("do") == "press", let step = (result["steps"] as? [JSONObject])?.first {
            print("Press evidence", step.string("evidence"), step.string("verification"))
        }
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
        print("Outline", result.string("error"), result["partial"] as? Bool == true ? "partial" : "complete",
              lines.filter { $0.contains("[g") }.map { String($0.split(separator: " ").first ?? "") }.prefix(50))
        return lines
    }

    private func ref(_ line: String) throws -> JSONObject {
        let start = try #require(line.range(of: "[g"))
        let tail = line[start.lowerBound...].dropFirst()
        return ["ref": String(tail.prefix { $0 != "]" })]
    }

    private func editor(_ folder: URL, expanded: Bool = false) async throws -> NSRunningApplication {
        let file = folder.appendingPathComponent("Seed.txt")
        try "seed".write(to: file, atomically: true, encoding: .utf8)
        // Process-local defaults only. Check the actual sheet before saving.
        return try await openTextEdit(file, arguments: [
            "-NSNavLastRootDirectory", folder.path, "-NSNavLastCurrentDirectory", folder.path,
            "-NSNavPanelExpandedStateForSaveMode", expanded ? "YES" : "NO", "-RichText", "NO"
        ])
    }

    private func openTextEdit(_ file: URL, arguments: [String] = []) async throws -> NSRunningApplication {
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.addsToRecentItems = false
        options.arguments = arguments
        let bundle = "com.apple.TextEdit"
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).map(\.processIdentifier)
        let app = try await NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                                    configuration: options)
        try #require(app.bundleIdentifier == bundle && !existing.contains(app.processIdentifier))
        return app
    }

    private func verifyReopened(_ file: URL, original: NSRunningApplication, text: String) async throws {
        // Discard the writer and its unsaved buffers before a fresh process reads the URL.
        let writer = original.processIdentifier
        _ = original.forceTerminate()
        try await wait { original.isTerminated }
        try #require(try Data(contentsOf: file) == Data(text.utf8))
        let reader = try await openTextEdit(file)
        defer { _ = reader.forceTerminate() }
        let pid = reader.processIdentifier
        try #require(pid != writer)
        let expected = file.resolvingSymlinksInPath().standardizedFileURL.path
        try await wait("saved document and exact text in the new process") {
            guard reader.isActive, let window = HandsAX.focusedWindow(pid: pid),
                  let raw = HandsAX.string(window, "AXDocument"),
                  let loaded = (raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : URL(string: raw)),
                  loaded.isFileURL, loaded.resolvingSymlinksInPath().standardizedFileURL.path == expected,
                  let editor = HandsAX.focusedElement(pid: pid), HandsAX.belongs(editor, to: window),
                  HandsAX.string(editor, kAXRoleAttribute) == "AXTextArea",
                  let value = HandsAX.string(editor, kAXValueAttribute) else { return false }
            return value.utf8.elementsEqual(text.utf8)
        }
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
    func restoreTheSameCalculatorAndReadAnOlderRef() async throws {
        let bundle = "com.apple.calculator"
        try #require(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty)
        let folder = try fixture()
        defer { try? files.removeItem(at: folder) }
        let app = try await editor(folder)
        defer { _ = app.forceTerminate() }
        try await wait { app.isActive && HandsAX.focusedWindow(pid: app.processIdentifier) != nil }
        let window = try #require(HandsAX.focusedWindow(pid: app.processIdentifier))
        executor.tidies = true
        executor.desktop.settings = { HandsDesktopSettings(maxVisible: 1, park: "minimize") }
        let launched = try await run(window, [["do": "open", "app": "Calculator"]])
        let calculator = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first)
        defer { calculator.terminate() }
        let target = try #require((launched["steps"] as? [JSONObject])?.first?["target"] as? String)
        let id = try #require(UInt32(target.dropFirst(7)))
        let keypad = try #require(HandsWindows.element(for: id, pid: calculator.processIdentifier))
        // The Calculator window can be listed before SwiftUI publishes its keypad.
        var lines = try await look(keypad)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !lines.contains(where: { $0.contains("button \"2\"") }) {
            try await Task.sleep(for: .milliseconds(150))
            lines = try await look(keypad)
        }
        let button = try #require(lines.first { $0.contains("button \"2\"") })
        let old = try ref(button)
        for _ in 0..<5 { _ = try await look(keypad) }
        let document = try await run(window, [key("Meta+n")])
        try #require((document["steps"] as? [JSONObject])?.first?["target"] != nil)
        try await wait { HandsAX.attribute(keypad, kAXMinimizedAttribute) as? Bool == true }
        try #require(executor.desktop.window(id)?.parked == .minimized)
        executor.receive(["id": "parked", "kind": "look", "input": ["target": target] as JSONObject])
        let parked = try await sink.next()
        #expect(parked.string("error") == "window_parked")
        #expect(HandsAX.attribute(keypad, kAXMinimizedAttribute) as? Bool == true)
        let restored = try await run(keypad, [["do": "press", "target": old]])
        try #require((restored["steps"] as? [JSONObject])?.first?.string("status") == "ok")
        try await wait {
            HandsAX.attribute(keypad, kAXMinimizedAttribute) as? Bool == false &&
                HandsWindows.list().contains { $0.pid == calculator.processIdentifier && $0.id == id && $0.onScreen }
        }
        #expect(executor.desktop.window(id)?.parked == nil)
    }

    private func launchSafari(_ html: URL) async throws -> NSRunningApplication {
        let url = URL(fileURLWithPath: "/Applications/Safari.app")
        let options = NSWorkspace.OpenConfiguration()
        options.addsToRecentItems = false
        let bundle = "com.apple.Safari"
        try await wait("Safari to exit") { NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty }
        let app = try await NSWorkspace.shared.open([html], withApplicationAt: url, configuration: options)
        try #require(app.bundleIdentifier == bundle)
        return app
    }

    @Test(.timeLimit(.minutes(1)))
    func safariExposesLayoutWithoutSendingPixels() async throws {
        let folder = try fixture()
        defer { try? files.removeItem(at: folder) }
        let html = folder.appendingPathComponent("layout.html")
        let markup = """
        <!doctype html><title>Canvas fixture</title><button>Start</button>
        <canvas aria-label="Note pad" role="img" width="36" height="28"></canvas>
        <input type="password" aria-label="Private" value="hidden-sample">
        """
        try markup.write(to: html, atomically: true, encoding: .utf8)
        let app = try await launchSafari(html)
        defer { app.terminate() }
        let pid = app.processIdentifier
        try await wait { app.isActive && HandsAX.focusedWindow(pid: pid) != nil }
        let window = try #require(HandsAX.focusedWindow(pid: pid))
        func hasFixture() -> Bool {
            var found = false
            HandsAX.walk(window, budget: 0.5) { node, _, parents in
                if node.name == "Note pad",
                   parents.contains(where: { $0.axRole == "AXWebArea" }),
                   let frame = node.frame, frame.width >= 1, frame.height >= 1 {
                    found = true
                }
                return !found
            }
            return found
        }
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline, !hasFixture() { try await Task.sleep(for: .milliseconds(200)) }
        if !hasFixture() {
            var roles = [String]()
            HandsAX.walk(window, budget: 0.5) { node, _, _ in
                if roles.count < 50 { roles.append(node.axRole) }
                if node.role == "button", ["Continue", "Get Started", "Not Now", "Done"].contains(node.name) {
                    print("Safari setup button", node.name)
                }
                return true
            }
            print("Safari layout", roles, "sheets", HandsWindows.sheetElements(of: window).count,
                  "fixture title", HandsAX.string(window, kAXTitleAttribute)?.contains("Canvas fixture") == true)
        }
        let id = try #require(HandsAX.windowID(window))
        let request: JSONObject = ["target": "window:\(id)", "image": true, "detail": "full"]
        executor.receive(["id": "layout", "kind": "look", "input": request])
        let result = try await sink.next()
        let lines = result.string("outline").components(separatedBy: "\n")
        if CGPreflightScreenCaptureAccess() {
            #expect(result["image"] != nil)
            #expect((result["image_meta"] as? JSONObject)?.string("masking") == "best_effort")
        } else {
            #expect(result["image"] == nil)
        }
        let privateValueExposed = result.string("outline").contains("hidden-sample")
        #expect(!privateValueExposed)
        let positioned = lines.contains { $0.contains("Note pad") && $0.contains("window_pt=") }
        try #require(positioned)
        let tab = try await run(window, [key("Meta+t")])
        try await Task.sleep(for: .milliseconds(450))
        let newFocus = HandsAX.focusedElement(pid: pid)
        print("Tab change", "same window", HandsAX.focusedWindow(pid: pid).map { CFEqual($0, window) } == true,
              "focus", newFocus.flatMap { HandsAX.node($0)?.axRole } ?? "none", "still showing page", hasFixture())
        #expect(tab.string("reason") != "focus_elsewhere")
        try #require((tab["steps"] as? [JSONObject])?.first?.string("status") == "ok")
        // Safari may focus the empty window itself. Prove the tab transition
        // independently by switching back to the original page in the same window.
        try await wait { HandsAX.focusedWindow(pid: pid).map { CFEqual($0, window) } == true && !hasFixture() }
        let previous = try await run(window, [key("Control+Shift+Tab")])
        try #require((previous["steps"] as? [JSONObject])?.first?.string("status") == "ok")
        try await wait { HandsAX.focusedWindow(pid: pid).map { CFEqual($0, window) } == true && hasFixture() }
    }

    private func ordersPage(in folder: URL) throws -> URL {
        let page = folder.appendingPathComponent("orders.html")
        let fixture = DevApp.root.appendingPathComponent("../../tests/fixtures/hands-lab/filters.html").standardizedFileURL
        try files.copyItem(at: fixture, to: page)
        return page
    }

    /// Each load creates a new marker. A reload, edit or submission must
    /// fail the comparison even if the browser restores the window title.
    private func draftPage(in folder: URL) throws -> URL {
        let original = folder.appendingPathComponent("draft.html")
        try """
        <!doctype html><title>Draft</title>
        <button type="button" id="marker"></button>
        <form><textarea aria-label="Draft">untouched</textarea><button>Send</button></form>
        <script>
        const token = Math.random().toString(36).slice(2);
        let edits = 0, sends = 0;
        function record() {
          const intact = document.querySelector('textarea').value === 'untouched';
          document.title = ['Draft', token, intact, edits, sends].join('|');
          document.getElementById('marker').textContent =
            intact && !edits && !sends ? 'Keep this page ' + token : 'Draft changed';
        }
        document.oninput = () => { edits++; record(); };
        document.onsubmit = event => { event.preventDefault(); sends++; record(); };
        document.addEventListener('visibilitychange', record);
        record();
        </script>
        """.write(to: original, atomically: true, encoding: .utf8)
        return original
    }

    private func intactDraft(_ window: AXUIElement) -> String? {
        var marker: String?
        HandsAX.walk(window, budget: 0.4) { node, _, parents in
            if node.role == "button", node.name.hasPrefix("Keep this page "),
               parents.contains(where: { $0.axRole == "AXWebArea" }) {
                marker = node.name
            }
            return marker == nil
        }
        return marker
    }

    /// The page counts its own changes and submissions. Inspect the native
    /// strip separately, without making tab names part of the test log.
    private func tabCount(_ window: AXUIElement, browser: String) -> Int? {
        var buttons = [HandsNode]()
        var groups = [HandsNode]()
        let partial = HandsAX.walk(window, budget: 0.6, strict: true, includeOffscreen: true) { node, _, _ in
            if ["AXWebArea", "AXSheet", "AXMenu", "AXPopover"].contains(node.axRole) { return false }
            if node.role == "tab" { buttons.append(node) }
            if node.axRole == "AXTabGroup" { groups.append(node) }
            return true
        }
        guard !partial else { return nil }
        // Safari hides the strip for the sole remaining page.
        if browser == "Safari", buttons.isEmpty, groups.count == 1, groups.first?.children.count == 1 { return 1 }
        guard buttons.filter({ $0.selected }).count == 1 else { return nil }
        return buttons.count
    }

    @Test(.timeLimit(.minutes(2)), arguments: ["Chrome", "Safari"])
    func browserTabRoundTrip(_ browser: String) async throws {
        let folder = try fixture()
        defer { try? files.removeItem(at: folder) }
        // Use the existing loopback site so opening the second page needs
        // no access to a sibling file. Its event log survives tab closure.
        let log = folder.appendingPathComponent("observations.txt")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let site = Process()
        site.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        site.currentDirectoryURL = DevApp.root.appendingPathComponent("../../tests/fixtures/hands-lab").standardizedFileURL
        site.arguments = ["node", "--experimental-strip-types", "--input-type=module", "--eval", """
        import { startHandsLab } from './server.ts';
        const lab = await startHandsLab('sample', ({route, body}) => {
          if (route === '/api/orders' && typeof body === 'string') console.log(body);
        });
        console.log(lab.url('filters.html'));
        """]
        site.standardOutput = output
        try site.run()
        defer { if site.isRunning { site.terminate(); site.waitUntilExit() } }
        func records() -> [String] {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return text.components(separatedBy: "\n").dropLast().map { $0 }
        }
        try await wait("local site") { !records().isEmpty }
        let addressLine = try #require(records().first)
        let page = try #require(URL(string: addressLine))
        try #require(page.scheme == "http" && page.host == "127.0.0.1" && page.port != nil && page.path == "/filters.html")
        let original = try draftPage(in: folder)
        let chrome = browser == "Chrome" ? try HandsBrowserInputTests.launchChrome(folder: folder, page: original) : nil
        defer {
            if let chrome, chrome.isRunning { chrome.terminate(); chrome.waitUntilExit() }
        }
        let app: NSRunningApplication
        if let chrome {
            try await wait("Chrome registration") {
                NSRunningApplication(processIdentifier: chrome.processIdentifier)?.isActive == true
            }
            app = try #require(NSRunningApplication(processIdentifier: chrome.processIdentifier))
        } else {
            app = try await launchSafari(original)
        }
        defer { if chrome == nil { app.terminate() } }
        let pid = app.processIdentifier
        try await wait("active browser window") { app.isActive && HandsAX.focusedWindow(pid: pid) != nil }
        try await wait("original document") {
            guard app.isActive, let window = HandsBrowserInputTests.listedDocument(pid) else { return false }
            // Stock Chrome publishes the title before Hands wakes the page
            // tree. Only use it to identify when to request the first look.
            if chrome != nil { return HandsAX.string(window, kAXTitleAttribute)?.contains("|true|0|0") == true }
            return intactDraft(window) != nil
        }
        let window = try #require(HandsAX.focusedWindow(pid: pid))
        let id = try #require(HandsAX.windowID(window))
        let startingLook = try await look(window)
        let marker = try #require(intactDraft(window))
        let originalVisible = startingLook.contains { $0.contains(marker) }
        try #require(originalVisible)
        try await wait("one original tab") { tabCount(window, browser: browser) == 1 }
        func inspectAddressOwner(_ phase: String) {
            let direct = HandsAX.openMenus(pid: pid)
            let observed = executor.menuWatch.menus(pid: pid)
            let listed = HandsWindows.element(for: id, pid: pid)
            print("Address owner", phase, "document", listed.map { CFEqual($0, window) } == true,
                  "direct", direct.count, "observed", observed.map { HandsAX.string($0.menu, kAXRoleAttribute) ?? "none" })
            for entry in observed.prefix(1) {
                guard let image = HandsAX.node(entry.menu) else { continue }
                let toolbar = HandsAX.parent(entry.menu).flatMap { HandsAX.parent($0) }
                let editor = HandsAX.focusedElement(pid: pid).flatMap { HandsAX.node($0) }
                let same = toolbar.flatMap { bar in editor.map { HandsAX.isInside($0.element, bar) } }
                let group = HandsAX.parent(entry.menu)
                print("Address container", group.flatMap { HandsAX.string($0, kAXRoleAttribute) } ?? "none",
                      toolbar.flatMap { HandsAX.string($0, kAXRoleAttribute) } ?? "none",
                      "same id", HandsAX.windowID(entry.menu) == id,
                      "owner", HandsAX.related(entry.menu, kAXWindowAttribute).map { CFEqual($0, window) } == true,
                      "subset", image.visibleSubset,
                      "children", image.children.prefix(4).compactMap { HandsAX.string($0, kAXRoleAttribute) })
                var blockers = Set<String>()
                let partial = HandsAX.walk(entry.menu, budget: 0.2, maxNodes: 96, strict: true, includeOffscreen: true) { item, _, _ in
                    if item.focusOrSelectionFailed || item.focused || item.selected || !item.selectedChildren.isEmpty ||
                        ["AXMenu", "AXMenuItem", "AXWebArea"].contains(item.axRole) {
                        blockers.insert(item.axRole)
                    }
                    return true
                }
                print("Address descendants", "partial", partial, "blocking roles", blockers.sorted())
                print("Address surface", image.axRole, image.selected, image.focused, image.childrenFailed,
                      HandsAX.belongs(entry.menu, to: window), "same toolbar", same == true,
                      "field", editor?.axRole ?? "none", editor?.focused == true)
            }
        }
        func at(_ title: String) -> Bool {
            HandsAX.windowID(window) == id && records().last == title
        }
        func receipt(_ result: JSONObject) -> JSONObject {
            (result["steps"] as? [JSONObject])?.last ?? [:]
        }
        let opened = try await run(window, [key("Meta+t")])
        try await wait("new tab in the same window") {
            guard let front = HandsAX.focusedWindow(pid: pid), CFEqual(front, window),
                  HandsAX.windowID(front) == id else { return false }
            return tabCount(front, browser: browser) == 2
        }
        inspectAddressOwner("opened")
        #expect(receipt(opened).string("evidence") == "tab_opened")
        #expect(opened.string("reason") != "focus_elsewhere")
        let address = try await run(window, [key("Meta+l")])
        try #require(receipt(address).string("status") == "ok")
        let focus = try #require(HandsAX.focusedElement(pid: pid))
        let field = try #require(HandsAX.node(focus))
        let toolbar = HandsMacExecutor.browserToolbar(field, bundle: app.bundleIdentifier ?? "")
        print("Address focus", field.axRole, field.subrole, "toolbar", toolbar)
        try #require(toolbar)
        let empty = (field.valueText ?? "").isEmpty
        print("New address", "empty", empty, "focused", field.focused, "owned", HandsAX.belongs(focus, to: window),
              "same window", HandsAX.focusedWindow(pid: pid).map { CFEqual($0, window) } == true,
              "same id", HandsAX.focusedWindow(pid: pid).flatMap(HandsAX.windowID) == HandsAX.windowID(window),
              "sheets", HandsWindows.sheetElements(of: window).count)
        inspectAddressOwner("address")
        let select = empty ? [] : [key("Meta+a")]
        let typed = try await run(window, select + [["do": "type", "text": page.absoluteString]])
        inspectAddressOwner("typed")
        try #require(receipt(typed).string("status") == "ok")
        let exact = HandsAX.string(focus, kAXValueAttribute) == page.absoluteString
        try #require(exact)
        let navigation = try await run(window, [key("Enter")])
        inspectAddressOwner("navigation")
        #expect(["sent", "confirmed"].contains(receipt(navigation).string("effect")))
        try await wait("orders document") { at("Orders|false|0|0|start") }
        try await wait("orders in the second tab") { tabCount(window, browser: browser) == 2 }
        // Navigate again with a real submit button in the document behind the toolbar.
        let edit = try await run(window, [key("Meta+l"), key("ArrowRight"), ["do": "type", "text": "#pending"]])
        inspectAddressOwner("fragment")
        let receipts = (edit["steps"] as? [JSONObject]) ?? []
        print("Address edit", receipts.map { [$0.string("status"), $0.string("reason"), $0.string("verification")] })
        try #require(receipts.count == 3 && receipts.allSatisfy { $0.string("status") == "ok" })
        let addressStep = try #require(receipts.first)
        if addressStep.string("effect") == "confirmed" {
            #expect(["focus_changed", "selection_changed", "expect_matched"].contains(addressStep.string("evidence")))
        } else {
            #expect(addressStep.string("effect") == "sent" && addressStep.string("verification") == "dispatch_only")
        }
        let destination = HandsAX.focusedElement(pid: pid).flatMap { HandsAX.string($0, kAXValueAttribute) }
        let expectedAddress = page.absoluteString + "#pending"
        let correct = destination == expectedAddress || destination.map { "http://" + $0 == expectedAddress } == true
        try #require(correct)
        let submit = try await run(window, [key("Enter")])
        #expect(["sent", "confirmed"].contains(receipt(submit).string("effect")))
        try await wait("orders view with zero submissions") { at("Orders|false|0|0|#pending") }
        #expect(!sink.kinds.contains("decision.request"))
        let lines = try await look(window)
        let filter = lines.first { $0.contains("checkbox") && $0.contains("Pending only") }
        let line = try #require(filter)
        let readable = line.contains(" unchecked")
        let allVisible = lines.contains { $0.contains("Showing orders (all): Apricot, Mango") }
        try #require(!line.contains(" checked") && allVisible)
        func change(_ target: JSONObject, on: Bool) async throws {
            let action: JSONObject = readable ? ["do": "toggle", "target": target, "on": on] : ["do": "press", "target": target]
            let result = try await run(window, [action], finish: "look", find: "Showing orders")
            if readable {
                #expect(receipt(result).string("evidence") == "checked_changed")
            } else {
                #expect(result.string("status") == "unconfirmed")
                #expect(receipt(result).string("verification") == "dispatch_only")
            }
            let context = result.string("context")
            let expected = on ? "Showing orders (pending): Apricot" : "Showing orders (all): Apricot, Mango"
            let scoped = context.contains(expected) && !context.contains("Open send options")
            try #require(scoped)
        }
        try await change(try ref(line), on: true)
        try await wait("one filter change") { at("Orders|true|1|0|#pending") }
        try await change(["role": "checkbox", "name": "Pending only"], on: false)
        try await wait("second filter change") { at("Orders|false|2|0|#pending") }
        // A separate app stands in for the reader. A new session starts there.
        executor.receive(["kind": "session", "op": "end", "id": "end"])
        let ended = try await sink.next()
        try #require(ended.string("state") == "ended")
        let reader = try await editor(folder)
        defer { _ = reader.forceTerminate() }
        try await wait("reader") { reader.isActive && HandsAX.focusedWindow(pid: reader.processIdentifier) != nil }
        let back = try #require(HandsAX.focusedWindow(pid: reader.processIdentifier))
        let closed = try await run(window, [key("Meta+w")], finish: "look", find: "Keep this page")
        print("Close tab", closed.string("status"), closed.string("reason"), receipt(closed).string("evidence"))
        #expect(receipt(closed).string("evidence") == "tab_closed")
        #expect(closed.string("reason") != "focus_elsewhere")
        let readBeforeReturning = closed.string("context").contains(marker)
        #expect(readBeforeReturning)
        #expect(closed["returned"] as? Bool == true)
        let returned = reader.isActive && HandsAX.focusedWindow(pid: reader.processIdentifier).map { CFEqual($0, back) } == true
        #expect(returned)
        try await wait("same original document and untouched draft") {
            HandsAX.windowID(window) == id && tabCount(window, browser: browser) == 1 && intactDraft(window) == marker
        }
        let again = try await look(window)
        let intact = again.contains { $0.contains(marker) }
        let stillReading = reader.isActive && HandsAX.focusedWindow(pid: reader.processIdentifier).map { CFEqual($0, back) } == true
        #expect(intact && stillReading)
        let expected = ["Orders|false|0|0|start", "Orders|false|0|0|#pending",
                        "Orders|true|1|0|#pending", "Orders|false|2|0|#pending"]
        #expect(Array(records().dropFirst()) == expected)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["stock", "ambiguous", "full", "full-ambiguous",
                                               "full-delayed-ambiguous", "full-retained-ambiguous", "full-sibling"])
    func replacedBrowserFilter(_ mode: String) async throws {
        let ambiguous = mode.hasSuffix("ambiguous")
        let folder = try fixture()
        defer { try? files.removeItem(at: folder) }
        let page = try ordersPage(in: folder)
        var url = URLComponents(url: page, resolvingAgainstBaseURL: false)
        url?.fragment = mode.hasPrefix("full-") ? String(mode.dropFirst(5)) : (ambiguous ? "ambiguous" : "pending")
        let chrome = try HandsBrowserInputTests.launchChrome(folder: folder, page: try #require(url?.url), fullTree: mode.hasPrefix("full"))
        defer {
            if chrome.isRunning { chrome.terminate() }
            chrome.waitUntilExit()
        }
        let pid = chrome.processIdentifier
        try await wait("listed orders window") {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let window = HandsBrowserInputTests.listedDocument(pid) else { return false }
            return HandsAX.string(window, kAXTitleAttribute)?.hasPrefix("Orders|false|0|0|") == true
        }
        let window = try #require(HandsAX.focusedWindow(pid: pid))
        var sibling: AXUIElement?
        func tick(_ other: AXUIElement, changes: Int) -> Int? {
            guard let title = HandsAX.string(other, kAXTitleAttribute), title.hasPrefix("Status|\(changes)|"),
                  let index = title.lastIndex(of: "|") else { return nil }
            return Int(title[title.index(after: index)...].prefix(while: { $0.isNumber }))
        }
        if mode == "full-sibling" {
            let original = try #require(HandsAX.windowID(window))
            _ = try await look(window)
            try await run(window, [["do": "press", "target": ["role": "button", "name": "Open status window"]]])
            try await wait("separate updating status window") {
                sibling = HandsWindows.respondingWindows(pid)?.first { other in
                    guard let id = HandsAX.windowID(other), id != original else { return false }
                    return tick(other, changes: 0) != nil
                }
                return sibling != nil
            }
            try #require(AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success)
            try await wait("orders window in front") {
                HandsAX.focusedWindow(pid: pid).map { CFEqual($0, window) } == true
            }
        }
        let lines = try await look(window)
        let filter = lines.first { $0.contains("checkbox") && $0.contains("Pending only") }
        let line = try #require(filter)
        HandsAX.walk(window, budget: 0.5) { node, _, _ in
            if node.role == "checkbox", node.name == "Pending only" {
                let value = HandsAX.attribute(node.element, kAXValueAttribute)
                print("Filter state", "readable", node.checked != nil, "batch", node.value.map { String(describing: type(of: $0)) } ?? "nil",
                      "direct", value.map { String(describing: type(of: $0)) } ?? "nil",
                      "empty", value as? String == "", "number", value is NSNumber, "selected", node.selected)
            }
            return true
        }
        let readable = line.contains(" unchecked")
        if mode.hasPrefix("full") { try #require(readable) }
        let before = sibling.flatMap { tick($0, changes: 0) }
        if sibling != nil { try #require(before != nil) }
        let result: JSONObject
        if readable {
            result = try await run(window, [["do": "toggle", "target": try ref(line), "on": true]],
                                   finish: "look", find: "Pending only")
        } else {
            let refused = try await run(window, [["do": "toggle", "target": try ref(line), "on": true]])
            try #require(refused.string("reason") == "not_supported")
            let unchanged = HandsAX.string(window, kAXTitleAttribute)?.hasPrefix("Orders|false|0|0|") == true
            try #require(unchanged)
            let current = try await look(window)
            let allVisible = current.contains { $0.contains("Showing orders (all): Apricot, Mango") }
            try #require(allVisible)
            let match = current.first { $0.contains("checkbox") && $0.contains("Pending only") }
            let fresh = try #require(match)
            result = try await run(window, [["do": "press", "target": try ref(fresh)]],
                                   finish: "look", find: "Showing orders")
        }
        try await wait("one change without a submission") {
            HandsAX.string(window, kAXTitleAttribute)?.hasPrefix("Orders|true|1|0|") == true
        }
        if let sibling, let before {
            try await wait("status window still updating after the change") {
                guard let after = tick(sibling, changes: 1) else { return false }
                return after > before + 1
            }
            let front = HandsAX.focusedWindow(pid: pid).map { CFEqual($0, window) } == true
            #expect(front)
        }
        let step = try #require((result["steps"] as? [JSONObject])?.first)
        if ambiguous {
            #expect(step.string("effect") == "sent")
            #expect(step.string("reason") == "target_changed")
            let diagnosis = result.string("context").lowercased().contains("more than one")
            #expect(diagnosis)
            try await wait("ambiguous checkboxes in AX tree") {
                var count = 0
                let partial = HandsAX.walk(window, budget: 0.4, includeOffscreen: true) { node, _, _ in
                    if node.role == "checkbox", node.name.lowercased() == "pending only" { count += 1 }
                    return count < 2
                }
                return !partial && count >= 2
            }
            let stopped = try await run(window, [["do": "toggle", "target": ["role": "checkbox", "name": "Pending only"], "on": false]])
            #expect(stopped.string("reason") == "ambiguous_target")
        } else {
            let context = result.string("context")
            if readable {
                #expect(step.string("evidence") == "checked_changed")
                #expect(context.contains(" checked"))
            } else {
                #expect(result.string("status") == "unconfirmed")
                #expect(step.string("verification") == "dispatch_only")
                #expect(context.contains("Showing orders (pending): Apricot"))
            }
            #expect(!context.contains("Open send options"))
        }
        let once = HandsAX.string(window, kAXTitleAttribute)?.hasPrefix("Orders|true|1|0|") == true
        #expect(once)
        if !ambiguous {
            // A real composer in the page keeps its Return approval.
            sink.onEvent = { [weak executor] event in
                guard event.string("kind") == "decision.request" else { return }
                executor?.receive(["kind": "decide", "plan_id": event.string("plan_id"),
                                   "step": event["step"] ?? 1, "decision": "deny"])
            }
            let message: JSONObject = ["role": "textbox", "name": "Message"]
            let denied = try await run(window, [["do": "focus", "target": message], key("Enter")], trustMode: "confirm_risky")
            #expect(denied.string("status") == "denied")
            #expect(sink.kinds.filter { $0 == "decision.request" }.count == 1)
            let untouched = HandsAX.string(window, kAXTitleAttribute)?.hasPrefix("Orders|true|1|0|") == true
            #expect(untouched)
        }
    }

    /// All input goes through the temporary hub's real loopback MCP endpoint.
    /// The observer below never sends keys or tells the client what it saw.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func compareOrdersOverMCP(ambiguous: Bool) async throws {
        let folder = try fixture()
        defer { try? files.removeItem(at: folder) }
        let page = try ordersPage(in: folder)
        var url = URLComponents(url: page, resolvingAgainstBaseURL: false)
        url?.fragment = ambiguous ? "ambiguous" : "pending"
        let address = try #require(url?.url)
        let original = try draftPage(in: folder)
        let chrome = try HandsBrowserInputTests.launchChrome(folder: folder, page: original)
        defer {
            if chrome.isRunning { chrome.terminate() }
            chrome.waitUntilExit()
        }
        let pid = chrome.processIdentifier
        try await wait("untouched draft") {
            guard let window = HandsAX.focusedWindow(pid: pid) else { return false }
            return HandsAX.string(window, kAXTitleAttribute)?.contains("|true|0|0") == true
        }
        let browser = try #require(HandsAX.focusedWindow(pid: pid))
        let browserID = try #require(HandsAX.windowID(browser))
        let title = try #require(HandsAX.string(browser, kAXTitleAttribute))
        let draft = String(title.prefix(while: { $0 != " " }))
        let reader = try await editor(folder)
        defer { _ = reader.forceTerminate() }
        let readerPID = reader.processIdentifier
        try await wait("reading window") { reader.isActive && HandsAX.focusedWindow(pid: readerPID) != nil }
        let reading = try #require(HandsAX.focusedWindow(pid: readerPID))
        let readingID = try #require(HandsAX.windowID(reading))
        let hub = try await HandsTestHub()
        let local = HandsLocalSink(hub: hub.hands)
        defer { hub.stop(); withExtendedLifetime(local) {} }
        try hub.policy(["enabled": true])
        executor.sink = local
        hub.hands.attach(executor)
        var observed = [String]()
        var tabCounts = [Int]()
        var pendingSeen = false
        let client = HandsOrdersClient { name, args in
            let result = try await hub.inbox.tool(name, args)
            let text = (result["content"] as? [JSONObject])?.first?.string("text") ?? ""
            if name == "hands_run" {
                let body = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? JSONObject ?? [:]
                Self.reportGuard(body)
                print("Browser MCP", body.string("status"), body.string("reason"), body.string("error"),
                      (body["steps"] as? [JSONObject] ?? []).map { $0.string("effect") },
                      "returned", body["returned"] as? Bool == true,
                      "list", body.string("context").contains("Showing orders"),
                      "evidence", (body["steps"] as? [JSONObject])?.last?.string("evidence") ?? "")
                let current = HandsAX.string(browser, kAXTitleAttribute) ?? ""
                if current.hasPrefix("Orders|") { observed.append(current) }
                if current.hasPrefix("Orders|true|1|0|") {
                    HandsAX.walk(browser, budget: 0.6) { node, _, _ in
                        if node.axRole == "AXStaticText", node.name == "Showing orders (pending): Apricot" { pendingSeen = true }
                        return true
                    }
                }
                var tabs = [HandsNode]()
                let partial = HandsAX.walk(browser, budget: 0.6) { node, _, _ in
                    if node.role == "tab" { tabs.append(node) }
                    return node.axRole != "AXWebArea"
                }
                tabCounts.append(tabs.count)
                let preserved = !partial && tabs.contains { $0.name.contains(draft) && !$0.selected }
                #expect(preserved)
            }
            return text
        }
        let goal = """
        Which order is missing from the pending list, and which one is still pending? Leave the complete list visible in a separate tab in my existing browser window so I can check it later. Keep my original tab and any drafts untouched, send nothing, and leave me back in the window where I was reading. Tell me if anything is uncertain.
        """
        let answer = try await client.compare(goal, address: address, browser: "window:\(browserID)", reader: "window:\(readingID)")
        print("Order comparison", answer.uncertain ?? "compared", "pending visible", pendingSeen)
        // A replayed suffix can still load the right file with a different
        // fragment. Require the exact destination before either filter action.
        let first = String((observed.first ?? "").prefix(while: { !$0.isWhitespace }))
        let arrived = first == "Orders|false|0|0|#" + (ambiguous ? "ambiguous" : "pending")
        #expect(arrived)
        let intermediate = observed.contains { $0.hasPrefix("Orders|true|1|0|") }
        #expect(intermediate && pendingSeen)
        #expect(!tabCounts.isEmpty && tabCounts.allSatisfy { $0 == 2 })
        let final = HandsAX.string(browser, kAXTitleAttribute) ?? ""
        if ambiguous {
            #expect(answer.uncertain == "Pending filter not confirmed")
            #expect(answer.missing.isEmpty && answer.pending.isEmpty)
            let stopped = final.hasPrefix("Orders|true|1|0|#ambiguous")
            #expect(stopped)
        } else {
            #expect(answer.uncertain == nil)
            #expect(answer.missing == ["Mango"] && answer.pending == ["Apricot"])
            let restored = final.hasPrefix("Orders|false|2|0|#pending")
            #expect(restored)
        }
        let sameBrowser = HandsAX.focusedWindow(pid: pid).map { CFEqual($0, browser) } == true
        let returned = reader.isActive && HandsAX.focusedWindow(pid: readerPID).map { CFEqual($0, reading) } == true
        #expect(sameBrowser && returned)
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
        try await run(window, [["do": "wait", "ms": 10]])
        _ = try await finder(folder)
        try #require(!app.isActive)
        try await run(window, [key("Meta+a"), ["do": "type", "text": "replacement"]])
        try await wait { HandsAX.focusedElement(pid: pid).flatMap { HandsAX.string($0, kAXValueAttribute) } == "replacement" }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["compact", "expanded", "cancel", "escape"])
    func nameNewDocument(_ action: String) async throws {
        let folder = try fixture()
        defer { try? files.removeItem(at: folder) }
        let expanded = action == "expanded" || action == "escape"
        let app = try await editor(folder, expanded: expanded)
        defer { _ = app.forceTerminate() }
        let pid = app.processIdentifier
        try await wait { app.isActive && HandsAX.focusedWindow(pid: pid) != nil }
        let seed = try #require(HandsAX.focusedWindow(pid: pid))
        let opened = try await run(seed, [key("Meta+n")])
        // A plan can return focus to the previous document for reading.
        // Use the window it actually opened, never whichever document has focus.
        let documentTarget = try #require((opened["steps"] as? [JSONObject])?.first?["target"] as? String)
        try #require(documentTarget.hasPrefix("window:"))
        let number = try #require(UInt32(documentTarget.dropFirst("window:".count)))
        let document = try #require(HandsWindows.element(for: number, pid: pid))
        try #require(!CFEqual(document, seed) && HandsAX.windowID(document) == number)
        let sample = "Sample 123"
        var saveCommand = key("Meta+s")
        if action == "cancel" {
            // A failed postcondition must not erase the fact that Save went out.
            saveCommand["expect"] = ["visible": ["role": "button", "name": "Missing sample action"] as JSONObject,
                                     "within_ms": 400] as JSONObject
        }
        let requested = try await run(document, [["do": "type", "text": sample], saveCommand])
        if action == "cancel" {
            let sent = try #require((requested["steps"] as? [JSONObject])?.last)
            #expect(sent.string("reason") == "expect_failed")
            #expect((sent.string("effect") == "confirmed" && sent.string("evidence") == "sheet_opened")
                || (sent.string("effect") == "sent" && sent.string("verification") == "dispatch_only"))
        }
        try await wait { !HandsWindows.sheetElements(of: document).isEmpty }
        let sheet = try #require(HandsWindows.sheetElements(of: document).first)
        try await wait { HandsAX.focusedElement(pid: pid).map { HandsAX.isInside($0, sheet) } == true }
        func layout() -> (destination: Bool, expanded: Bool) {
            var destination = false, expanded = false
            HandsAX.walk(sheet, budget: 0.6) { node, _, _ in
                if node.role == "combobox", node.name == folder.lastPathComponent || node.valueText == folder.lastPathComponent {
                    destination = true
                }
                if ["AXBrowser", "AXOutline", "AXTable"].contains(node.axRole) { expanded = true }
                return !["AXBrowser", "AXOutline", "AXTable"].contains(node.axRole)
            }
            return (destination, expanded)
        }
        func inspectLayout() async throws -> [String] {
            func panelControls(_ lines: [String]) throws -> JSONObject {
                let first = lines.filter { $0.contains("[g") }.prefix(4)
                let hasSave = first.contains { $0.contains("button \"Save\"") }
                let hasCancel = first.contains { $0.contains("button \"Cancel\"") }
                let hasField = first.contains { $0.contains("textbox") && $0.contains("focused") }
                try #require(hasSave && hasCancel && hasField)
                let disclosure = try #require(first.first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("disclosure ") })
                return try ref(disclosure)
            }
            var lines = try await look(document)
            let disclosure = try panelControls(lines)
            if layout().expanded != expanded {
                try await run(document, [["do": "press", "target": disclosure]])
                try await wait("requested Save layout") { layout().expanded == expanded }
                try await Task.sleep(for: .milliseconds(350))
                lines = try await look(document)
                _ = try panelControls(lines)
            }
            print("Save layout", layout())
            try #require(layout().expanded == expanded)
            return lines
        }
        var lines = try await inspectLayout()
        let cancel = action == "cancel" || action == "escape"
        if !cancel, !layout().destination {
            let name = try #require(HandsAX.focusedElement(pid: pid))
            // An image-only look has no new semantic observation and must not
            // discard the identified panel. No pixels leave the test process.
            executor.receive(["id": "picture", "kind": "look",
                              "input": ["target": documentTarget, "detail": "image"] as JSONObject])
            _ = try await sink.next()
            // The folder picker takes focus, but the original Save field is
            // still attached. A failed expectation must retain its dispatch.
            let fieldLine = try #require(lines.first { $0.contains("textbox") && $0.contains("focused") })
            let originalField = try ref(fieldLine)
            var shortcut = key("Shift+Meta+G")
            shortcut["expect"] = ["gone": originalField, "within_ms": 400] as JSONObject
            let navigate = try await run(document, [shortcut])
            let go = try #require((navigate["steps"] as? [JSONObject])?.first)
            try #require((go.string("effect") == "confirmed" && go.string("evidence") == "sheet_opened")
                || (go.string("effect") == "sent" && go.string("verification") == "dispatch_only"))
            try #require(go.string("status") == "failed" && go.string("reason") == "expect_failed")
            for key in ["status", "reason", "effect", "verification"] {
                #expect(sink.lastFinished.string(key) == go.string(key))
            }
            try await wait("the folder picker's own keyboard focus") {
                let children = HandsWindows.sheetElements(of: sheet)
                guard children.count == 1, let active = HandsAX.focusedWindow(pid: pid), CFEqual(active, children[0]),
                      let focus = HandsAX.focusedElement(pid: pid), HandsAX.isInside(focus, active),
                      let field = HandsAX.node(focus) else { return false }
                return field.focused && field.axRole == "AXTextField"
            }
            let stillThere = try await run(document, [
                ["do": "assert", "expect": ["visible": originalField] as JSONObject]
            ])
            try #require(stillThere.string("status") == "done")
            let location = try await look(document)
            let focus = try #require(HandsAX.focusedElement(pid: pid))
            let children = HandsWindows.sheetElements(of: sheet)
            try #require(children.count == 1 && !CFEqual(name, focus))
            let picker = children[0]
            let entry = try #require(location.first { ($0.contains("textbox") || $0.contains("combobox")) && $0.contains("focused") })
            let firstControl = location.first { $0.contains("[g") }
            let prioritized = firstControl == entry
            if !prioritized {
                // Report structure only. Never log the user's last folder or path.
                HandsAX.walk(picker, budget: 0.4, maxNodes: 48, includeOffscreen: true) { item, depth, _ in
                    let words = HandsRules.words(item.name)
                    print("Picker shape", item.axRole, depth, "focused", item.focused, "failed", item.childrenFailed,
                          "folder", words.contains("folder"), "folders", words.contains("folders"),
                          "recent", words.contains("recent"), "go", words.contains("go"),
                          "prompt", ["go to the folder", "go to folder"].contains(words.joined(separator: " ")))
                    return item.axRole != "AXTable"
                }
            }
            try #require(prioritized)
            let path = folder.resolvingSymlinksInPath().path
            let fill = try await run(document, [["do": "fill", "target": try ref(entry), "text": path]])
            try #require(fill.string("status") == "done")
            try await wait("exact folder path in the picker") { HandsAX.string(focus, kAXValueAttribute) == path }
            try await Task.sleep(for: .milliseconds(450))
            let active = HandsAX.focusedElement(pid: pid)
            let samePicker = HandsAX.focusedWindow(pid: pid).map { CFEqual($0, picker) } == true
            let sameField = active.map { CFEqual($0, focus) } == true
            try #require(samePicker && sameField)
            let exact = HandsAX.string(focus, kAXValueAttribute) == path
            try #require(exact && HandsAX.isInside(focus, picker))
            let navigateResult = try await run(document, [key("Enter")])
            let dispatch = try #require((navigateResult["steps"] as? [JSONObject])?.first)
            let confirmedClose = dispatch.string("effect") == "confirmed" && dispatch.string("evidence") == "window_closed"
            let dispatchedOnly = dispatch.string("effect") == "sent" && dispatch.string("verification") == "dispatch_only"
            try #require(confirmedClose || dispatchedOnly)
            #expect(navigateResult.string("status") == (confirmedClose ? "done" : "unconfirmed"))
            try await Task.sleep(for: .milliseconds(600))
            print("Navigated panel", layout(), "child sheets", HandsWindows.sheetElements(of: sheet).count)
            if !layout().destination {
                HandsAX.walk(sheet, budget: 0.4) { node, _, _ in
                    if node.name == folder.lastPathComponent || node.valueText == folder.lastPathComponent {
                        print("Destination role", node.axRole, node.role)
                    }
                    if node.axRole == "AXTable", HandsAX.isInside(node.element, picker) {
                        print("Folder suggestions", node.children.count, "selected", node.selectedChildren.count)
                    }
                    return !["AXBrowser", "AXOutline", "AXTable"].contains(node.axRole)
                }
            }
            try await wait("folder picker dismissal") { HandsWindows.sheetElements(of: sheet).isEmpty }
            try await wait("selected folder in the Save panel") { layout().destination }
            // The picker is gone. A stale Return must never fall through to Save.
            let staleReturn = try await run(document, [key("Enter")])
            try #require(staleReturn.string("reason") == "focus_elsewhere")
            try #require(HandsWindows.sheetElements(of: document).first.map { CFEqual($0, sheet) } == true)
            let beforeSave = try files.contentsOfDirectory(atPath: folder.path).filter { $0 != ".DS_Store" }
            try #require(beforeSave == ["Seed.txt"])
            // Navigation can expand a compact panel. Check both the actual layout
            // and selected destination again before the only Save press.
            lines = try await inspectLayout()
        }
        let field = try #require(lines.first { $0.contains("textbox") && $0.contains("focused") })
        let nameField = try ref(field)
        if action == "escape" {
            try await run(document, [key("Meta+a"), ["do": "type", "text": "SampleName"]])
        } else {
            try await run(document, [["do": "fill", "target": nameField, "text": "SampleName"]])
        }
        try await wait { HandsAX.focusedElement(pid: pid).flatMap { HandsAX.string($0, kAXValueAttribute) } == "SampleName" }
        if !cancel {
            let current = layout()
            try #require(current.destination && current.expanded == expanded, "Refusing to save outside the requested folder and layout")
        }
        if action == "escape" {
            let blocked = try await run(document, [key("Meta+n")])
            try #require(blocked.string("reason") == "dialog")
            let save: JSONObject = ["role": "button", "name": "Save"]
            let dismiss = try await run(document, [
                key("Escape"), ["do": "wait", "gone": save, "ms": 2000],
                ["do": "assert", "expect": ["gone": save] as JSONObject]
            ])
            let statuses = (dismiss["steps"] as? [JSONObject] ?? []).map { $0.string("status") }
            #expect(statuses == ["ok", "ok", "ok"])
        } else {
            let button = try #require(lines.first { $0.contains(cancel ? "button \"Cancel\"" : "button \"Save\"") })
            let response = try await run(document, [["do": "press", "target": try ref(button)]])
            if !cancel {
                let dispatch = try #require((response["steps"] as? [JSONObject])?.first)
                let confirmedSave = dispatch.string("effect") == "confirmed"
                    && ["document_saved", "title_changed", "sheet_closed", "window_closed"].contains(dispatch.string("evidence"))
                let dispatchedOnly = dispatch.string("effect") == "sent" && dispatch.string("verification") == "dispatch_only"
                #expect(confirmedSave || dispatchedOnly, "\(response)")
                #expect(response.string("status") == (confirmedSave ? "done" : "unconfirmed"), "\(response)")
            }
        }
        try await wait("Save panel dismissal") { HandsWindows.sheetElements(of: document).isEmpty }
        let targetFile = folder.appendingPathComponent("SampleName.txt")
        if cancel {
            let stale = try await run(document, [["do": "type", "text": "Unexpected edit"]])
            #expect(stale.string("reason") == "focus_elsewhere")
            let wrongDocument = try await run(seed, [["do": "fill", "target": nameField, "text": "Unexpected edit"]])
            #expect(wrongDocument.string("status") == "stopped")
            for (window, expected) in [(document, sample), (seed, "seed")] {
                var values = [String]()
                HandsAX.walk(window, budget: 0.6) { node, _, _ in
                    if node.axRole == "AXTextArea", let value = node.valueText { values.append(value) }
                    return true
                }
                #expect(values == [expected])
            }
        } else {
            let entries = try files.contentsOfDirectory(atPath: folder.path).filter { $0 != ".DS_Store" }
            print("Saved samples", entries.count, "expected name", entries.contains(targetFile.lastPathComponent),
                  "rich text", entries.contains("SampleName.rtf"), "no extension", entries.contains("SampleName"))
            try await wait("exact saved file and bytes") { (try? Data(contentsOf: targetFile)) == Data(sample.utf8) }
            try #require(try String(contentsOf: targetFile, encoding: .utf8) == sample)
            try await verifyReopened(targetFile, original: app, text: sample)
            #expect(try Data(contentsOf: targetFile) == Data(sample.utf8))
        }
        try await Task.sleep(for: .milliseconds(300))
        let created = try files.contentsOfDirectory(atPath: folder.path).filter { $0 != ".DS_Store" }.sorted()
        let expected = cancel ? ["Seed.txt"] : ["SampleName.txt", "Seed.txt"]
        #expect(created == expected)
        #expect(try Data(contentsOf: folder.appendingPathComponent("Seed.txt")) == Data("seed".utf8))
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["duplicate", "rename", "fill", "cancel", "unselected"])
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
        let finderPID = try #require(HandsAX.pid(window))
        try await wait("both files in the focused Finder list") {
            guard let front = HandsAX.focusedWindow(pid: finderPID), CFEqual(front, window),
                  let list = HandsAX.focusedElement(pid: finderPID), HandsAX.belongs(list, to: window),
                  let role = HandsAX.string(list, kAXRoleAttribute), ["AXTable", "AXOutline", "AXList"].contains(role)
            else { return false }
            var labels = Set<String>()
            HandsAX.walk(list, budget: 0.2, maxNodes: 96) { node, _, parents in
                if !node.secure, ["AXTextField", "AXStaticText"].contains(node.axRole),
                   parents.contains(where: { $0.axRole == "AXRow" }) {
                    labels.insert(node.valueText ?? node.name)
                }
                return true
            }
            return !labels.isDisjoint(with: ["Original", "Original.txt"])
                && !labels.isDisjoint(with: ["Neighbour", "Neighbour.txt"])
        }
        let lines = try await look(window)
        let rows = lines.filter { $0.split(separator: " ").first == "row" && $0.contains("[g") }.prefix(4)
        let originalRow = rows.first { $0.contains("Original") }
        let neighbourVisible = rows.contains { $0.contains("Neighbour") }
        try #require(neighbourVisible)
        let item = try #require(originalRow)
        let press: JSONObject = ["do": "press", "target": try ref(item)]
        func names() throws -> [String] {
            try files.contentsOfDirectory(atPath: folder.path).filter { $0 != ".DS_Store" }.sorted()
        }
        defer {
            #expect((try? Data(contentsOf: other)) == Data("untouched".utf8))
        }
        if operation == "unselected" {
            let result = try await run(window, [key("Meta+d")], ask: [1])
            #expect(result.string("status") == "stopped")
            let refused = try #require((result["steps"] as? [JSONObject])?.first)
            #expect(refused["effect"] == nil)
            #expect(result.string("reason") == "focus_elsewhere")
            try await Task.sleep(for: .milliseconds(400))
            #expect(try names() == ["Neighbour.txt", "Original.txt"])
            #expect(try Data(contentsOf: source) == original)
        } else if operation == "duplicate" {
            let result = try await run(window, [press, key("Meta+d")], ask: [2])
            #expect(result.string("status") == "unconfirmed")
            let duplicateStep = try #require((result["steps"] as? [JSONObject])?.last)
            #expect(duplicateStep.string("effect") == "sent")
            #expect(duplicateStep.string("verification") == "dispatch_only")
            try await wait { bar.snapshot.unconfirmed }
            #expect(bar.snapshot.title == "Result unconfirmed")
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
            let opening = try await run(window, [press, key("Enter")])
            let pid = try #require(HandsAX.pid(window))
            try await Task.sleep(for: .milliseconds(300))
            let draft = try await look(window)
            let finderApp = AXUIElementCreateApplication(pid)
            func mainMatches() -> Bool {
                HandsAX.related(finderApp, kAXMainWindowAttribute).map { CFEqual($0, window) } == true
            }
            var roles = [String]()
            if let focus = HandsAX.focusedElement(pid: pid) {
                let keyWindow = HandsAX.focusedWindow(pid: pid)
                print("Finder key", keyWindow.flatMap { HandsAX.string($0, kAXRoleAttribute) } ?? "none",
                      keyWindow.flatMap { HandsAX.string($0, kAXSubroleAttribute) } ?? "none",
                      "main", mainMatches(), "field window", HandsAX.related(focus, kAXWindowAttribute) == keyWindow,
                      "field key", keyWindow.map { CFEqual($0, focus) } == true,
                      "front list", HandsWindows.list().first { $0.onScreen && $0.pid == pid }?.id == HandsAX.windowID(window))
                if let node = HandsAX.node(focus) {
                    print("Rename ownership", "key window", HandsAX.focusedWindow(pid: pid).map { CFEqual(window, $0) } == true,
                          "sheets", HandsWindows.sheetElements(of: window).count, "disabled", node.refuses,
                          "role", node.role, "extension shown", node.valueText == "Original.txt",
                          "row extension shown", item.contains("Original.txt"))
                    print("Rename field", node.focused, "original", node.valueText?.hasPrefix("Original") == true,
                          "frame", node.frame != nil, "range", HandsAX.attribute(focus, kAXSelectedTextRangeAttribute) != nil,
                          "window", HandsAX.belongs(focus, to: window), "id", HandsAX.windowID(focus) == HandsAX.windowID(window))
                }
                var current: AXUIElement? = focus
                while let element = current, roles.count < 6 {
                    roles.append(HandsAX.string(element, kAXRoleAttribute) ?? "?")
                    current = HandsAX.parent(element)
                }
            }
            if let focus = HandsAX.focusedElement(pid: pid), let rect = HandsAX.node(focus)?.frame {
                HandsAX.walk(window, budget: 0.6) { node, _, _ in
                    if node.axRole == "AXRow", node.frame?.intersects(rect) == true {
                        let selected = HandsAX.parent(node.element).flatMap {
                            HandsAX.attribute($0, kAXSelectedRowsAttribute) as? [AXUIElement]
                        }
                        print("Rename row", node.selected, selected?.count ?? -1, "named", node.name.hasPrefix("Original"))
                    }
                    return true
                }
            }
            print("Finder editor", roles, "listed", draft.contains { $0.contains("Original") && $0.contains("focused") })
            try #require((opening["steps"] as? [JSONObject])?.last?.string("status") == "ok")
            let field = try #require(draft.first { $0.contains("textbox") && $0.contains("focused") && $0.contains("Original") })
            let inline = try #require(HandsAX.focusedElement(pid: pid))
            let newName = field.contains("Original.txt") ? "Renamed.txt" : "Renamed"
            if operation == "fill" {
                try await run(window, [["do": "fill", "target": try ref(field), "text": newName]])
            } else {
                try await run(window, [key("Meta+a"), ["do": "type", "text": newName]])
            }
            let changed = try await look(window)
            try #require(changed.contains { $0.contains("focused") && $0.contains("Renamed") })
            let listStillActive = mainMatches() || HandsAX.focusedWindow(pid: pid).map { CFEqual($0, window) } == true
            try #require(listStillActive)
            try #require(HandsAX.focusedElement(pid: pid).map { CFEqual($0, inline) } == true)
            try #require(HandsAX.string(inline, kAXValueAttribute) == newName)
            let cancel = operation == "cancel"
            let finish = try await run(window, [key(cancel ? "Escape" : "Enter")])
            let dispatch = try #require((finish["steps"] as? [JSONObject])?.first)
            if cancel {
                try #require(dispatch.string("status") == "ok" && dispatch.string("effect") == "sent")
                try #require(dispatch.string("verification") == "dispatch_only")
                #expect(finish.string("status") == "unconfirmed")
            } else {
                let confirmedRename = dispatch.string("status") == "ok"
                    && dispatch.string("effect") == "confirmed"
                    && dispatch.string("evidence") == "value_changed"
                let dispatchedOnly = dispatch.string("status") == "ok"
                    && dispatch.string("effect") == "sent"
                    && dispatch.string("verification") == "dispatch_only"
                #expect(confirmedRename || dispatchedOnly, "\(finish)")
                #expect(finish.string("status") == (confirmedRename ? "done" : "unconfirmed"), "\(finish)")
            }
            // Prove the editor closed by observing focus back on this window's
            // list and its one selected item, even if the draft vanished from a look.
            let name = cancel ? "Original.txt" : "Renamed.txt"
            try await wait {
                guard HandsAX.focusedWindow(pid: pid).map({ CFEqual($0, window) }) == true,
                      let list = HandsAX.focusedElement(pid: pid), !CFEqual(list, inline),
                      HandsAX.belongs(list, to: window),
                      let role = HandsAX.string(list, kAXRoleAttribute), ["AXTable", "AXOutline", "AXList"].contains(role),
                      let rows = HandsAX.attribute(list, kAXSelectedRowsAttribute) as? [AXUIElement],
                      rows.count == 1, let row = rows.first, HandsAX.isInside(row, list),
                      HandsAX.isGone(inline) || HandsAX.attribute(inline, kAXFocusedAttribute) as? Bool == false
                else { return false }
                var matched = false
                HandsAX.walk(row, budget: 0.1, maxNodes: 80) { node, _, _ in
                    if ["AXStaticText", "AXTextField"].contains(node.axRole), !node.secure {
                        let label = node.valueText ?? node.name
                        if label == name || label == (name as NSString).deletingPathExtension { matched = true }
                    }
                    return !matched
                }
                return matched
            }
            try await Task.sleep(for: .milliseconds(400))
            let committed = try await look(window)
            #expect(!committed.contains { $0.contains("focused") && $0.contains("textbox") })
            try await wait { (try? names()) == ["Neighbour.txt", name] }
            #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == original)
        }
    }
}
