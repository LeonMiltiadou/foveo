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
