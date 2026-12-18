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
        let events = '', painted = false, selected = false, last = '';
        function receipt() {
          const ready = painted && document.hasFocus() && document.activeElement === field;
          const range = field.selectionStart + ':' + field.selectionEnd;
          // macOS can handle Select All as a menu command without a DOM keydown.
          // Require the actual range change from the initial collapsed caret.
          if (ready && field.value === 'old' && range === '0:3') selected = true;
          document.title = '\(marker)' + events + '|' + encodeURIComponent(field.value) + '|' +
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
            let access = "AX=\(AXIsProcessTrusted()) post=\(CGPreflightPostEventAccess())"
            try #require(observed.hasPrefix(expected), "Expected \(expected), page reported \(observed), \(access)")
        }
        try await check("|old|ready|3:3|", seconds: 15)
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
