import AppKit
import FoveoKit

// Test host for the Hands Accessibility scenarios (see HandsLabHarness). Runs the named scenarios in a
// real, running app process, prints one JSON line per scenario, and quits. Never shipped in Foveo.app.
let names = CommandLine.arguments.dropFirst().isEmpty ? HandsLabHarness.scenarios : Array(CommandLine.arguments.dropFirst())
let app = NSApplication.shared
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
