import AppKit

/// Optional adapter for an already running window manager. It never starts a
/// service, creates a Space, changes settings, requests access or runs a shell.
struct HandsSpaces {
    typealias Message = ([String]) -> Data?
    let message: Message

    private struct Space: Decodable {
        let id, index, display: Int
        let windows: [CGWindowID]
        let visible, fullScreen: Bool
        enum CodingKeys: String, CodingKey {
            case id, index, display, windows
            case visible = "is-visible", fullScreen = "is-native-fullscreen"
        }
    }

    private struct Window: Decodable {
        let id: CGWindowID
        let pid: pid_t
        let space: Int
        let sticky, minimized, hidden, fullScreen: Bool
        enum CodingKeys: String, CodingKey {
            case id, pid, space
            case sticky = "is-sticky", minimized = "is-minimized", hidden = "is-hidden", fullScreen = "is-native-fullscreen"
        }
    }

    private func spaces() -> [Space]? {
        guard let data = message(["query", "--spaces", "id,index,display,windows,is-visible,is-native-fullscreen"]) else { return nil }
        return try? JSONDecoder().decode([Space].self, from: data)
    }

    private func location(_ id: CGWindowID, pid: pid_t) -> Int? {
        guard let data = message(["query", "--windows", "id,pid,space,is-sticky,is-minimized,is-hidden,is-native-fullscreen",
                                  "--window", String(id)]),
              let window = try? JSONDecoder().decode(Window.self, from: data),
              window.id == id, window.pid == pid, !window.sticky, !window.minimized, !window.hidden, !window.fullScreen else { return nil }
        return window.space
    }

    enum Move: Equatable {
        case unavailable
        case pending(destination: Int)
        case arrived
    }

    func resolve(_ window: HandsAgentWindow, destination: Int) -> Move {
        guard let current = spaces()?.first(where: { $0.windows.contains(window.id) }),
              location(window.id, pid: window.pid) == current.index else { return .pending(destination: destination) }
        if current.id == destination { return .arrived }
        return current.visible ? .unavailable : .pending(destination: destination)
    }

    /// Only an unused desktop or one holding just this session's windows.
    /// Returning a window uses the visible desktop on its original display.
    func move(_ window: HandsAgentWindow, away: Bool, owned: Set<CGWindowID>, limit: Int, allowed: () -> Bool) -> Move {
        guard allowed(), let all = spaces(),
              let source = all.first(where: { $0.windows.contains(window.id) }),
              !source.fullScreen, source.visible == away,
              away || window.pendingSpace == nil || window.pendingSpace == source.id,
              let destination = all.first(where: {
                  $0.display == source.display && $0.visible != away && !$0.fullScreen && $0.index > 0
                      && (!away || ($0.windows.count < limit && $0.windows.allSatisfy(owned.contains)))
              }),
              location(window.id, pid: window.pid) == source.index, allowed() else { return .unavailable }
        // A timed-out command can still take effect. Keep the stable destination
        // ID until we see the window there or confirm it stayed on the source.
        _ = message(["window", String(window.id), "--space", String(destination.index)])
        for attempt in 0..<4 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.03) }
            if let current = spaces()?.first(where: { $0.windows.contains(window.id) }) {
                if current.id == destination.id { return .arrived }
                if attempt == 3, current.id == source.id, location(window.id, pid: window.pid) == current.index {
                    return .unavailable
                }
            }
        }
        return .pending(destination: destination.id)
    }

    /// Focus an exact window, including one on another Space. Callers check
    /// the resulting foreground window independently before sending any input.
    func focus(_ id: CGWindowID, pid: pid_t, allowed: () -> Bool) -> Bool {
        guard allowed(), location(id, pid: pid) != nil, allowed() else { return false }
        return message(["window", "--focus", String(id)]) != nil
    }

    /// Use only the same binary as a running service of this user. Resolve the
    /// installation path directly, never via a caller's PATH or a plan argument.
    static func running() -> HandsSpaces? {
        guard !Thread.isMainThread else { return nil }
        let paths = ["/opt/homebrew/bin/yabai", "/usr/local/bin/yabai"].compactMap { path -> String? in
            guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        guard !paths.isEmpty, let data = run("/usr/bin/pgrep", ["-x", "-u", String(getuid()), "yabai"]),
              let pid = pid_t(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(cString: buffer)
        guard paths.contains(path) else { return nil }
        return HandsSpaces { run(path, ["-m"] + $0) }
    }

    private static func run(_ path: String, _ arguments: [String]) -> Data? {
        let process = Process(), pipe = Pipe()
        let done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        guard done.wait(timeout: .now() + 0.35) == .success else {
            if process.isRunning { process.terminate() }
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return try? pipe.fileHandleForReading.readToEnd() ?? Data()
    }
}
