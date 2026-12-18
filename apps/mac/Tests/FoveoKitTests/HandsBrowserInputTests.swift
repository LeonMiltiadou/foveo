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
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appendingPathComponent("input.html")
        let marker = "Receipt-\(UUID().uuidString.prefix(8))|"
        try """
        <!doctype html><meta charset="utf-8"><input autofocus aria-label="Note" value="old">
        <script>
        const field = document.querySelector('input');
        let events = '';
        function receipt() {
          document.title = '\(marker)' + events + '|' + encodeURIComponent(field.value) + '|' +
            (document.hasFocus() && document.activeElement === field ? 'ready' : 'away');
        }
        for (const kind of ['keydown', 'keyup']) field.addEventListener(kind, e => {
          const key = e.key.toLowerCase();
          const modified = e.metaKey || e.ctrlKey || e.altKey || e.shiftKey;
          if (e.metaKey && key === 'a' && !events) events += 'A';
          else if (e.ctrlKey && key === 'k' && e.type === 'keydown') { events += 'K'; e.preventDefault(); }
          else if (e.type === 'keyup' && (events.endsWith('A') || events.endsWith('K')) && modified) return;
          else events += modified ? '!' : e.type === 'keydown' ? 'd' : 'u';
          receipt();
        });
        field.addEventListener('input', receipt);
        window.addEventListener('focus', receipt, true);
        window.addEventListener('blur', receipt, true);
        field.focus();
        receipt();
        </script>
        """.write(to: page, atomically: true, encoding: .utf8)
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
        func receipt() -> String {
            guard chrome.isRunning, let window = HandsAX.focusedWindow(pid: pid),
                  let title = HandsAX.string(window, kAXTitleAttribute), title.hasPrefix(marker) else { return "no fixture" }
            return String(title.dropFirst(marker.count).prefix(120))
        }
        func check(_ expected: String, seconds: TimeInterval = 3) async throws {
            let end = Date().addingTimeInterval(seconds)
            while chrome.isRunning && Date() < end && !receipt().hasPrefix(expected) {
                try await Task.sleep(for: .milliseconds(40))
            }
            let observed = receipt()
            try #require(observed.hasPrefix(expected), "Expected \(expected), page reported \(observed)")
        }
        try await check("|old|ready", seconds: 15)
        let executor = HandsMacExecutor(liveInput: false)
        let bar = HandsSession()
        executor.session = bar
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        let source = executor.synthetic
        func session(_ op: String) async throws {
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
        try await check("A|old|ready")
        try type("tea")
        try await check("Adududu|tea|ready")
        try shortcut("Control+k")
        try await check("AdududuK|tea|ready")
        try await session("end")
        try await session("touch")
        try type("xt")
        try await check("AdududuKdudu|teaxt|ready")
        try await session("end")
    }
}
