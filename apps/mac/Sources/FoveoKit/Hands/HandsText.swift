import Foundation

/// Text as a person reads it, for comparing what an app shows with what a plan asked for: invisible
/// direction marks dropped (Calculator wraps its display in them), runs of spaces and tabs collapsed, ends
/// trimmed. Line breaks are kept, so a multi-line value still compares line by line.
enum HandsText {
    /// Bidi and direction marks: LRM, RLM, ALM, the embeddings and overrides, and the isolates.
    static let marks: Set<UInt32> = [0x200E, 0x200F, 0x061C, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]

    static func normalized(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var space = false
        for scalar in text.unicodeScalars where !marks.contains(scalar.value) {
            // Horizontal whitespace (spaces, tabs, no-break spaces) collapses to one space; line breaks stay.
            if scalar.properties.isWhitespace, !["\n", "\r", "\u{2028}", "\u{2029}"].contains(scalar) {
                space = true
                continue
            }
            if space, !out.isEmpty, out.last != "\n" { out.append(" ") }
            space = false
            out.append(scalar)
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// For matching names and text: normalized and case-folded.
    static func key(_ text: String) -> String { normalized(text).lowercased() }

    /// For a fill's read-back: direction marks dropped and line endings read alike, every other character kept,
    /// so a field that dropped a space or a line break did not take what was asked.
    static func exact(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        func clean(_ text: String) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.filter { !marks.contains($0.value) }))
                .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        return clean(a) == clean(b)
    }

    /// The same text once normalized: what a field shows is what was typed.
    static func same(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        return normalized(a) == normalized(b)
    }
}
