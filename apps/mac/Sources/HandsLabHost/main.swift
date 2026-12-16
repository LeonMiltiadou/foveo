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
        web.loadHTMLString(html, baseURL: nil)
        return web
    }
}
app.setActivationPolicy(.accessory)
DispatchQueue.main.async {
    Task { @MainActor in
        for name in names {
            let result = await HandsLabHarness.run(name)
            let data = (try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys)) ?? Data("{}".utf8)
            print(String(decoding: data, as: UTF8.self))
            fflush(stdout)
        }
        exit(0)
    }
}
app.run()
