import AppKit
import FoveoKit
import WebKit

// Test host for the Hands Accessibility scenarios (see HandsLabHarness). Runs the named scenarios in a
// real, running app process, prints one JSON line per scenario, and quits. Never shipped in Foveo.app.
let names = CommandLine.arguments.dropFirst().isEmpty ? HandsLabHarness.scenarios : Array(CommandLine.arguments.dropFirst())
let app = NSApplication.shared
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
