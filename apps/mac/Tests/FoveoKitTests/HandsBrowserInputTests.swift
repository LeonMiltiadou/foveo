import AppKit
import Testing
@testable import FoveoKit

/// Exercise the Mac event source against a real browser, independently of whether
/// its renderer exposes editable AX nodes. The page reports DOM events and its
/// value via the window title. No extension, debugger or accessibility launch flag.
@MainActor
struct HandsBrowserInputTests {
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
            func send(_ down: CGEvent?, _ up: CGEvent?) throws {
                let press = try #require(down), release = try #require(up)
                try #require(chrome.isRunning && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                try #require(receipt().contains("|ready"))
                source.post(press, pid: pid)
                source.post(release, pid: pid)
            }
            func shortcut(_ chord: String) throws {
                let (code, flags) = try #require(HandsSynthetic.parse(chord))
                try send(source.key(code, down: true, flags: flags), source.key(code, down: false, flags: flags))
            }
            func type(_ text: String) throws {
                for units in HandsSynthetic.chunks(text) {
                    try send(source.unicode(units, down: true), source.unicode(units, down: false))
                }
            }
            try await session("touch")
            try shortcut("Meta+a")
            try await check("|old|ready|0:3|")
            try type("tea")
            try await check("dududu|tea|ready|3:3|")
            try shortcut("Control+k")
            try await check("dududuK|tea|ready|3:3|")
            try await session("end")
            try await session("touch")
            try type("xt")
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
            let pid = chrome.processIdentifier
            // The page can publish its title before the window is listed. Require
            // the exact browser window to be targetable without warming its page tree.
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            var listed: (AXUIElement, CGWindowID)?
            while chrome.isRunning, clock.now < deadline {
                if let focused = HandsAX.focusedWindow(pid: pid), let number = HandsAX.windowID(focused),
                   HandsWindows.list().contains(where: { $0.pid == pid && $0.id == number && $0.onScreen }),
                   let document = HandsWindows.element(for: number, pid: pid), CFEqual(focused, document),
                   receipt().hasPrefix("old|0||0") {
                    listed = (focused, number)
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let (window, id) = listed else {
                let focus = HandsAX.focusedWindow(pid: pid).flatMap(HandsAX.windowID)
                let visible = HandsWindows.list().filter { $0.pid == pid && $0.onScreen }.map(\.id)
                let documents = HandsWindows.respondingWindows(pid)?.compactMap(HandsAX.windowID)
                Issue.record("Browser focus \(String(describing: focus)), visible \(visible), documents \(String(describing: documents)), \(receipt())")
                return
            }
            let target = "window:\(id)"
            executor.receive(["id": "page", "kind": "look", "input": ["target": target, "detail": "full", "max_tokens": 6000] as JSONObject])
            let look = try await sink.next()
            let outline = look.string("outline")
            try #require(outline.contains("textbox \"Draft\""), "\(look.string("error")) \(outline.suffix(750))")
            #expect(outline.contains("img \"Sketch\"") && outline.contains("window_pt="), "\(outline.suffix(500))")
            executor.inputOverride = { event, destination in
                guard destination == pid, chrome.isRunning, event.type == .keyDown || event.type == .keyUp,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      let active = HandsAX.focusedWindow(pid: pid), CFEqual(window, active),
                      receipt() != "no fixture" else { return }
                event.postToPid(pid)
            }
            defer { executor.inputOverride = nil }
            func plan(_ label: String, _ steps: [JSONObject]) async throws {
                executor.receive(["id": label, "kind": "run", "plan_id": label, "approval": "builtin", "ask": [Int](),
                                  "plan": ["target": target, "intent": "Edit draft", "finish": "none", "pace": "fast", "steps": steps] as JSONObject])
                let result = try await sink.next()
                let reason = result.string("reason") + result.string("error")
                let statuses = (result["steps"] as? [JSONObject] ?? []).map { $0.string("status") }
                try #require(result.string("status") == "done",
                             "\(label) \(receipt()) \(reason) \(statuses) \(result.string("context").prefix(480))")
            }
            let draft = ["role": "textbox", "name": "Draft", "match": "exact"]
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
            try await plan("styled", [
                ["do": "select_text", "target": ["role": "textbox", "name": "Styled"], "text": "tail"],
                ["do": "type", "text": "end"],
            ])
            try await check("aZbc|4|ABC|3|one%0A%0Atwo|bold end|bold")
        }
    }

    private func withChrome(initial: String, html: String, run: @MainActor (
        Process, HandsMacExecutor, HandsLabHarness.Sink, @escaping () -> String, (String) async throws -> Void
    ) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appendingPathComponent("input.html")
        let marker = "Receipt-\(UUID().uuidString.prefix(8))|"
        try html.replacingOccurrences(of: "TEST_MARKER", with: marker).write(to: page, atomically: true, encoding: .utf8)
        let chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        chrome.arguments = ["--user-data-dir=\(folder.appendingPathComponent("profile").path)", "--no-first-run",
                            "--no-default-browser-check", "--disable-background-networking", "--disable-sync",
                            "--disable-extensions", "--use-mock-keychain", page.absoluteString]
        chrome.standardOutput = FileHandle.nullDevice
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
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
            while chrome.isRunning && Date() < end && !receipt().hasPrefix(expected) {
                try await Task.sleep(for: .milliseconds(40))
            }
            let observed = receipt()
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
