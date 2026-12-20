import AppKit
import FoveoKit
import WebKit

// Test host for the Hands Accessibility scenarios (see HandsLabHarness). Runs the named scenarios in a
// real, running app process, prints one JSON line per scenario, and quits. Never shipped in Foveo.app.
let arguments = Array(CommandLine.arguments.dropFirst())
let app = NSApplication.shared

// `--serve-web <html>`: a page in a window of its own process, for a scenario that reads it from outside (WebKit
// builds a page's accessibility only for a reader in another process). Prints its window number, and ends when
// the scenario closes its input.
if arguments.first == "--serve-web", arguments.count == 2 {
    nonisolated(unsafe) var served: NSWindow?
    app.setActivationPolicy(.accessory)
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 420, height: 200))
            web.loadHTMLString(arguments[1], baseURL: URL(string: "https://lab.invalid/start"))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "Web address"
            window.isReleasedWhenClosed = false
            window.contentView = web
            window.center()
            window.makeKeyAndOrderFront(nil)
            served = window
            print("{\"window\": \(window.windowNumber), \"pid\": \(getpid())}")
            fflush(stdout)
        }
    }
    DispatchQueue.global().async {
        // A test can stall only this helper's main thread. Signal exactly when AX
        // stops responding and when the same window is ready again.
        while let byte = FileHandle.standardInput.readData(ofLength: 1).first {
            if byte == 1 {
                DispatchQueue.main.sync {
                    FileHandle.standardOutput.write(Data([1]))
                    Thread.sleep(forTimeInterval: 6)
                    FileHandle.standardOutput.write(Data([2]))
                }
            }
        }
        exit(0)
    }
    app.run()
    withExtendedLifetime(served) {}
}

#if DEBUG
// Only the disposable test host can create the form or send an untagged
// mouse event. The product has no route for answering a question this way.
if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
   ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted" {
    MainActor.assumeIsolated {
        HandsLabHarness.questionBrowser = { folder, mode in
            let page = folder.appendingPathComponent("sample.html")
            try """
            <!doctype html><title>Sample</title>
            <form id="request" aria-label="Sample request">
              <label>Quantity <input value="1"></label>
              <button>Record sample</button>
            </form>
            <script>
              const form = document.querySelector('form');
              const field = form.querySelector('input');
              let redrawn = false;
              const variant = '\(mode)';
              if (variant === 'check') form.insertAdjacentHTML('beforeend', '<label>Express <input type="checkbox"></label>');
              if (variant === 'picker') form.insertAdjacentHTML('beforeend', '<select aria-label="Size"><option>Small</option><option>Large</option></select>');
              let clicks = 0, submits = 0, armed = false, change = 'ready';
              function record() {
                const name = location.hash === '#sibling' ? 'Sibling' : 'Sample';
                document.title = [name, change, clicks, submits].join('|') + (redrawn ? '|redrawn' : '');
              }
              const button = form.querySelector('button');
              if ('\(mode)' === 'linked') {
                button.setAttribute('form', form.id);
                form.after(button);
              }
              if (['reveal', 'reveal-hidden'].includes('\(mode)')) {
                button.style.cssText = 'position:absolute;top:calc(100vh - 6px);left:20px;height:40px';
                addEventListener('scroll', () => {
                  if (change !== 'away' || scrollY === 0) return;
                  field.value = '7';
                  if ('\(mode)' === 'reveal-hidden') button.hidden = true;
                  change = button.hidden ? 'hidden' : 'scrolled';
                  record();
                });
              }
              document.onclick = event => { if (event.target.tagName === 'BUTTON') { clicks++; record(); } };
              form.onsubmit = event => { event.preventDefault(); submits++; record(); };
              field.onfocus = () => { armed = true; };
              window.onblur = () => {
                if (!armed || change !== 'ready') return;
                if (['form', 'linked'].includes('\(mode)')) field.value = '7';
                if (variant === 'replace') button.replaceWith(button.cloneNode(true));
                if (variant === 'redraw' || variant === 'redraw-change') {
                  function redraw() {
                    const current = form.querySelector('button');
                    current.replaceWith(current.cloneNode(true));
                    if (variant === 'redraw-change') field.value = '7';
                    redrawn = true;
                    record();
                  }
                  setInterval(redraw, 700);
                  // Also replace the button between a pointer move and mouse down.
                  form.addEventListener('pointerover', event => {
                    if (event.target.tagName === 'BUTTON') redraw();
                  }, { once: true });
                }
                if (variant === 'label') button.textContent = 'Record all samples';
                if (variant === 'shift') button.style.transform = 'translateY(60px)';
                if (variant === 'check') form.querySelector('[type=checkbox]').checked = true;
                if (variant === 'picker') form.querySelector('select').selectedIndex = 1;
                change = 'away';
                record();
              };
              // Begin only after the initial viewport and button layout have painted.
              if (location.hash === '#sibling') record();
              else requestAnimationFrame(() => requestAnimationFrame(record));
            </script>
            """.write(to: page, atomically: true, encoding: .utf8)
            let chrome = Process()
            chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
            chrome.arguments = ["--user-data-dir=\(folder.appendingPathComponent("profile").path)", "--no-first-run",
                                "--no-default-browser-check", "--disable-background-networking", "--disable-sync",
                                "--disable-extensions", "--use-mock-keychain", page.absoluteString]
            if mode == "tab" { chrome.arguments?.append(page.absoluteString + "#sibling") }
            chrome.standardOutput = FileHandle.nullDevice
            chrome.standardError = FileHandle.nullDevice
            try chrome.run()
            return chrome
        }
        HandsLabHarness.readerActivity = { point in
            // A navigation key in a disposable reader, while the cursor is over the bar.
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: false) else { return false }
            for event in [down, up] {
                event.flags = []
                event.location = point
                event.post(tap: .cghidEventTap)
            }
            return true
        }
        HandsLabHarness.clickTestPanel = { panel, point in
            guard panel.isVisible, !panel.ignoresMouseEvents,
                  NSWindow.windowNumber(at: NSPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y),
                                        belowWindowWithWindowNumber: 0) == panel.windowNumber,
                  let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
            else { return false }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return true
        }
    }
}
#endif

let names = arguments.isEmpty ? HandsLabHarness.scenarios : arguments
// The safety-fill page needs a web view; WebKit stays out of FoveoKit, so the host makes it.
MainActor.assumeIsolated {
    HandsLabHarness.makeWebView = { html in
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 420, height: 200))
        // An address of its own (never fetched: the page is the string), so a check on the URL has one to read.
        web.loadHTMLString(html, baseURL: URL(string: "https://lab.invalid/start"))
        return web
    }
}
app.setActivationPolicy(.accessory)
DispatchQueue.main.async {
    Task { @MainActor in
        for name in names {
            // A scenario that hangs (even with the main thread stuck) says which one and ends the host, so the
            // test that started it fails instead of holding the whole run.
            let watchdog = DispatchWorkItem {
                let line = (try? JSONSerialization.data(withJSONObject: ["scenario": name, "error": "timed out after 45 s",
                                                                         "trail": HandsLabHarness.trail()], options: .sortedKeys))
                print(String(decoding: line ?? Data(), as: UTF8.self))
                fflush(stdout)
                exit(1)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: watchdog)
            let result = await HandsLabHarness.run(name)
            watchdog.cancel()
            let data = (try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys)) ?? Data("{}".utf8)
            print(String(decoding: data, as: UTF8.self))
            fflush(stdout)
        }
        exit(0)
    }
}
app.run()
