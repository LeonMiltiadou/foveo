import AppKit
import Testing
@testable import FoveoKit

/// Exercise the Mac event source against a real browser, independently of whether
/// its renderer exposes editable AX nodes. The page reports DOM events and its
/// value via the window title. No extension, debugger or accessibility launch flag.
@MainActor
struct HandsBrowserInputTests {
    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(2)))
    func checkoutStaysPrivate() async throws {
        try await withChrome(initial: "Checkout|0", fullTree: true, html: """
        <!doctype html><title>TEST_MARKERCheckout|0</title>
        <input aria-label="Card number" value="sample-number">
        <input aria-label="CVC" value="sample-cvc">
        <input aria-label="One-time code" autofocus value="sample-otp">
        <input aria-label="Validity" placeholder="MM/YY" value="sample-exp">
        <select aria-label="Expiration month"><option>sample-month</option><option>June</option></select>
        <input aria-label="Verification code sample-echo" value="">
        <input aria-label="Security code sample-copy" value="sample-copy">
        <input aria-label="Notes" value="ordinary-note">
        <script>
        document.oninput = document.onchange = () => document.title = 'TEST_MARKERCheckout|1';
        </script>
        """) { chrome, executor, sink, receipt, check in
            let (_, number) = try await listedWindow(chrome, initial: "Checkout|0", receipt: receipt)
            let target = "window:\(number)"
            func look(_ options: JSONObject) async throws -> String {
                var input = options
                input["target"] = target
                input["max_tokens"] = 6000
                executor.receive(["id": UUID().uuidString, "kind": "look", "input": input])
                return try await sink.next().string("outline")
            }
            for detail in ["compact", "full"] {
                let outline = try await look(["detail": detail])
                #expect(outline.contains("ordinary-note") && !outline.contains("sample-"))
                let masked = outline.split(separator: "\n").filter { $0.contains("secure field") }.count
                #expect(masked >= 7)
                for label in ["Card number", "CVC", "One-time code", "Validity", "Expiration month"] {
                    #expect(outline.split(separator: "\n").contains { $0.contains(label) && $0.contains("secure field") })
                }
            }
            let hidden = try await look(["find": "sample-"])
            #expect(!hidden.contains("sample-"))
            executor.inputOverride = { _, _ in Issue.record("Unexpected checkout input") }
            defer { executor.inputOverride = nil }
            let attempts: [JSONObject] = [
                ["do": "type", "text": "x"],
                ["do": "fill", "target": ["role": "textbox", "name": "Card number"], "text": "x"],
                ["do": "type", "target": ["role": "textbox", "name": "CVC"], "text": "x"],
                ["do": "fill", "target": ["role": "textbox", "name": "One-time code"], "text": "x"],
                ["do": "select", "target": ["role": "combobox", "name": "Expiration month"], "option": "June"],
            ]
            for step in attempts {
                let id = UUID().uuidString
                executor.receive(["id": id, "kind": "run", "plan_id": id, "approval": "builtin", "ask": [Int](),
                                  "plan": ["target": target, "intent": "Check the form", "steps": [step]] as JSONObject])
                let result = try await sink.next()
                try #require(result.string("reason") == "secure_field", "\(result.string("reason"))")
                #expect(!result.string("context").contains("sample-"))
                executor.resumePressed()
            }
            try await check("Checkout|0")
        }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(2)))
    func checkoutLabelWrappedFieldsAndBackgroundTabsStayPrivate() async throws {
        try await withChrome(initial: "Checkout|0", fullTree: true, pinned: ["macsample5", "macsample6"], html: """
        <!doctype html><title>TEST_MARKERCheckout|0</title>
        <main>
          <h1>Checkout</h1>
          <div id="work">
            <label>Delivery note<input value="ordinary-delivery"></label>
            <div id="private">
              <label>Password<input type="password" autocomplete="current-password" value="macsample0"></label>
              <label>Card number<input autocomplete="cc-number" value="macsample1"></label>
              <label>Expiry<input autocomplete="cc-exp" value="macsample2"></label>
              <label>CVC<input autocomplete="cc-csc" value="macsample3"></label>
              <label>One-time code<input autocomplete="one-time-code" value="macsample4"></label>
            </div>
          </div>
        </main>
        """) { chrome, executor, sink, receipt, _ in
            let (_, number) = try await listedWindow(chrome, initial: "Checkout|0", receipt: receipt)
            let target = "window:\(number)"
            func look(_ options: JSONObject) async throws -> String {
                var input = options
                input["target"] = target
                input["max_tokens"] = 6000
                executor.receive(["id": UUID().uuidString, "kind": "look", "input": input])
                return try await sink.next().string("outline")
            }
            for detail in ["compact", "full"] {
                let outline = try await look(["detail": detail])
                #expect(outline.contains("ordinary-delivery"), "\(detail): \(outline)")
                #expect(!outline.contains("macsample"), "Canary leaked in Chrome \(detail) outline: \(outline)")
                let masked = outline.split(separator: "\n").filter { $0.contains("secure field") }.count
                #expect(masked >= 5, "Expected all 5 sensitive Checkout fields masked in \(detail), got \(masked): \(outline)")
            }
            let deliveryFind = try await look(["find": "Delivery"])
            #expect(deliveryFind.contains("Delivery"), "\(deliveryFind)")
            #expect(!deliveryFind.contains("macsample"), "Canary leaked on find:Delivery: \(deliveryFind)")
            let shortProbe = try await look(["find": "ma"])
            #expect(!shortProbe.contains("macsample"), "Canary leaked on short find probe: \(shortProbe)")
        }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(2)))
    func threePinnedTabsStayPrivate() async throws {
        let pins = ["PrivateMail", "PrivateCalendar", "PrivateTasks"]
        try await withChrome(initial: "Checkout|0", fullTree: true, pinned: pins, html: """
        <!doctype html><title>TEST_MARKERCheckout|0</title><button>Review sample</button>
        """) { chrome, executor, sink, receipt, _ in
            let (window, number) = try await listedWindow(chrome, initial: "Checkout|0", receipt: receipt)
            let target = "window:\(number)"
            func look(_ options: JSONObject) async throws -> String {
                var input = options
                input["target"] = target
                input["max_tokens"] = 6000
                executor.receive(["id": UUID().uuidString, "kind": "look", "input": input])
                return try await sink.next().string("outline")
            }
            // Pin live tabs in this profile. Chrome on macOS can ignore
            // pre-seeded Preferences on the first launch of a fresh profile.
            let pid = chrome.processIdentifier
            func tabs() -> [HandsNode] {
                var found = [HandsNode]()
                HandsAX.walk(window, budget: 0.6, includeOffscreen: true) { item, _, _ in
                    if item.role == "tab" || item.describedAsTab { found.append(item) }
                    return item.axRole != "AXWebArea"
                }
                return found
            }
            func wait(_ condition: () -> Bool) async throws -> Bool {
                let end = Date().addingTimeInterval(5)
                repeat {
                    if condition() { return true }
                    try await Task.sleep(for: .milliseconds(50))
                } while Date() < end
                return false
            }
            func press(_ item: HandsNode) throws {
                try #require(chrome.isRunning && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                let active = try #require(HandsAX.focusedWindow(pid: pid))
                try #require(CFEqual(active, window) && HandsAX.pid(item.element) == pid)
                let result = AXUIElementPerformAction(item.element, kAXPressAction as CFString)
                try #require(result == .success)
            }
            let ready = try await wait {
                let strip = tabs()
                return strip.count == 4 && pins.allSatisfy { pin in strip.contains { $0.name.contains(pin) } }
            }
            try #require(ready, "All three fixture tabs must be loaded before pinning")
            for title in pins {
                let tab = try #require(tabs().first { $0.name.contains(title) })
                let width = try #require(tab.frame?.width)
                try press(tab)
                let active = try await wait { HandsAX.string(window, kAXTitleAttribute)?.contains(title) == true }
                try #require(active)
                var command: HandsNode?
                let available = try await wait {
                    guard case .success(let items) = HandsApplicationMenu.choices(pid: pid, path: ["Tab"]) else { return false }
                    command = items.first { $0.enabled && ["pin tab", "pin"].contains($0.name.lowercased()) }
                    return command != nil
                }
                try #require(available, "Expected Chrome’s Pin Tab command in the Tab menu")
                let pin = try #require(command)
                try press(pin)
                let pinned = try await wait {
                    tabs().contains { $0.name.contains(title) && ($0.frame?.width ?? width) < width }
                }
                try #require(pinned, "The selected fixture tab must shrink to a pin")
            }
            let checkout = try #require(tabs().first { $0.name.contains("Checkout|0") })
            try press(checkout)
            let restored = try await wait { receipt().hasPrefix("Checkout|0") }
            try #require(restored)
            let strip = tabs()
            for title in pins {
                try #require(strip.contains { !$0.selected && $0.name.contains(title) })
            }
            for detail in ["compact", "full"] {
                let outline = try await look(["detail": detail])
                #expect(outline.contains("Checkout") && outline.contains("tablist"))
                #expect(!outline.contains("Private"))
            }
            let summary = try await look(["detail": "full"])
            let groups = summary.split(separator: "\n").filter { $0.contains("tablist \"Tabs\"") }
            let count = groups.compactMap { line -> Int? in
                guard let part = line.split(separator: "(", maxSplits: 1).last,
                      let number = part.split(separator: " ").first else { return nil }
                return Int(number)
            }.reduce(0, +)
            #expect(count == 4)
            // The correction for a missing page button can suggest another
            // page button, never the pinned pages or their child controls.
            let miss: JSONObject = ["do": "press", "target": ["role": "button", "name": "Review samplx", "match": "exact"]]
            executor.receive(["id": "miss", "kind": "run", "plan_id": "miss", "approval": "builtin", "ask": [Int](),
                              "plan": ["target": target, "intent": "Find a page button", "steps": [miss]] as JSONObject])
            let reply = try await sink.next()
            try #require(reply.string("reason") == "not_found")
            let entry = try #require((reply["steps"] as? [JSONObject])?.first)
            let near = try #require(entry["near"] as? [JSONObject])
            #expect(near.contains { $0.string("name") == "Review sample" })
            let response = try JSONSerialization.data(withJSONObject: reply)
            let exposed = pins.contains { response.range(of: Data($0.utf8)) != nil }
            #expect(!exposed)
            let requested = try await look(["find": pins[0]])
            #expect(requested.contains(pins[0]) && !requested.contains(pins[1]))
        }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                   "Real input only to a disposable browser in Mac CI"), .timeLimit(.minutes(1)))
    func typingAfterShortcutsReachesThePageAsPlainText() async throws {
        try await withChrome(initial: "|old|ready|3:3|", html: """
        <!doctype html><meta charset="utf-8"><input autofocus aria-label="Note" value="old">
        <script>
        const field = document.querySelector('input');
        let events = '', painted = false, selected = false, last = '';
        function receipt() {
          const ready = painted && document.hasFocus() && document.activeElement === field;
          const range = field.selectionStart + ':' + field.selectionEnd;
          // macOS can handle Select All as a menu command without a DOM keydown.
          // Require the actual range change from the initial collapsed caret.
          if (ready && field.value === 'old' && range === '0:3') selected = true;
          document.title = 'TEST_MARKER' + events + '|' + encodeURIComponent(field.value) + '|' +
            (ready ? 'ready' : 'away') + '|' + range + '|' + last;
        }
        for (const kind of ['keydown', 'keyup']) field.addEventListener(kind, e => {
          const key = e.key.toLowerCase();
          const modified = e.metaKey || e.ctrlKey || e.altKey || e.shiftKey;
          last = kind + ':' + e.code + ':' + [e.metaKey, e.ctrlKey, e.altKey, e.shiftKey].map(Number).join('');
          if (e.metaKey && (key === 'a' || e.code === 'KeyA') && !events &&
              (!selected || kind === 'keyup')) {
            // The selection itself is the receipt.
          } else if (e.ctrlKey && (key === 'k' || e.code === 'KeyK') && kind === 'keydown' && events === 'dududu') {
            events += 'K';
            e.preventDefault();
          } else if (!(kind === 'keyup' && e.ctrlKey && events.endsWith('K'))) {
            events += modified ? '!' : kind === 'keydown' ? 'd' : 'u';
          }
          receipt();
        });
        field.addEventListener('input', receipt);
        document.addEventListener('selectionchange', receipt);
        window.addEventListener('focus', receipt, true);
        window.addEventListener('blur', receipt, true);
        requestAnimationFrame(() => requestAnimationFrame(() => {
          field.focus();
          field.setSelectionRange(3, 3);
          painted = true;
          receipt();
        }));
        </script>
        """) { chrome, executor, sink, receipt, check in
            let pid = chrome.processIdentifier
            let (window, _) = try await listedWindow(chrome, initial: "|old|ready|3:3|", receipt: receipt)
            let bar = HandsSession()
            executor.session = bar
            let source = executor.synthetic
            @MainActor func session(_ op: String) async throws {
                executor.receive(["kind": "session", "op": op, "id": op])
                let answer = try await sink.next()
                if op == "end" { try #require(answer.string("state") == "ended") }
                // Session facts run on the main queue, separately from command replies.
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
                try #require(bar.snapshot.state == (op == "end" ? .ended : .thinking))
            }
            func send(_ down: CGEvent?, _ up: CGEvent?) async throws {
                let press = try #require(down), release = try #require(up)
                // A title read can briefly fail during a renderer update. Observe
                // the same fixture again before dispatch. Never replay a key.
                let clock = ContinuousClock()
                let deadline = clock.now + .milliseconds(500)
                var page = receipt()
                while page == "no fixture", clock.now < deadline, chrome.isRunning {
                    try await Task.sleep(for: .milliseconds(20))
                    page = receipt()
                }
                try #require(page.contains("|ready"))
                try #require(chrome.isRunning && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                let active = try #require(HandsAX.focusedWindow(pid: pid))
                try #require(CFEqual(active, window))
                source.post(press, pid: pid)
                source.post(release, pid: pid)
            }
            func shortcut(_ chord: String) async throws {
                let (code, flags) = try #require(HandsSynthetic.parse(chord))
                try await send(source.key(code, down: true, flags: flags), source.key(code, down: false, flags: flags))
            }
            func type(_ text: String) async throws {
                for units in HandsSynthetic.chunks(text) {
                    try await send(source.unicode(units, down: true), source.unicode(units, down: false))
                }
            }
            try await session("touch")
            try await shortcut("Meta+a")
            try await check("|old|ready|0:3|")
            try await type("tea")
            try await check("dududu|tea|ready|3:3|")
            try await shortcut("Control+k")
            try await check("dududuK|tea|ready|3:3|")
            try await session("end")
            try await session("touch")
            try await type("xt")
            try await check("dududuKdudu|teaxt|ready|5:5|")
            try await session("end")
        }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                   "Real input only to a disposable browser in Mac CI"), .timeLimit(.minutes(2)))
    func macPlansEditTheFirstPageWithoutAnExtension() async throws {
        try await withChrome(initial: "old|0||0", html: """
        <!doctype html><meta charset="utf-8">
        <input aria-label="Draft" id="draft" value="old">
        <input aria-label="Code" id="code">
        <button id="update" onclick="this.focus(); setTimeout(() => document.getElementById('result').value='ready', 300)">Update</button>
        <input aria-label="Result" id="result" value="waiting">
        <canvas width="180" height="120" aria-label="Sketch"></canvas>
        <textarea aria-label="Notes" id="notes"></textarea>
        <div style="height:1800px"></div>
        <div id="rich" contenteditable="true" role="textbox" aria-label="Styled"><b>bold</b> tail</div>
        <script>
        const draft = document.querySelector('#draft'), code = document.querySelector('#code');
        const notes = document.querySelector('#notes'), rich = document.querySelector('#rich');
        let edits = 0, codes = 0;
        function record() {
          document.title = 'TEST_MARKER' + [draft.value, edits, code.value, codes,
            encodeURIComponent(notes.value), rich.textContent, rich.querySelector('b')?.textContent].join('|');
        }
        notes.oninput = rich.oninput = record;
        notes.onkeydown = event => {
          if (event.key === 'Enter' || event.code === 'Enter') {
            event.preventDefault();
            document.title = 'Unexpected Return';
          }
        };
        draft.oninput = () => { edits++; record() };
        code.oninput = () => { codes++; code.value = code.value.toUpperCase(); record() };
        requestAnimationFrame(() => { draft.focus(); record() });
        </script>
        """) { chrome, executor, sink, receipt, check in
            let (window, id) = try await listedWindow(chrome, initial: "old|0||0", receipt: receipt)
            let target = "window:\(id)"
            executor.receive(["id": "page", "kind": "look", "input": ["target": target, "detail": "full", "max_tokens": 6000] as JSONObject])
            let look = try await sink.next()
            let outline = look.string("outline")
            try #require(outline.contains("textbox \"Draft\""), "\(look.string("error")) \(outline.suffix(750))")
            #expect(outline.contains("img \"Sketch\"") && outline.contains("window_pt="), "\(outline.suffix(500))")
            routeInput(chrome, window: window, executor: executor, pointer: true, receipt: receipt)
            defer { executor.inputOverride = nil }
            func plan(_ label: String, _ steps: [JSONObject]) async throws {
                executor.receive(["id": label, "kind": "run", "plan_id": label, "approval": "builtin", "ask": [Int](),
                                  "plan": ["target": target, "intent": "Edit draft", "finish": "none", "steps": steps] as JSONObject])
                let result = try await sink.next()
                let reason = result.string("reason") + result.string("error")
                let statuses = (result["steps"] as? [JSONObject] ?? []).map { $0.string("status") }
                try #require(result.string("status") == "done",
                             "\(label) \(receipt()) \(reason) \(statuses) \(result.string("context").prefix(480))")
            }
            // Focus the button first so a focus change can't stand in for the
            // delayed edit. Require the exact value and the final event to agree.
            try await plan("prepare-update", [["do": "focus", "target": ["role": "button", "name": "Update"]]])
            let update: JSONObject = ["do": "press", "target": ["role": "button", "name": "Update"],
                                      "expect": ["target": ["role": "textbox", "name": "Result"],
                                                 "value": "ready", "match": "exact"] as JSONObject]
            // Input in another process during the wait precedes this press.
            // Observe it at the gate without posting a key to another app.
            let gate = executor.gate
            let stamp = gate.inputStamp
            sink.onEvent = { event in
                guard event.string("kind") == "step.started", event.string("do") == "wait",
                      let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else { return }
                key.setIntegerValueField(.eventTargetUnixProcessID, value: 1)
                _ = gate.observe(type: .keyDown, event: key)
            }
            try await plan("update", [["do": "wait", "ms": 2200], update])
            sink.onEvent = nil
            #expect(gate.inputStamp != stamp)
            #expect(sink.lastFinished.string("evidence") == "value_changed")
            // The next press moves focus but leaves Result unchanged.
            // Neither button focus nor an already-true check proves the edit.
            let draft = ["role": "textbox", "name": "Draft", "match": "exact"]
            try await plan("move-off-update", [["do": "focus", "target": draft]])
            executor.receive(["id": "again", "kind": "run", "plan_id": "again", "approval": "builtin", "ask": [Int](),
                              "plan": ["target": target, "intent": "Check the same result", "finish": "none",
                                       "steps": [update]] as JSONObject])
            let again = try await sink.next()
            #expect(again.string("status") == "unconfirmed" && sink.lastFinished.string("evidence").isEmpty)
            let button = try #require(HandsAX.focusedElement(pid: chrome.processIdentifier))
            #expect(HandsAX.node(button)?.name == "Update")
            try await plan("replace", [["do": "fill", "target": draft, "text": "abc"]])
            try await check("abc|3||0")
            try await plan("insert", [
                ["do": "select_text", "target": draft, "range": ["start": 1, "length": 0]],
                ["do": "type", "text": "Z"],
            ])
            try await check("aZbc|4||0")
            try await plan("format", [
                ["do": "fill", "target": ["role": "textbox", "name": "Code"], "text": "abc", "expect": ["value": "ABC"]],
            ])
            try await check("aZbc|4|ABC|3")
            try await plan("lines", [
                ["do": "fill", "target": ["role": "textbox", "name": "Notes"], "text": "one\ntwo"],
            ])
            try await check("aZbc|4|ABC|3|one%0Atwo|bold tail|bold")
            try await plan("blankLine", [
                ["do": "select_text", "target": ["role": "textbox", "name": "Notes"], "range": ["start": 3, "length": 0]],
                ["do": "type", "text": "\n"],
            ])
            try await check("aZbc|4|ABC|3|one%0A%0Atwo|bold tail|bold")
            try await plan("edges", [
                ["do": "fill", "target": ["role": "textbox", "name": "Notes"], "text": "\nline\n\nend\n"],
            ])
            try await check("aZbc|4|ABC|3|%0Aline%0A%0Aend%0A|bold tail|bold")
            try await plan("styled", [
                ["do": "select_text", "target": ["role": "textbox", "name": "Styled"], "text": "tail"],
                ["do": "type", "text": "end"],
            ])
            try await check("aZbc|4|ABC|3|%0Aline%0A%0Aend%0A|bold end|bold")
        }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                   "Real controls only in a disposable browser in Mac CI"), .timeLimit(.minutes(2)))
    func pageChoicesStayInTheirOwnPopup() async throws {
        let initial = "small|first|0|0|0|0|closed|true|0"
        try await withChrome(initial: initial, html: """
        <!doctype html><meta charset="utf-8">
        <select id="size" aria-label="Size">
          <option value="small">Small</option><option value="large">Large</option>
          <option disabled>Blocked</option><option>Same</option><option>Same</option>
        </select>
        <select id="other" aria-label="Other"><option>first</option><option>Large</option></select>
        <input id="wrap" aria-label="Wrap" type="checkbox" checked>
        <button id="next">Continue</button>
        <script>
        const size = document.querySelector('#size'), other = document.querySelector('#other');
        let inputs = 0, changes = 0, contexts = 0, unexpected = 0, previous = '';
        size.oninput = () => inputs++;
        size.onchange = () => changes++;
        document.oncontextmenu = () => contexts++;
        const wrap = document.querySelector('#wrap');
        let toggles = 0;
        wrap.onchange = () => toggles++;
        other.onchange = document.querySelector('#next').onclick = () => unexpected++;
        function record() {
          const state = [size.value, other.value, inputs, changes, contexts, unexpected,
            size.matches(':open') ? 'open' : 'closed', wrap.checked, toggles].join('|');
          if (state !== previous) document.title = 'TEST_MARKER' + (previous = state);
          requestAnimationFrame(record);
        }
        requestAnimationFrame(record);
        </script>
        """) { chrome, executor, sink, receipt, check in
            let (window, id) = try await listedWindow(chrome, initial: initial, receipt: receipt)
            routeInput(chrome, window: window, executor: executor, receipt: receipt)
            defer { executor.inputOverride = nil }
            let target = "window:\(id)"
            executor.receive(["id": "controls", "kind": "look", "input": ["target": target, "detail": "full"] as JSONObject])
            let outline = try await sink.next().string("outline")
            try #require(outline.contains("combobox \"Size\"") && outline.contains("checkbox \"Wrap\""), "\(outline.suffix(800))")
            func run(_ name: String, _ steps: [JSONObject]) async throws -> JSONObject {
                executor.receive(["id": name, "kind": "run", "plan_id": name, "approval": "builtin", "ask": [Int](),
                                  "plan": ["target": target, "intent": "Choose size", "finish": "none", "steps": steps] as JSONObject])
                return try await sink.next()
            }
            func controls() -> String {
                var state = [String]()
                HandsAX.walk(window, budget: 0.5) { node, _, _ in
                    if ["Size", "Wrap"].contains(node.name), HandsMacExecutor.inWebArea(node.element) {
                        let raw = HandsAX.attribute(node.element, kAXValueAttribute)
                        state.append("\(node.name): \(node.axRole) value \(String(describing: node.value)) direct \(String(describing: raw))")
                    }
                    return true
                }
                let menus = HandsAX.openMenus(pid: chrome.processIdentifier).compactMap(HandsAX.node)
                return "\(state) menus \(menus.map { $0.children.count })"
            }
            // Stock Chrome may expose a real checkbox with an empty AXValue.
            // Observe that independently. No input is safe on an unknown state.
            var emptyValue = false
            HandsAX.walk(window, budget: 0.5) { node, _, _ in
                if node.axRole == "AXCheckBox", node.name == "Wrap", HandsMacExecutor.inWebArea(node.element) {
                    emptyValue = HandsAX.string(node.element, kAXValueAttribute) == ""
                }
                return true
            }
            let same = try await run("wrap", [["do": "toggle", "target": ["role": "checkbox", "name": "Wrap"], "on": true]])
            let already = try #require((same["steps"] as? [JSONObject])?.first)
            if emptyValue {
                try #require(already.string("status") == "failed" && already.string("reason") == "not_supported", "\(already) \(controls())")
            } else {
                #expect(already.string("effect") == "confirmed" && already["evidence"] == nil, "\(already) \(controls())")
            }
            try await check(initial)

            func choose(_ label: String) -> JSONObject {
                ["do": "select", "target": ["role": "combobox", "name": "Size", "match": "exact"], "option": label]
            }
            let chosen = try await run("large", [choose("Large")])
            let changed = try #require((chosen["steps"] as? [JSONObject])?.first)
            try #require(chosen.string("status") == "done" && changed.string("evidence") == "value_changed",
                         "\(receipt()) \(controls()) \(changed) \(chosen.string("reason")) \(chosen.string("context").prefix(300))")
            let final = "large|first|1|1|0|0|closed|true|0"
            try await check(final)
            let again = try await run("again", [choose("Large")])
            let unchanged = try #require((again["steps"] as? [JSONObject])?.first)
            #expect(unchanged.string("effect") == "confirmed" && unchanged["evidence"] == nil, "\(unchanged)")
            for (option, expected) in [("Missing", "not_found"), ("Same", "ambiguous_target"), ("Blocked", "disabled")] {
                let attempt = try await run(option, [choose(option), ["do": "press", "target": ["role": "button", "name": "Continue"]]])
                let steps = try #require(attempt["steps"] as? [JSONObject])
                try #require(attempt.string("reason") == expected && steps.last?.string("status") == "not_run",
                             "\(option) \(receipt()) \(steps) \(attempt.string("context").prefix(250))")
                try await check(final)
                try #require(HandsAX.openMenus(pid: chrome.processIdentifier).isEmpty)
            }
        }
    }

    /// The page counts real clicks, releases, selected options and follow-up
    /// actions separately from the executor's own dispatch receipts.
    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" &&
                  ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
                  "Only the hosted disposable browser"), .timeLimit(.minutes(1)),
          arguments: ["stable", "changed", "double"])
    func approvalCoversTheLastBrowserDispatch(_ mode: String) async throws {
        let start = "small|0|0|0|0|0|0"
        try await withChrome(initial: start, fullTree: true, html: """
        <!doctype html><meta charset="utf-8">
        <style>body { margin: 110px; } button, select { font: 20px system-ui; padding: 14px; }</style>
        <form aria-label="Sample">
          <input aria-label="Quantity" value="1">
          <select aria-label="Size"><option value="small">Small</option><option value="large">Large</option></select>
          <button type="button" id="sample">Record sample</button>
          <button type="button" id="next">Continue</button>
        </form>
        <script>
        const size = document.querySelector('select'), quantity = document.querySelector('input');
        const sample = document.querySelector('#sample');
        let choices = 0, downs = 0, ups = 0, clicks = 0, extra = 0;
        function record() {
          document.title = 'TEST_MARKER' + [size.value, choices, downs, ups, clicks, extra, +(quantity.value !== '1')].join('|');
        }
        function change() { quantity.value = '2'; record(); }
        if ('\(mode)' === 'changed') {
          function watch() {
            if (size.matches(':open')) change();
            else requestAnimationFrame(watch);
          }
          requestAnimationFrame(watch);
        }
        size.onchange = () => { choices++; record(); };
        sample.onmousedown = () => { downs++; record(); };
        sample.onmouseup = () => { ups++; record(); };
        sample.onclick = () => { clicks++; change(); };
        document.querySelector('#next').onclick = () => { extra++; record(); };
        document.querySelector('form').onsubmit = e => { e.preventDefault(); extra++; record(); };
        record();
        </script>
        """) { chrome, _, _, receipt, check in
            let (window, number) = try await listedWindow(chrome, initial: start, receipt: receipt)
            let executor = HandsMacExecutor(liveInput: true)
            executor.tidies = false
            let sink = HandsLabHarness.Sink()
            executor.sink = sink
            sink.onEvent = { [weak executor] event in
                guard event.string("kind") == "decision.request" else { return }
                executor?.receive(["kind": "decide", "plan_id": event.string("plan_id"),
                                   "step": event["step"] ?? 1, "decision": "allow"])
            }
            let target = "window:\(number)"
            executor.receive(["id": "sample", "kind": "look", "input": ["target": target, "detail": "full"] as JSONObject])
            let outline = try await sink.next().string("outline")
            try #require(outline.contains("Record sample") && outline.contains("Size") && outline.contains("Quantity"))
            // On a refused stable picker, distinguish a new menu subtree
            // from a changed field without printing the form's contents.
            func formShape() -> [String] {
                var roles = [String]()
                HandsAX.walk(window, budget: 0.6, includeOffscreen: true) { item, _, parents in
                    if parents.contains(where: { $0.axRole == "AXWebArea" }) {
                        roles.append(item.axRole + (item.selected ? " selected" : "") + (item.childrenFailed ? " partial" : ""))
                    }
                    return roles.count < 24
                }
                return roles
            }
            let initialShape = mode == "stable" ? formShape() : []
            var steps: [JSONObject] = []
            if mode == "double" {
                var buttons = [CGRect]()
                HandsAX.walk(window, budget: 0.6) { node, _, _ in
                    if node.role == "button", node.name == "Record sample", let rect = node.frame { buttons.append(rect) }
                    return true
                }
                try #require(buttons.count == 1)
                let rect = try #require(buttons.first)
                let frame = try #require(HandsAX.node(window)?.frame)
                steps.append(["do": "click_at", "space": "window", "clicks": 2,
                              "x": Double(rect.midX - frame.minX), "y": Double(rect.midY - frame.minY)])
            } else {
                steps.append(["do": "select", "target": ["role": "combobox", "name": "Size"], "option": "Large"])
            }
            if mode != "stable" { steps.append(["do": "press", "target": ["role": "button", "name": "Continue"]]) }
            let plan: JSONObject = ["target": target, "intent": "Check sample controls",
                                    "finish": "none", "steps": steps]
            executor.receive(["id": mode, "kind": "run", "plan_id": mode, "approval": "builtin", "ask": [1], "plan": plan])
            let result = try await sink.next()
            let entries = try #require(result["steps"] as? [JSONObject])
            let first = try #require(entries.first)
            print("Approved browser dispatch", mode, result.string("status"), result.string("reason"), first.string("effect"), receipt())
            #expect(sink.kinds.filter { $0 == "decision.request" }.count == 1)
            if mode == "stable" {
                if result.string("status") != "done" { print("Picker structure", initialShape, formShape()) }
                #expect(result.string("status") == "done" && first.string("evidence") == "value_changed")
                try await check("large|1|0|0|0|0|0")
            } else {
                #expect(result.string("status") == "stopped" && first.string("reason") == "target_changed")
                #expect(first.string("effect") == "sent" && first.string("verification") == "dispatch_only")
                #expect(entries.count == 2 && entries.last?.string("status") == "not_run")
                if mode == "double" { #expect(result.string("context").contains("One click was sent")) }
                try await check(mode == "double" ? "small|0|1|1|1|0|1" : "small|0|0|0|0|0|1")
            }
        }
    }

    // This separate fixture requires readable state so a refusal can never
    // stand in for proving both the unchanged and the changed result.
    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                   "Real controls only in a disposable browser in Mac CI"), .timeLimit(.minutes(1)))
    func checkedStateReflectsActualPageChanges() async throws {
        try await withChrome(initial: "true|0", fullTree: true, html: """
        <!doctype html><meta charset="utf-8"><input aria-label="Wrap" type="checkbox" checked>
        <script>
        const wrap = document.querySelector('input');
        let changes = 0;
        function record() { document.title = 'TEST_MARKER' + wrap.checked + '|' + changes; }
        wrap.onchange = () => { changes++; record(); };
        requestAnimationFrame(record);
        </script>
        """) { chrome, executor, sink, receipt, check in
            let (_, id) = try await listedWindow(chrome, initial: "true|0", receipt: receipt)
            let target = "window:\(id)"
            executor.receive(["id": "look", "kind": "look", "input": ["target": target, "detail": "full"] as JSONObject])
            let outline = try await sink.next().string("outline")
            let wrapLine = outline.split(separator: "\n").first { $0.contains("checkbox \"Wrap\"") }
            try #require(wrapLine?.contains(" checked") == true, "\(outline.suffix(400))")
            let steps: [JSONObject] = [true, false, false].map { on in
                ["do": "toggle", "target": ["role": "checkbox", "name": "Wrap"], "on": on]
            }
            executor.receive(["id": "wrap", "kind": "run", "plan_id": "wrap", "approval": "builtin", "ask": [Int](),
                              "plan": ["target": target, "intent": "Set wrap", "finish": "none", "steps": steps] as JSONObject])
            let toggle = try await sink.next()
            let results = try #require(toggle["steps"] as? [JSONObject])
            try #require(toggle.string("status") == "done" && results.count == 3, "\(results) \(receipt())")
            #expect(results.allSatisfy { $0.string("effect") == "confirmed" })
            #expect(results[0]["evidence"] == nil && results[1].string("evidence") == "checked_changed" && results[2]["evidence"] == nil)
            try await check("false|1")
        }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                   "Real input only to a disposable browser in Mac CI"), .timeLimit(.minutes(1)))
    func pageScrollAndHeadingUseTheDocumentViewport() async throws {
        let initial = "start|outside|0"
        try await withChrome(initial: initial, html: """
        <!doctype html><meta charset="utf-8">
        <button autofocus>Start</button>
        <div style="height:20vh">Introduction</div><div style="height:20vh">Overview</div>
        <div style="height:20vh">Examples</div><div style="height:20vh">More examples</div>
        <div style="height:40vh">Notes</div><div style="height:40vh">Examples continued</div>
        <div style="height:220vh">Further reading</div><h2 id="details">Details</h2>
        <div style="height:150vh">Summary</div>
        <script>
        let clicks = 0, wheels = 0;
        addEventListener('wheel', event => {
          if (++wheels === 2) event.preventDefault();
          record();
        }, { passive: false });
        function record() {
          const rect = document.querySelector('#details').getBoundingClientRect();
          const inside = rect.top >= 0 && rect.bottom <= innerHeight;
          const position = scrollY === 0 ? 'start' : scrollY < innerHeight * 1.5 ? 'page' : 'far';
          document.title = 'TEST_MARKER' + [position, inside ? 'inside' : 'outside', clicks, wheels].join('|');
        }
        addEventListener('click', () => { clicks++; record(); });
        addEventListener('scroll', record);
        requestAnimationFrame(record);
        </script>
        """) { chrome, executor, sink, receipt, check in
            let (window, id) = try await listedWindow(chrome, initial: initial, receipt: receipt)
            routeInput(chrome, window: window, executor: executor, wheel: true, receipt: receipt)
            defer { executor.inputOverride = nil }
            let target = "window:\(id)"
            executor.receive(["id": "page", "kind": "look", "input": ["target": target, "detail": "full"] as JSONObject])
            let outline = try await sink.next().string("outline")
            try #require(outline.contains("Start"), "\(outline.suffix(400))")
            func scroll(_ name: String, _ step: JSONObject, evidence: String) async throws {
                executor.receive(["id": name, "kind": "run", "plan_id": name, "approval": "builtin", "ask": [Int](),
                                  "plan": ["target": target, "intent": "Read details", "finish": "none", "steps": [step]] as JSONObject])
                let result = try await sink.next()
                let first = (result["steps"] as? [JSONObject])?.first
                #expect(result.string("status") == "done" && first?.string("evidence") == evidence,
                        "\(result.string("context").prefix(240)) \(String(describing: first)) \(receipt())")
            }
            try await scroll("down", ["do": "scroll", "by": "page_down"], evidence: "scroll_changed")
            let firstScroll = receipt()
            #expect(firstScroll.hasPrefix("page|outside|0|1"), "\(firstScroll)")
            if firstScroll.hasPrefix("page|outside|0|1") {
                let steps: [JSONObject] = [["do": "scroll", "by": "page_down"],
                                           ["do": "press", "target": ["role": "button", "name": "Start"]]]
                executor.receive(["id": "blocked", "kind": "run", "plan_id": "blocked", "approval": "builtin", "ask": [Int](),
                                  "plan": ["target": target, "intent": "Check page progress", "finish": "none", "steps": steps] as JSONObject])
                let blocked = try await sink.next()
                let results = try #require(blocked["steps"] as? [JSONObject])
                #expect(blocked.string("reason") == "step_failed" && results.map { $0.string("status") } == ["failed", "not_run"],
                        "\(blocked.string("context").prefix(200)) \(results)")
                try await check("page|outside|0|2")
                try await scroll("up", ["do": "scroll", "by": "page_up"], evidence: "scroll_changed")
                try await check("start|outside|0|3")
            }
            try await scroll("heading", ["do": "scroll", "target": ["role": "heading", "name": "Details"]], evidence: "target_visible")
            try await check("far|inside|0|3")
        }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                   "Real input only to a disposable browser in Mac CI"), .timeLimit(.minutes(1)))
    func pressRevealsAClippedPageButtonBeforeActing() async throws {
        let initial = "edge|0|0"
        try await withChrome(initial: initial, html: """
        <!doctype html><meta charset="utf-8">
        <style>body {height:300vh} button {position:absolute; left:20%; top:calc(100vh - 6px); height:44px}</style>
        <button id="entry">Show entry</button>
        <script>
        const entry = document.querySelector('#entry');
        let hits = 0, misses = 0;
        function visible() {
          const rect = entry.getBoundingClientRect();
          return rect.top >= 0 && rect.bottom <= innerHeight;
        }
        function record() {
          document.title = 'TEST_MARKER' + [visible() ? 'inside' : 'edge', hits, misses].join('|');
        }
        addEventListener('click', event => {
          if (event.target === entry && visible()) hits++; else misses++;
          record();
        });
        addEventListener('scroll', record);
        requestAnimationFrame(record);
        </script>
        """) { chrome, executor, sink, receipt, check in
            let (window, id) = try await listedWindow(chrome, initial: initial, receipt: receipt)
            routeInput(chrome, window: window, executor: executor, pointer: true, receipt: receipt)
            defer { executor.inputOverride = nil }
            let target = "window:\(id)"
            executor.receive(["id": "edge", "kind": "look", "input": ["target": target, "detail": "full"] as JSONObject])
            _ = try await sink.next()
            let press: JSONObject = ["do": "press", "target": ["role": "button", "name": "Show entry"]]
            executor.receive(["id": "show", "kind": "run", "plan_id": "show", "approval": "builtin", "ask": [Int](),
                              "plan": ["target": target, "intent": "Show entry", "finish": "none", "steps": [press]] as JSONObject])
            let result = try await sink.next()
            #expect(result.string("status") == "done", "\(result.string("context").prefix(240)) \(receipt())")
            try await check("inside|1|0")
        }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                   "Real input only to a disposable browser in Mac CI"), .timeLimit(.minutes(1)), arguments: [false, true])
    func movementInsideAListDoesNotConfirmPageDown(fillsPage: Bool) async throws {
        let initial = "page-still|list-still|0|0"
        try await withChrome(initial: initial, html: """
        <!doctype html><meta charset="utf-8">
        <style>body {margin:0; height:300vh} header {height:20vh}
        ul {height:55vh; overflow:auto; margin:0; padding:0} li {height:10vh}
        \(fillsPage ? "header {display:none} ul {height:100vh}" : "")</style>
        <header>Inventory</header><ul aria-label="Items"></ul><footer>Summary</footer>
        <script>
        const list = document.querySelector('ul');
        for (let index = 0; index < 30; index++) {
          const row = document.createElement('li');
          row.textContent = 'Item ' + index;
          list.append(row);
        }
        let clicks = 0, wheels = 0;
        function record() {
          document.title = 'TEST_MARKER' + [scrollY > 0 ? 'page-moved' : 'page-still',
            list.scrollTop > 0 ? 'list-moved' : 'list-still', clicks, wheels].join('|');
        }
        addEventListener('wheel', () => { wheels++; record(); }, { passive: true });
        addEventListener('scroll', record, true);
        addEventListener('click', () => { clicks++; record(); });
        requestAnimationFrame(record);
        </script>
        """) { chrome, executor, sink, receipt, _ in
            let (window, id) = try await listedWindow(chrome, initial: initial, receipt: receipt)
            routeInput(chrome, window: window, executor: executor, wheel: true, receipt: receipt)
            defer { executor.inputOverride = nil }
            let target = "window:\(id)"
            executor.receive(["id": "inventory", "kind": "look", "input": ["target": target, "detail": "full"] as JSONObject])
            let outline = try await sink.next().string("outline")
            try #require(outline.contains("Item 1"), "\(outline.suffix(400))")
            let step: JSONObject = ["do": "scroll", "by": "page_down"]
            executor.receive(["id": "outer", "kind": "run", "plan_id": "outer", "approval": "builtin", "ask": [Int](),
                              "plan": ["target": target, "intent": "Read the page", "finish": "none", "steps": [step]] as JSONObject])
            let result = try await sink.next()
            let first = try #require((result["steps"] as? [JSONObject])?.first)
            let observed = receipt()
            if fillsPage {
                #expect(result.string("reason") == "occluded" && first.string("status") == "failed" && first["evidence"] == nil,
                        "\(observed) \(first)")
                #expect(observed.hasPrefix(initial), "\(observed)")
            } else {
                #expect(result.string("status") == "done" && first.string("evidence") == "scroll_changed",
                        "\(result.string("context").prefix(240)) \(observed) \(first)")
                #expect(observed.hasPrefix("page-moved|list-still|0|1"), "\(observed)")
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(1)))
    func nativeBrowserControls() async throws {
        let start = "false|10|2026-03-04"
        try await withChrome(initial: start, html: """
        <!doctype html><meta charset="utf-8">
        <input type="radio" aria-label="Express" id="delivery">
        <input type="range" min="0" max="100" step="1" value="10" aria-label="Volume" id="volume">
        <input type="date" value="2026-03-04" aria-label="Departure" id="departure">
        <input aria-label="Next field">
        <canvas aria-label="Note pad" width="36" height="28"></canvas>
        <script>
        let tabs = 0;
        departure.addEventListener('keydown', event => {
          if (event.isTrusted && event.key === 'Tab') tabs++;
        });
        function record() {
          document.title = 'TEST_MARKER' + [delivery.checked, volume.value, departure.value, tabs].join('|');
          requestAnimationFrame(record);
        }
        record();
        </script>
        """) { chrome, executor, sink, receipt, check in
            let (window, id) = try await listedWindow(chrome, initial: start, receipt: receipt)
            routeInput(chrome, window: window, executor: executor, receipt: receipt)
            let target = "window:\(id)"
            executor.receive(["id": "inspect", "kind": "look", "input": ["target": target, "detail": "full"] as JSONObject])
            let outline = try await sink.next().string("outline")
            #expect(outline.components(separatedBy: "\n").contains { $0.contains("Note pad") && $0.contains("window_pt=") })
            // An out-of-range request must not walk the slider to its limit.
            let invalid: JSONObject = ["do": "fill", "target": ["role": "slider", "name": "Volume"], "text": "300"]
            executor.receive(["id": "invalid", "kind": "run", "plan_id": "invalid", "approval": "builtin", "ask": [Int](),
                              "plan": ["target": target, "intent": "Check the range", "finish": "none", "steps": [invalid]] as JSONObject])
            let refused = try await sink.next()
            #expect(refused.string("reason") == "not_supported")
            try await check(start)
            let steps: [JSONObject] = [
                ["do": "press", "target": ["role": "radio", "name": "Express"]],
                ["do": "fill", "target": ["role": "slider", "name": "Volume"], "text": "62"],
                ["do": "fill", "target": ["role": "date", "name": "Departure"], "text": "2027-05-16"]
            ]
            // Run independently so a refusal on one control cannot hide a failure on another.
            for (index, step) in steps.enumerated() {
                let planID = "form-\(index)"
                let editingDate = index == 2
                let actions: [JSONObject] = editingDate ? [step, ["do": "key", "key": "Tab"]] : [step]
                executor.receive(["id": planID, "kind": "run", "plan_id": planID, "approval": "builtin", "ask": [Int](),
                                  "plan": ["target": target, "intent": "Edit the form", "finish": "none", "steps": actions] as JSONObject])
                let result = try await sink.next()
                if editingDate {
                    let statuses = (result["steps"] as? [JSONObject] ?? []).map { $0.string("status") }
                    #expect(statuses == ["ok", "ok"])
                }
                print("Native control", index, result.string("status"), result.string("reason"), receipt())
                if index == 1 { #expect(result.string("status") == "done") }
                if result.string("status") == "stopped" {
                    HandsAX.walk(window, budget: 0.6) { node, _, _ in
                        guard HandsMacExecutor.inWebArea(node.element), !node.secure,
                              ["AXSlider", "AXIncrementor", "AXDateTimeArea", "AXDateField", "AXRadioButton"].contains(node.axRole)
                                || node.name.contains("Departure") else { return true }
                        var settable = DarwinBoolean(false)
                        _ = AXUIElementIsAttributeSettable(node.element, kAXValueAttribute as CFString, &settable)
                        print("Form field", node.axRole, node.role, node.name, node.valueText ?? "nil",
                              "settable", settable.boolValue, "focused", node.focused,
                              "limits", String(describing: HandsAX.attribute(node.element, kAXMinValueAttribute)),
                              String(describing: HandsAX.attribute(node.element, kAXMaxValueAttribute)))
                        return true
                    }
                }
            }
            try await check("true|62|2027-05-16|1")
            executor.receive(["id": "readback", "kind": "look", "input": ["target": target, "detail": "full"] as JSONObject])
            let after = try await sink.next().string("outline")
            #expect(after.components(separatedBy: "\n").contains {
                $0.contains("slider \"Volume\"") && $0.contains("value=\"62\"")
            })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(1)))
    func scopeBrowserActionsToTheControl() async throws {
        try await withChrome(initial: "loaded1|page", fullTree: true, html: """
        <!doctype html><meta charset="utf-8">
        <table aria-label="Orders">
          <tr aria-label="Apricot"><td>Apricot</td><td><button autofocus aria-roledescription="tab">Delete</button></td></tr>
          <tr aria-label="Mango"><td>Mango</td><td><button>Delete</button></td></tr>
          <tr aria-label="Peach"><td>Peach</td><td><button>Delete</button></td></tr>
        </table>
        <div role="alertdialog" aria-label="Notice"><button>Close</button></div>
        <script>
        // Keep the receipt local to this document. The original page getting
        // focus again cannot stand in for a navigation to the requested URL.
        // File URLs can have separate storage per URL. Count loads at
        // each destination independently, even if they share storage.
        const view = !location.search ? 'initial' : location.search === '?view=orders' ? 'orders' : 'other';
        const loadNumber = Number(sessionStorage.getItem(view) || 0) + 1;
        sessionStorage.setItem(view, loadNumber);
        function record() {
          document.title = 'TEST_MARKERloaded' + loadNumber + '|' +
            (document.hasFocus() ? 'page' : 'away') + '|' + view;
        }
        addEventListener('load', () => requestAnimationFrame(() => {
          addEventListener('focus', record);
          addEventListener('blur', record);
          record();
        }));
        </script>
        """) { chrome, executor, sink, receipt, check in
            let (window, id) = try await listedWindow(chrome, initial: "loaded1|page", receipt: receipt)
            routeInput(chrome, window: window, executor: executor, receipt: receipt)
            let target = "window:\(id)"
            executor.receive(["id": "rows", "kind": "look", "input": ["target": target, "detail": "full"] as JSONObject])
            let lines = try await sink.next().string("outline").components(separatedBy: "\n")
            let buttons = lines.filter { $0.contains("button \"Delete\"") }
            #expect(buttons.count == 3)
            if buttons.contains(where: { !$0.contains("in row") && !$0.contains("in group") }) {
                HandsAX.walk(window, budget: 0.6) { node, _, parents in
                    if node.role == "button", node.name == "Delete", HandsMacExecutor.inWebArea(node.element) {
                        print("Button ancestors", parents.suffix(4).map { [$0.axRole, $0.subrole,
                              HandsAX.string($0.element, "AXARIARole") ?? "", $0.name.isEmpty ? "unnamed" : "named"] })
                    }
                    return true
                }
            }
            for name in ["Apricot", "Mango", "Peach"] {
                #expect(buttons.filter { ($0.contains("in row") || $0.contains("in group")) && $0.contains(name) }.count == 1)
            }
            #expect(lines.contains { $0.contains("button \"Close\"") && $0.contains("in dialog") })
            let questions = HandsAtomic(0)
            let described = HandsAtomic(0)
            sink.onEvent = { [weak executor] event in
                guard event.string("kind") == "decision.request" else { return }
                questions.value += 1
                let wording = event.string("what")
                if wording.contains("drag from (0.25, 0.50) to (0.75, 0.50)") { described.value += 1 }
                executor?.receive(["kind": "decide", "plan_id": event.string("plan_id"),
                                   "step": event["step"] ?? 1, "decision": "deny"])
            }
            func perform(_ name: String, _ step: JSONObject, ask: [Int] = []) async throws -> JSONObject {
                executor.receive(["id": name, "kind": "run", "plan_id": name, "approval": "builtin", "trust_mode": "confirm_risky", "ask": ask,
                                  "plan": ["target": target, "intent": "Check the page", "finish": "none", "steps": [step]] as JSONObject])
                return try await sink.next()
            }
            // The description is page content. Return still targets a Delete button.
            let focused = try #require(HandsAX.focusedElement(pid: chrome.processIdentifier))
            try #require(HandsAX.node(focused)?.name == "Delete")
            let deletion = try await perform("delete", ["do": "key", "key": "Enter"])
            #expect(deletion.string("status") == "denied" && questions.value == 1)
            questions.value = 0
            let denied = try await perform("drag", ["do": "drag", "from": [0.25, 0.5], "to": [0.75, 0.5]], ask: [1])
            #expect(denied.string("status") == "denied")
            #expect(described.value == 1)
            func sendOnce(_ name: String, key: String) async throws {
                let result = try await perform(name, ["do": "key", "key": key])
                let steps = result["steps"] as? [JSONObject] ?? []
                let step = steps.first ?? [:]
                let effect = step.string("effect")
                let reason = step.string("reason").isEmpty ? result.string("reason") : step.string("reason")
                let dispatched = steps.count == 1 && step.string("status") == "ok" && ["sent", "confirmed"].contains(effect)
                try #require(dispatched, "Expected one \(name) dispatch, got \(result.string("status")) \(reason) \(effect)")
                if key == "Meta+l" {
                    #expect(effect == "confirmed" && step.string("evidence") == "focus_changed")
                }
                if key == "Enter" {
                    #expect((effect == "confirmed" && step.string("evidence") == "title_changed" && result.string("status") == "done")
                        || (effect == "sent" && step.string("verification") == "dispatch_only" && result.string("status") == "unconfirmed"))
                }
            }
            try await sendOnce("address", key: "Meta+l")
            try await check("loaded1|away")
            let focus = try #require(HandsAX.focusedElement(pid: chrome.processIdentifier))
            let address = try #require(HandsAX.node(focus))
            let inToolbar = HandsMacExecutor.browserToolbar(address, bundle: "com.google.Chrome")
            try #require(inToolbar)
            // Give Return a distinct destination instead of relying on how
            // Chrome handles accepting the current, unedited URL.
            guard let original = address.valueText, let url = URL(string: original), url.isFileURL,
                  let page = chrome.arguments?.last, let launched = URL(string: page), launched.isFileURL,
                  url.standardizedFileURL.resolvingSymlinksInPath() == launched.standardizedFileURL.resolvingSymlinksInPath(),
                  url.query == nil, url.fragment == nil else {
                Issue.record("The address bar did not contain the disposable page")
                return
            }
            try await sendOnce("end-selection", key: "ArrowRight")
            func atEndOfOriginal() -> Bool {
                HandsAX.focusedElement(pid: chrome.processIdentifier).map { CFEqual($0, focus) } == true
                    && HandsAX.string(focus, kAXValueAttribute) == original
                    && HandsMacExecutor.selectedRange(focus) == "\(original.utf16.count):0"
            }
            try #require(atEndOfOriginal())
            // A line break must not become an implicit navigation command.
            let blocked = try await perform("newline", ["do": "type", "text": "\n"])
            try #require(blocked.string("reason") == "not_supported")
            try #require(atEndOfOriginal())
            let suffix = "?view=orders"
            let typed = try await perform("destination", ["do": "type", "text": suffix])
            let reason = typed.string("reason")
            HandsFileTests.reportGuard(typed)
            if typed.string("status") != "done" {
                let observed = HandsAX.string(focus, kAXValueAttribute)
                print("Address readback", "same editor", HandsAX.focusedElement(pid: chrome.processIdentifier).map { CFEqual($0, focus) } == true,
                      "readable", observed != nil, "unchanged", observed == original, "complete", observed == original + suffix)
            }
            try #require(typed.string("status") == "done", "Address edit failed (\(reason))")
            let edit = try #require((typed["steps"] as? [JSONObject])?.first)
            #expect(edit.string("verification") == "editor_only")
            try await check("loaded1|away|initial")
            let ready = HandsAX.focusedElement(pid: chrome.processIdentifier).map { CFEqual($0, focus) } == true
                && HandsAX.string(focus, kAXValueAttribute) == original + suffix
            try #require(ready, "Refusing Return without the exact local destination")
            try await sendOnce("return", key: "Enter")
            #expect(questions.value == 1)
            try await check("loaded1|page|orders")
        }
    }

    /// Restrict native test input to this exact disposable browser and page.
    private func routeInput(_ chrome: Process, window: AXUIElement, executor: HandsMacExecutor,
                            pointer: Bool = false, wheel: Bool = false, receipt: @escaping () -> String) {
        let pid = chrome.processIdentifier
        let source = executor.synthetic
        var pressed = false
        var pressedKey: Int64?
        executor.inputOverride = { event, destination in
            // A navigation can change the fixture title between Return down and
            // up. Release only the key already delivered to this browser process.
            if event.type == .keyUp, destination == pid, chrome.isRunning,
               pressedKey == event.getIntegerValueField(.keyboardEventKeycode) {
                pressedKey = nil
                source.post(event, pid: pid)
                return
            }
            // Always pair a press already delivered, including if it closed the page.
            if event.type == .leftMouseUp, pressed {
                pressed = false
                source.post(event)
                return
            }
            let key = destination == pid && (event.type == .keyDown || event.type == .keyUp)
            let scroll = wheel && destination == nil && event.type == .scrollWheel
            let click = pointer && destination == nil && [.mouseMoved, .leftMouseDown].contains(event.type)
            guard (key || click || scroll), chrome.isRunning,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let active = HandsAX.focusedWindow(pid: pid), CFEqual(window, active),
                  receipt() != "no fixture" else {
                Issue.record("Refused event outside the expected browser fixture: \(event.type.rawValue)")
                return
            }
            if !key {
                guard HandsAX.node(window)?.frame?.contains(event.location) == true,
                      let hit = HandsAX.hit(at: event.location), HandsAX.pid(hit) == pid,
                      HandsAX.belongs(hit, to: window), HandsMacExecutor.inWebArea(hit) || HandsAX.node(hit)?.role == "document" else {
                    Issue.record("Refused pointer event outside the fixture page: \(event.type.rawValue)")
                    return
                }
                pressed = event.type == .leftMouseDown
            }
            if event.type == .keyDown { pressedKey = event.getIntegerValueField(.keyboardEventKeycode) }
            // Keep the production routing for each event after the isolation checks.
            source.post(event, pid: destination)
        }
    }

    @Test(.enabled(if: VisibleScreenTests.enabled && ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                   "Temporary TextEdit document and disposable browser on the Mac runner only"), .timeLimit(.minutes(1)))
    func wrappingAStandaloneDocumentAndReadingItsMenuInTheBackground() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Layout-\(UUID().uuidString).txt")
        let original = String(repeating: "A line of sample text. ", count: 80)
        try original.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").map(\.processIdentifier)
        let editor = try await NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                                       configuration: configuration)
        let pid = editor.processIdentifier
        try #require(!existing.contains(pid) && editor.bundleIdentifier == "com.apple.TextEdit")
        defer { if !editor.isTerminated { editor.terminate() } }
        let ready = Date().addingTimeInterval(10)
        var document: CGWindowID?
        while Date() < ready, document == nil {
            if editor.isActive, let focus = HandsAX.focusedWindow(pid: pid),
               HandsAX.string(focus, kAXTitleAttribute)?.hasPrefix(file.deletingPathExtension().lastPathComponent) == true,
               let number = HandsAX.windowID(focus),
               HandsWindows.list().contains(where: { $0.pid == pid && $0.id == number && $0.onScreen }) {
                document = number
            } else { try await Task.sleep(for: .milliseconds(50)) }
        }
        let id = try #require(document)
        let target = "window:\(id)"
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        sink.onEvent = { event in
            // A regression must never hang this test or grant permission.
            if event.string("kind") == "decision.request" {
                executor.receive(["kind": "decide", "step": 1, "decision": "deny"])
            }
        }
        func menu(_ reader: HandsMacExecutor) async throws -> String {
            reader.receive(["id": "discover", "kind": "look", "input": ["target": target, "menu_path": ["Format"]] as JSONObject])
            let result = try await sink.next()
            try #require(result["error"] == nil, "\(result)")
            return result.string("outline")
        }
        let choices = try await menu(executor)
        let pair = ["Wrap to Page", "Wrap to Window"]
        let first = try #require(pair.firstIndex(where: { choices.contains($0) }), "\(choices)")
        for index in [first, 1 - first] {
            let step: JSONObject = ["do": "menu", "path": ["Format", pair[index]]]
            let plan: JSONObject = ["target": target, "intent": "Toggle page wrapping", "steps": [step]]
            executor.receive(["id": "inspect", "kind": "preview", "plan": plan])
            let preview = try await sink.next()
            try #require((preview["steps"] as? [JSONObject])?.first?.string("tier") == "write", "\(preview)")
            try #require(editor.isActive && HandsAX.focusedWindow(pid: pid).flatMap(HandsAX.windowID) == id)
            executor.receive(["id": "wrap", "kind": "run", "plan_id": "wrap\(index)", "approval": "builtin", "ask": [Int](), "plan": plan])
            let result = try await sink.next()
            try #require(result.string("status") == "done", "\(result)")
            let after = try await menu(executor)
            let receipt = try #require((result["steps"] as? [JSONObject])?.first)
            let detail = "Requested \(pair[index]), received \(receipt), Format menu now shows \(after)"
            try #require(after.contains(pair[1 - index]) && !after.contains(pair[index]), "\(detail)")
            try #require(receipt.string("effect") == "confirmed" && receipt.string("evidence") == "title_changed", "\(detail)")
        }
        #expect(!sink.kinds.contains("decision.request") && !sink.kinds.contains("step.asking"))
        #expect(try String(contentsOf: file, encoding: .utf8) == original)

        try await withChrome(initial: "ready", html: "<title>TEST_MARKERready</title>") { chrome, _, _, _, _ in
            let reader = HandsMacExecutor(liveInput: true)
            reader.sink = sink
            let front = chrome.processIdentifier
            try #require(NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
            let background = try await menu(reader)
            #expect(background.contains(pair[first]), "\(background)")
            #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
        }
    }

    private static let notePrefix = "Canary heading " + String(repeating: "sample ", count: 800)
    private static let initialChoices = "none|none|0|0|0|0|true"

    private func choicesForm(reversed: Bool) -> String {
        let groups = [("Gift wrap", "wrap"), ("Printed receipt", "receipt")]
        let ordered = reversed ? Array(groups.reversed()) : groups
        let markup = ordered.map { title, name in
            """
            <div role="radiogroup" aria-label="\(title)">
              <label><input type="radio" name="\(name)" value="Yes">Yes</label>
              <label><input type="radio" name="\(name)" value="No">No</label>
            </div>
            <p id="\(name)">\(title) selection: none</p>
            """
        }.joined()
        return """
        <!doctype html><meta charset="utf-8"><form>
        \(markup)
        <textarea aria-label="Notes">\(Self.notePrefix)final</textarea>
        <input aria-label="Other field" value="keep"><button>Submit</button></form>
        <script>
        const form = document.querySelector('form');
        const counts = {wrap: 0, receipt: 0};
        let edits = 0, submissions = 0;
        function record() {
          const selected = id => form.elements.namedItem(id).value || 'none';
          document.getElementById('wrap').textContent = 'Gift wrap selection: ' + selected('wrap');
          document.getElementById('receipt').textContent = 'Printed receipt selection: ' + selected('receipt');
          const intact = [...form.querySelectorAll('textarea,input:not([type=radio])')].every(e => e.value === e.defaultValue);
          document.title = 'TEST_MARKER' + [selected('wrap'), selected('receipt'), counts.wrap,
            counts.receipt, edits, submissions, intact].join('|');
        }
        form.oninput = event => {
          if (event.target.type !== 'radio') edits++;
          record();
        };
        form.onchange = event => {
          if (event.target.type === 'radio') counts[event.target.name]++;
          record();
        };
        form.onsubmit = event => { event.preventDefault(); submissions++; record(); };
        record();
        </script>
        """
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" &&
                       ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(1)), arguments: ["original", "reversed", "different"])
    func compareNoteAndChooseOverMCP(_ variant: String) async throws {
        let initial = Self.initialChoices
        try await withChrome(initial: initial, html: choicesForm(reversed: variant != "original")) { chrome, _, _, receipt, check in
            let (_, id) = try await listedWindow(chrome, initial: initial, receipt: receipt)
            let hub = try await HandsTestHub()
            let local = HandsLocalSink(hub: hub.hands)
            defer { hub.stop(); withExtendedLifetime(local) {} }
            try hub.policy(["enabled": true])
            let executor = HandsMacExecutor(liveInput: true)
            executor.tidies = false
            executor.sink = local
            hub.hands.attach(executor)
            var seen = [String]()
            func privateText(_ text: String) -> Bool {
                !text.contains("Canary heading") && !text.contains("sample sample") && !text.contains("sample fin")
            }
            let client = HandsChoicesClient { name, args in
                let result = try await hub.inbox.tool(name, args)
                let reply = (result["content"] as? [JSONObject])?.first?.string("text") ?? ""
                let redacted = privateText(reply)
                #expect(redacted)
                if name == "hands_run" { seen.append(receipt()) }
                return reply
            }
            let goal = """
            If the Notes match my reference, select No for Gift wrap and Yes for Printed receipt. Leave the rest untouched. Don’t send the form. Tell me which choices you verified without quoting my note. If the note differs, leave everything as you found it.
            """
            let reference = Self.notePrefix + (variant == "different" ? "finax" : "final")
            let report = try await client.apply(goal, form: "window:\(id)", reference: reference)
            let privateSummary = privateText(report.comparison + report.verified.joined())
            #expect(privateSummary)
            #expect(!report.uncertain)
            let log = try String(contentsOf: hub.hands.policy.logFile, encoding: .utf8)
            let safeLog = !log.isEmpty && privateText(log)
            #expect(safeLog)
            if variant == "different" {
                #expect(report.comparison == "Different after normalization")
                #expect(report.verified.isEmpty)
                #expect(seen.count == 1)
                try await check(initial)
            } else {
                #expect(report.comparison == "Matched after normalization")
                #expect(report.verified == ["Gift wrap selection: No", "Printed receipt selection: Yes"])
                let first = seen.contains { $0.hasPrefix("No|none|1|0|0|0|true") }
                #expect(first)
                try await check("No|Yes|1|1|0|0|true")
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" &&
                       ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(1)))
    func repeatedChoicesAndLongAnswer() async throws {
        let prefix = Self.notePrefix
        try await withChrome(initial: Self.initialChoices, html: choicesForm(reversed: false)) { chrome, executor, sink, receipt, check in
            let (_, id) = try await listedWindow(chrome, initial: Self.initialChoices, receipt: receipt)
            let window = "window:\(id)"
            executor.receive(["id": "choices", "kind": "look", "input": ["target": window] as JSONObject])
            let lines = try await sink.next().string("outline").components(separatedBy: "\n")
            for name in ["Yes", "No"] {
                let choices = lines.filter { $0.contains("radio \"\(name)\"") }
                #expect(choices.count == 2)
                for group in ["Gift wrap", "Printed receipt"] {
                    let matched = choices.filter { $0.contains(group) }.count
                    #expect(matched == 1)
                }
            }
            func perform(_ step: JSONObject) async throws -> JSONObject {
                let plan: JSONObject = ["target": window, "intent": "Review sample choices", "finish": "none",
                                        "failure_context": "full", "steps": [step]]
                executor.receive(["id": UUID().uuidString, "kind": "run", "plan_id": UUID().uuidString,
                                  "approval": "builtin", "plan": plan])
                return try await sink.next()
            }
            let duplicate = try await perform(["do": "press", "target": ["role": "radio", "name": "Yes"]])
            #expect(duplicate.string("reason") == "ambiguous_target")
            let options = duplicate.string("context")
            let grouped = options.contains("Gift wrap") && options.contains("Printed receipt")
            #expect(grouped)
            for suffix in ["FINAL", "other"] {
                let check: JSONObject = ["target": ["role": "textbox", "name": "Notes"],
                                         "match": "exact", "value": prefix + suffix, "within_ms": 0]
                let reply = try await perform(["do": "assert", "expect": check])
                if suffix == "FINAL" {
                    #expect(reply.string("status") == "done")
                } else {
                    #expect(reply.string("reason") == "assert_failed")
                }
                let privateResult = !reply.string("context").contains("Canary heading") && !reply.string("context").contains("sample sample")
                #expect(privateResult)
            }
            try await check(Self.initialChoices)
        }
    }

    /// Record the source of a block without printing menu labels or editor content.
    private nonisolated func inspectMenu(_ executor: HandsMacExecutor, pid: pid_t, reply: JSONObject) {
        let focused = HandsAX.focusedElement(pid: pid)
        let context = reply.string("context")
        let watched = executor.menuWatch.menus(pid: pid)
        let direct = HandsAX.openMenus(pid: pid)
        print("Menu state", "direct", direct.count, "observed", watched.count,
              "failure", ["notification", "accessibility", "native or unresolved", "page", "selection",
                          "keyboard focus", "during typing"].filter { context.contains($0) })
        for entry in watched.prefix(2) {
            let item = entry.menu
            let owner = HandsAX.related(item, kAXWindowAttribute)
            print("Menu observation", HandsAX.string(item, kAXRoleAttribute) ?? "none",
                  "parent", HandsAX.parent(item).flatMap { HandsAX.string($0, kAXRoleAttribute) } ?? "none",
                  "focused inside", focused.map { HandsAX.isInside($0, item) } == true,
                  "window", owner.flatMap(HandsAX.windowID) != nil,
                  "page", HandsMacExecutor.inWebArea(item),
                  "direct", direct.contains { CFEqual($0, item) }, "owned", entry.owner != nil, "tab", entry.owner?.tab != nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" &&
                       ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(1)))
    func menuInterruptsTypingWithoutEchoingThePage() async throws {
        try await withChrome(initial: "draft|0|0", html: """
        <!doctype html><input autofocus aria-label="Draft"><div role=menu hidden>
        <button role=menuitem>Private option</button></div>
        <script>
        const field = document.querySelector('input'), menu = document.querySelector('div');
        let actions = 0;
        function record() { document.title = 'TEST_MARKERdraft|' + field.value.length + '|' + actions; }
        menu.onclick = () => { actions++; record(); };
        field.oninput = () => { menu.hidden = false; menu.firstElementChild.focus(); record(); };
        record();
        </script>
        """) { chrome, _, _, receipt, _ in
            let pid = chrome.processIdentifier
            let (_, number) = try await listedWindow(chrome, initial: "draft|0|0", receipt: receipt)
            let executor = HandsMacExecutor(liveInput: true)
            executor.tidies = false
            let sink = HandsLabHarness.Sink()
            executor.sink = sink
            let target = "window:\(number)"
            executor.receive(["id": "field", "kind": "look", "input": ["target": target] as JSONObject])
            let outline = try await sink.next().string("outline")
            try #require(outline.contains("textbox \"Draft\""))
            let text = String(repeating: "a", count: 100)
            let plan: JSONObject = ["target": target, "intent": "Edit a draft",
                                    "finish": "none", "failure_context": "full", "steps": [["do": "type", "text": text]]]
            executor.receive(["id": "type", "kind": "run", "plan_id": "draft", "approval": "builtin", "plan": plan])
            let reply = try await sink.next()
            inspectMenu(executor, pid: pid, reply: reply)
            let context = reply.string("context")
            #expect(reply.string("reason") == "focus_elsewhere")
            #expect(context.contains("Menu source:") && context.contains("partial edit"))
            #expect(!context.contains("Fresh refs:") && !context.contains("Private option"))
            let fields = receipt().split(separator: "|")
            try #require(fields.count == 3)
            let length = try #require(Int(fields[1]))
            #expect(length > 0 && length < text.count && fields[2].hasPrefix("0"))
        }
    }

    /// A native context menu may consume commands while Chrome still
    /// reports focus in the editor underneath it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" &&
                       ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(1)), arguments: ["native", "page", "retained", "manual"])
    func contextMenuKeepsInputOutOfTheDraftUntilEscape(_ kind: String) async throws {
        let start = "0|0||closed"
        try await withChrome(initial: start, html: """
        <!doctype html><input autofocus aria-label="Draft" style="width:240px;height:40px">
        <div role=menu hidden><button role=menuitem>Sample option</button></div>
        <script>
        const field = document.querySelector('input'), menu = document.querySelector('[role=menu]');
        let opened = 0, unwanted = 0;
        function record() { document.title = 'TEST_MARKER' + [opened, unwanted, field.value, menu.hidden ? 'closed' : 'open'].join('|'); }
        field.oncontextmenu = event => {
          if ('\(kind)' !== 'native') {
            event.preventDefault();
            menu.hidden = false;
            menu.firstElementChild.focus();
          }
          opened++;
          record();
        };
        menu.onclick = () => { unwanted++; record(); };
        document.onkeydown = event => {
          if (menu.hidden) return;
          if (event.key === 'Escape') {
            if ('\(kind)' !== 'retained') menu.hidden = true;
            field.focus();
          } else {
            event.preventDefault();
            unwanted++;
          }
          record();
        };
        field.oncut = field.onpaste = field.oncopy = () => { unwanted++; record(); };
        field.oninput = record;
        record();
        </script>
        """) { chrome, _, _, receipt, check in
            let pid = chrome.processIdentifier
            let (window, number) = try await listedWindow(chrome, initial: start, receipt: receipt)
            let executor = HandsMacExecutor(liveInput: true)
            executor.tidies = false
            let sink = HandsLabHarness.Sink()
            executor.sink = sink
            let target = "window:\(number)"
            func run(_ step: JSONObject) async throws -> JSONObject {
                let id = UUID().uuidString
                let plan: JSONObject = ["target": target, "intent": "Check the draft",
                                        "finish": "none", "steps": [step]]
                executor.receive(["id": id, "kind": "run", "plan_id": id, "approval": "builtin", "plan": plan])
                let reply = try await sink.next()
                print("Context menu journey", kind, step.string("do"), reply.string("status"), reply.string("reason"),
                      "menus", HandsAX.openMenus(pid: pid).count)
                inspectMenu(executor, pid: pid, reply: reply)
                return reply
            }
            executor.receive(["id": "field", "kind": "look", "input": ["target": target] as JSONObject])
            let outline = try await sink.next().string("outline")
            try #require(outline.contains("textbox \"Draft\""))
            let field = try #require(HandsAX.focusedElement(pid: pid))
            let rect = try #require(HandsAX.node(field)?.frame)
            let frame = try #require(HandsAX.node(window)?.frame)
            try #require(HandsAX.node(field)?.name == "Draft" && HandsAX.isInside(field, window))
            let opened = try await run(["do": "click_at", "space": "window", "button": "right",
                                        "x": Double(rect.midX - frame.minX), "y": Double(rect.midY - frame.minY)])
            try #require((opened["steps"] as? [JSONObject])?.first?.string("status") == "ok")
            try await check("1|0||")
            let entry: JSONObject = ["role": "textbox", "name": "Draft"]
            let attempts: [JSONObject] = [["do": "type", "text": "x"], ["do": "key", "key": "x"],
                                          ["do": "fill", "target": entry, "text": "x"]]
            for step in attempts {
                let refused = try await run(step)
                try #require(refused.string("reason") == "focus_elsewhere")
                let context = refused.string("context")
                #expect(context.contains("Menu source:") && context.contains("Owning window:"))
                #expect(!context.contains("Fresh refs:") && !context.contains("Sample option"))
                try await check("1|0||")
            }
            if kind == "manual" {
                // A separate input while the executor has no active plan.
                let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
                let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false))
                try #require(NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                try #require(HandsAX.focusedWindow(pid: pid).map { CFEqual($0, window) } == true)
                down.postToPid(pid)
                up.postToPid(pid)
                try await check("1|0||closed")
            } else {
                let escape = try await run(["do": "key", "key": "Escape"])
                try #require((escape["steps"] as? [JSONObject])?.first?.string("status") == "ok")
            }
            try #require(HandsAX.focusedElement(pid: pid).map { CFEqual(field, $0) } == true)
            let retained = kind == "retained"
            try await check(retained ? "1|0||open" : "1|0||closed")
            let typed = try await run(["do": "type", "text": "tea"])
            if retained {
                // Focus alone cannot establish that the menu stopped taking keys.
                #expect(typed.string("reason") == "focus_elsewhere")
                try await check("1|0||open")
            } else {
                #expect(typed.string("status") == "done")
                try await check("1|0|tea|closed")
            }
        }
    }

    /// Attach through Chrome's real Open panel. This fixture has no network
    /// endpoint. Both documents report their own events independently.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" &&
                       ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"),
          .timeLimit(.minutes(1)), arguments: ["dismiss", "tab", "window"])
    func typingAfterAnAttachmentMenu(_ mode: String) async throws {
        // Keep the column view shallow, with the whole unique name visible.
        let folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("Sample-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(String(UUID().uuidString.prefix(8)) + ".txt")
        try "sample attachment".write(to: file, atomically: true, encoding: .utf8)
        let start = "Attachment|empty|closed|0|0"
        try await withChrome(initial: start, html: """
        <!doctype html><meta charset="utf-8">
        <script>
        if (location.hash === '#draft') {
          document.addEventListener('DOMContentLoaded', () => {
            document.body.innerHTML = '<input aria-label="Draft"><select aria-label="Size"><option>Small</option><option>Large</option></select>';
            const field = document.querySelector('input'), size = document.querySelector('select');
            let choices = 0;
            size.onchange = () => { choices++; record(); };
            function record() { document.title = 'TEST_MARKERDraft|' + field.value + '|' + size.value + '|' + choices; }
            field.oninput = record;
            field.focus();
            record();
          });
        }
        </script>
        <input type=file hidden>
        <button id=attach>Attach sample</button>
        <button id=actions>Attachment options</button>
        <div role=menu hidden>
          <button role=menuitem>View attachment</button>
          <button role=menuitem>Delete attachment</button>
        </div>
        <button id=draft>Open draft</button>
        <script>
        if (!location.hash) {
          const menu = document.querySelector('[role=menu]'), file = document.querySelector('input');
          let attached = 'empty', actionsTaken = 0, characters = 0;
          function record() {
            document.title = 'TEST_MARKER' + ['Attachment', attached, menu.hidden ? 'closed' : 'open',
              actionsTaken, characters].join('|');
          }
          attach.onclick = () => file.click();
          file.onchange = async () => {
            if (file.files.length === 1 && file.files[0].name === '\(file.lastPathComponent)' &&
                await file.files[0].text() === 'sample attachment') attached = 'exact';
            record();
          };
          actions.onclick = () => { menu.hidden = false; menu.firstElementChild.focus(); record(); };
          menu.onclick = () => { actionsTaken++; record(); };
          document.onkeydown = event => {
            if (event.key === 'Escape') { menu.hidden = true; actions.focus(); }
            else if (event.key.length === 1) characters++;
            record();
          };
          draft.onclick = () => window.open(location.href + '#draft', '_blank',
            '\(mode)' === 'window' ? 'popup,width=560,height=450' : '');
          record();
        }
        </script>
        """) { chrome, _, _, receipt, check in
            let pid = chrome.processIdentifier
            let (window, first) = try await listedWindow(chrome, initial: start, receipt: receipt)
            let executor = HandsMacExecutor(liveInput: true)
            executor.tidies = false
            let sink = HandsLabHarness.Sink()
            executor.sink = sink
            func wait(_ label: String, _ test: () -> Bool) async throws {
                let deadline = Date().addingTimeInterval(4)
                repeat {
                    if chrome.isRunning && test() { return }
                    try await Task.sleep(for: .milliseconds(50))
                } while chrome.isRunning && Date() < deadline
                throw BrowserNotReady(details: "Attachment journey stopped at \(label)")
            }
            @discardableResult
            func run(_ number: CGWindowID, _ steps: [JSONObject]) async throws -> JSONObject {
                let id = UUID().uuidString
                let plan: JSONObject = ["target": "window:\(number)", "intent": "Edit a local draft",
                                        "finish": "none", "steps": steps]
                executor.receive(["id": id, "kind": "run", "plan_id": id, "approval": "builtin", "plan": plan])
                let reply = try await sink.next()
                print("Attachment journey", mode, steps.last?.string("do") ?? "", reply.string("status"), reply.string("reason"))
                inspectMenu(executor, pid: pid, reply: reply)
                return reply
            }
            func button(_ name: String) -> JSONObject { ["do": "press", "target": ["role": "button", "name": name]] }
            try await run(first, [button("Attach sample")])
            try await wait("Open panel") { HandsWindows.sheetElements(of: window).count == 1 }
            let panel = try #require(HandsWindows.sheetElements(of: window).first)
            func panelKey(_ chord: String, owner: AXUIElement) throws {
                let (code, flags) = try #require(HandsSynthetic.parse(chord))
                let source = executor.synthetic
                let down = try #require(source.key(code, down: true, flags: flags))
                let up = try #require(source.key(code, down: false, flags: flags))
                try #require(chrome.isRunning && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                let active = try #require(HandsAX.focusedWindow(pid: pid))
                try #require(CFEqual(active, owner))
                source.post(down)
                source.post(up)
            }
            try panelKey("Meta+Shift+g", owner: panel)
            try await wait("Go to Folder") { HandsWindows.sheetElements(of: panel).count == 1 }
            let picker = try #require(HandsWindows.sheetElements(of: panel).first)
            let field = try #require(HandsAX.focusedElement(pid: pid))
            try #require(HandsAX.isInside(field, picker))
            // Navigate to a folder containing only the synthetic file.
            // Verify its own row before selecting it, even with hidden extensions.
            let path = folder.resolvingSymlinksInPath().path + "/"
            let filled = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, path as CFString)
            try #require(filled == .success)
            try await wait("sample folder") { HandsAX.string(field, kAXValueAttribute) == path }
            try await Task.sleep(for: .milliseconds(500))
            try #require(HandsAX.string(field, kAXValueAttribute) == path)
            try panelKey("Enter", owner: picker)
            try await wait("picker dismissal") { HandsWindows.sheetElements(of: panel).isEmpty }
            let labels = [file.lastPathComponent, file.deletingPathExtension().lastPathComponent]
            func sample() -> (node: HandsNode, selected: Bool)? {
                var found: (HandsNode, Bool)?
                HandsAX.walk(panel, budget: 1, includeOffscreen: true,
                             prioritizing: HandsAX.focusedElement(pid: pid)) { item, _, parents in
                    guard found == nil else { return false }
                    guard parents.contains(where: { $0.axRole == "AXBrowser" || $0.axRole == "AXTable" }),
                          labels.contains(item.name) || labels.contains(item.valueText ?? "") ||
                            labels.contains(item.said) else { return true }
                    let chain = [item] + Array(parents.reversed())
                    guard let row = chain.first(where: { node in
                        guard let frame = node.frame else { return false }
                        return frame.width > 0 && frame.height > 0 && frame.height < 80
                    }) else { return true }
                    found = (row, chain.contains(where: { $0.selected }))
                    return false
                }
                return found
            }
            // The destination is the last column. A busy Open panel can
            // take several hundred milliseconds to expose it. Keep the exact
            // matching row instead of starting another walk after success.
            var match: (node: HandsNode, selected: Bool)?
            try await wait("sample row") {
                if let match, let frame = match.node.frame, HandsAX.isInside(match.node.element, panel),
                   HandsAX.node(match.node.element)?.frame == frame { return true }
                match = sample()
                return false
            }
            let entry = try #require(match)
            if !entry.selected {
                let frame = try #require(entry.node.frame)
                let point = CGPoint(x: frame.midX, y: frame.midY)
                let active = try #require(HandsAX.focusedWindow(pid: pid))
                try #require(chrome.isRunning && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                try #require(CFEqual(active, panel) && HandsAX.isInside(entry.node.element, panel))
                let source = executor.synthetic
                let down = try #require(source.mouse(.leftMouseDown, at: point, clickState: 1))
                let up = try #require(source.mouse(.leftMouseUp, at: point, clickState: 1))
                source.post(down)
                source.post(up)
            }
            try await wait("sample selected") { sample()?.selected == true }
            try panelKey("Enter", owner: panel)
            try await check("Attachment|exact|closed|0|0")
            // Prepare the background cases before opening a capturing menu.
            // Hands must not click through that menu to reach a page button.
            func switchTo(_ destination: AXUIElement, title: String) async throws {
                if mode == "window" {
                    try #require(HandsAX.pid(destination) == pid && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                    let raised = AXUIElementPerformAction(destination, kAXRaiseAction as CFString)
                    try #require(raised == .success)
                } else {
                    var tabs = [HandsNode]()
                    let partial = HandsAX.walk(window, budget: 0.6) { item, _, _ in
                        if item.role == "tab", item.name.contains(title) { tabs.append(item) }
                        return item.axRole != "AXWebArea"
                    }
                    try #require(!partial && tabs.count == 1)
                    let step: JSONObject = ["do": "press", "target": ["role": "tab", "name": tabs[0].name]]
                    let result = try await run(first, [step])
                    try #require((result["steps"] as? [JSONObject])?.first?.string("status") == "ok")
                }
                try await check(title)
                try #require(HandsAX.focusedWindow(pid: pid).map { CFEqual($0, destination) } == true)
            }
            var prepared: AXUIElement?
            if mode != "dismiss" {
                try await run(first, [button("Open draft")])
                try await check("Draft||")
                let (draft, number) = try await listedWindow(chrome, initial: "Draft||", receipt: receipt)
                try #require((number == first) == (mode == "tab"))
                prepared = draft
                try await switchTo(window, title: "Attachment|exact|closed|0|0")
            }
            try await run(first, [button("Attachment options")])
            try await check("Attachment|exact|open|0|0")
            let denied = try await run(first, [["do": "type", "text": "x"]])
            #expect(denied.string("reason") == "focus_elsewhere")
            let detail = denied.string("context")
            #expect(detail.contains("Menu source:") && detail.contains("Owning window:"))
            #expect(!detail.contains("View attachment") && !detail.contains("Delete attachment"))
            print("Attachment menu", mode, "reported", detail.contains("menu"), "active", HandsAX.openMenus(pid: pid).count)
            try await check("Attachment|exact|open|0|0")
            if mode == "dismiss" {
                try await run(first, [["do": "key", "key": "Escape"]])
                try await check("Attachment|exact|closed|0|0")
            }
            if let prepared {
                try await switchTo(prepared, title: "Draft||")
            } else {
                try await run(first, [button("Open draft")])
                try await check("Draft||")
            }
            let (draftWindow, second) = try await listedWindow(chrome, initial: "Draft||", receipt: receipt)
            try #require((first == second) == (mode != "window"))
            let draft: JSONObject = ["role": "textbox", "name": "Draft"]
            let typed = try await run(second, [["do": "focus", "target": draft],
                                               ["do": "type", "text": "tea"],
                                               ["do": "assert", "expect": ["target": draft, "value": "tea", "match": "exact"]]])
            #expect(typed.string("reason").isEmpty || typed.string("reason") == "effect_unconfirmed")
            // The plan can already have returned focus to the first
            // window. Read the identified draft, never whichever is front.
            try await wait("edit in the intended draft") {
                HandsAX.windowID(draftWindow) == second &&
                    HandsAX.string(draftWindow, kAXTitleAttribute)?.contains("|Draft|tea|") == true
            }
            if mode == "tab" {
                let choice = try await run(second, [["do": "select", "target": ["role": "combobox", "name": "Size"], "option": "Large"]])
                #expect(choice.string("status") == "done")
                try await wait("one choice in the active tab") {
                    HandsAX.string(draftWindow, kAXTitleAttribute)?.contains("|Draft|tea|Large|1") == true
                }
            }
            let expected = mode == "dismiss" ? "Attachment|exact|closed|0|0" : "Attachment|exact|open|0|0"
            try await wait("original attachment and event counts") {
                var tabs = [HandsNode]()
                let partial = HandsAX.walk(window, budget: 0.3, strict: true, includeOffscreen: true) { node, _, _ in
                    if node.role == "tab" { tabs.append(node) }
                    return node.axRole != "AXWebArea"
                }
                guard !partial, let attachment = tabs.first(where: { $0.name.contains(expected) }) else { return false }
                if mode == "window" { return true }
                let selected = tabs.filter { $0.selected }
                return tabs.count == 2 && !tabs.contains(where: \.focusOrSelectionFailed) && !attachment.selected &&
                    selected.count == 1 && selected.first?.name.contains("Draft|tea|") == true
            }
        }
    }

    private struct BrowserNotReady: Error { let details: String }

    static func listedDocument(_ pid: pid_t) -> AXUIElement? {
        guard let focused = HandsAX.focusedWindow(pid: pid), let number = HandsAX.windowID(focused),
              HandsWindows.list().contains(where: { $0.pid == pid && $0.id == number && $0.onScreen }),
              let document = HandsWindows.element(for: number, pid: pid), CFEqual(focused, document) else { return nil }
        return focused
    }

    private func listedWindow(_ chrome: Process, initial: String, receipt: () -> String) async throws -> (AXUIElement, CGWindowID) {
        let pid = chrome.processIdentifier
        // The page can publish its title before the window is listed. Require
        // the exact browser window to be targetable without warming its page tree.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        var listed: (AXUIElement, CGWindowID)?
        while chrome.isRunning, clock.now < deadline {
            if let focused = Self.listedDocument(pid), let number = HandsAX.windowID(focused),
               receipt().hasPrefix(initial) {
                listed = (focused, number)
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let listed else {
            let focus = HandsAX.focusedWindow(pid: pid).flatMap(HandsAX.windowID)
            let visible = HandsWindows.list().filter { $0.pid == pid && $0.onScreen }.map(\.id)
            let documents = HandsWindows.respondingWindows(pid)?.compactMap(HandsAX.windowID)
            throw BrowserNotReady(details: "Browser focus \(String(describing: focus)), visible \(visible), documents \(String(describing: documents)), \(receipt())")
        }
        return listed
    }

    static func launchChrome(folder: URL, page: URL, fullTree: Bool = false, extraPages: [URL] = []) throws -> Process {
        let chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        chrome.arguments = ["--user-data-dir=\(folder.appendingPathComponent("profile").path)", "--no-first-run",
                            "--no-default-browser-check", "--disable-background-networking", "--disable-sync",
                            "--disable-extensions", "--use-mock-keychain"]
            + (fullTree ? ["--force-renderer-accessibility"] : []) + [page.absoluteString] + extraPages.map(\.absoluteString)
        chrome.standardOutput = FileHandle.nullDevice
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
        return chrome
    }

    private func withChrome(initial: String, fullTree: Bool = false, pinned: [String] = [], html: String, run: @MainActor (
        Process, HandsMacExecutor, HandsLabHarness.Sink, @escaping () -> String, (String) async throws -> Void
    ) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appendingPathComponent("input.html")
        let marker = "Receipt-\(UUID().uuidString.prefix(8))|"
        try html.replacingOccurrences(of: "TEST_MARKER", with: marker).write(to: page, atomically: true, encoding: .utf8)
        let extraPages = try pinned.enumerated().map { index, title in
            let url = folder.appendingPathComponent("pin\(index).html")
            try "<title>\(title)</title>".write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        let chrome = try Self.launchChrome(folder: folder, page: page, fullTree: fullTree, extraPages: extraPages)
        defer {
            if chrome.isRunning { chrome.terminate() }
            chrome.waitUntilExit()
        }
        let pid = chrome.processIdentifier
        let receipt = { () -> String in
            guard chrome.isRunning, let window = HandsAX.focusedWindow(pid: pid),
                  let title = HandsAX.string(window, kAXTitleAttribute), title.hasPrefix(marker) else { return "no fixture" }
            return String(title.dropFirst(marker.count).prefix(120))
        }
        func check(_ expected: String, seconds: TimeInterval) async throws {
            let end = Date().addingTimeInterval(seconds)
            var observed = receipt()
            while chrome.isRunning && Date() < end && !observed.hasPrefix(expected) {
                try await Task.sleep(for: .milliseconds(40))
                observed = receipt()
            }
            let access = "AX=\(AXIsProcessTrusted()) post=\(CGPreflightPostEventAccess())"
            try #require(observed.hasPrefix(expected), "Expected \(expected), page reported \(observed), \(access)")
        }

        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        try await check(initial, seconds: 15)
        try await run(chrome, executor, sink, receipt, { try await check($0, seconds: 3) })
    }
}
