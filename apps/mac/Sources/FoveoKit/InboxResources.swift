import Foundation

enum InboxResources {
    // The app ships these resources. SwiftPM runs directly from the checkout in tests.
    static func file(_ name: String, source: String) -> URL {
        if let resource = Bundle.main.url(forResource: name, withExtension: nil) { return resource }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../packages/mcp/" + source)
    }

    static func pairingPage(_ base: URL) throws -> Data {
        let source = try String(contentsOf: file("pair.html", source: "src/pairing.ts"), encoding: .utf8)
        guard let start = source.range(of: "<!doctype html>"), let end = source.range(of: "</html>"),
              start.lowerBound < end.upperBound else { throw InboxError.storage }
        // Keep every extension hook and the shared design. Retry from the app on Mac.
        let page = String(source[start.lowerBound..<end.upperBound])
            .replacingOccurrences(of: "${escapedUrl}", with: base.absoluteString)
            .replacingOccurrences(of: #"(?i)run this in the source folder<br><code>\$\{retryCommand\}</code>"#,
                                  with: "choose Pair Chrome Extension in Foveo.", options: .regularExpression)
            .replacingOccurrences(of: "in your terminal", with: "in Foveo")
            .replacingOccurrences(of: "from your terminal", with: "from Foveo")
        return Data(page.utf8)
    }
}
