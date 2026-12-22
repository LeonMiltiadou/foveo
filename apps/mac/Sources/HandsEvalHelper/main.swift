import CoreGraphics
import Foundation

// Zero-CLT eval helper binary for disposable macOS VMs (never shipped in Foveo.app).
// Posts two real hardware-level Escape key events via CoreGraphics to exercise Hands'
// live Esc x2 human-takeover gate without invoking `swift -e` (which triggers macOS's
// "Install Command Line Developer Tools" dialog on vanilla VMs).
let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments == ["--escape-takeover"] else {
    FileHandle.standardError.write(Data("Usage: foveo-eval-helper --escape-takeover\n".utf8))
    exit(2)
}

for index in 0..<2 {
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false) else {
        FileHandle.standardError.write(Data("Failed to create CGEvent for Escape key.\n".utf8))
        exit(1)
    }
    down.flags = []
    up.flags = []
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
    if index == 0 {
        Thread.sleep(forTimeInterval: 0.12)
    }
}
exit(0)
