import Foundation
import Testing

/// A defaults suite whose file lives in the temporary directory.
/// A suite under Library/Preferences is written again after the test process exits.
enum TestPreferences {
    struct Suite {
        let defaults: UserDefaults
        let name: String
        let directory: URL

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    static func make() throws -> Suite {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stackling-defaults-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = directory.appendingPathComponent("suite").path
        return Suite(defaults: try #require(UserDefaults(suiteName: name)), name: name, directory: directory)
    }

    /// Only the old throwaway names. The app's own preferences file is never a match.
    static func isThrowaway(_ name: String) -> Bool {
        name.hasPrefix("io.github.stackling.tests.") || name.hasPrefix("StacklingTests-")
    }

    static func throwawayNames() -> Set<String> {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(names.filter { isThrowaway($0.replacingOccurrences(of: ".plist", with: "")) })
    }
}
