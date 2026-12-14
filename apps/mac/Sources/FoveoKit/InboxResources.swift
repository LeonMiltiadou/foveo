import Foundation

enum InboxResources {
    // The app ships these resources. Debug builds (SwiftPM tests) read them from the checkout;
    // release builds must not carry a path from the machine that built them.
    static func file(_ name: String, source: String) -> URL {
        if let resource = Bundle.main.url(forResource: name, withExtension: nil) { return resource }
        #if DEBUG
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../packages/mcp/" + source)
        #else
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/" + name)
        #endif
    }

    static func pairingPage(_ base: URL) throws -> Data {
        let source = try String(contentsOf: file("pair.html", source: "src/pairing.ts"), encoding: .utf8)
        guard let start = source.range(of: "<!doctype html>"), let end = source.range(of: "</html>"),
              start.lowerBound < end.upperBound else { throw InboxError.storage }
        // Keep every extension hook and the shared design. Retry from the app on Mac.
        let page = String(source[start.lowerBound..<end.upperBound])
            .replacingOccurrences(of: "${escapedUrl}", with: base.absoluteString)
            .replacingOccurrences(of: #"(?i)run this in the source folder<br><code>\$\{retryCommand\}</code>"#,
                                  with: "choose Pair Browser in Foveo.", options: .regularExpression)
            .replacingOccurrences(of: "in your terminal", with: "in Foveo")
            .replacingOccurrences(of: "from your terminal", with: "from Foveo")
        return Data(page.utf8)
    }
}
