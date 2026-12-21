import Foundation

/// Text as a person reads it, for comparing what an app shows with what a plan asked for: compatibility forms
/// folded (NFKC), invisible direction and zero-width marks dropped (Calculator wraps its display in them),
/// no-break and thin spaces read as spaces, runs of spaces and tabs collapsed within each line, ends trimmed.
/// Line breaks are kept, so a multi-line value still compares line by line.
enum HandsText {
    /// Bidi and direction marks: ALM, LRM, RLM, the embeddings and overrides, and the isolates.
    static let marks: Set<UInt32> = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
    /// Zero-width spaces and joiners, and the byte order mark.
    static let zeroWidth: Set<UInt32> = [0x200B, 0x200C, 0x200D, 0xFEFF]
    /// Spaces that read as a plain space: no-break, figure, thin and narrow no-break.
    static let spaces: Set<UInt32> = [0x00A0, 0x2007, 0x2009, 0x202F]
    private static let lineBreaks: Set<Unicode.Scalar> = ["\n", "\r", "\u{2028}", "\u{2029}"]

    /// The normalized form, case kept.
    static func normalized(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var space = false
        var lastBreak = false
        for scalar in text.precomposedStringWithCompatibilityMapping.unicodeScalars {
            if marks.contains(scalar.value) || zeroWidth.contains(scalar.value) { continue }
            if lineBreaks.contains(scalar) {
                // \r\n is one break.
                if scalar == "\n", lastBreak, out.last == "\n" { lastBreak = false; continue }
                while out.last == " " { out.removeLast() }
                out.append("\n")
                space = false
                lastBreak = scalar == "\r"
                continue
            }
            lastBreak = false
            // Horizontal whitespace (spaces, tabs, no-break and thin spaces) collapses to one space within a line.
            if spaces.contains(scalar.value) || scalar.properties.isWhitespace {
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
    static func normalize(_ text: String) -> String { normalized(text).lowercased() }

    /// The same as `normalize`, under the name the older call sites use.
    static func key(_ text: String) -> String { normalize(text) }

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

    // MARK: Match modes

    /// How a plan compares text: the schema's Match.
    enum Mode: String {
        case contains, exact, word, number, regex

        init(_ raw: Any?) { self = (raw as? String).flatMap(Mode.init(rawValue:)) ?? .contains }
    }

    /// A number as written: digit groups split by a separator (, . ' ’ or a space, thin spaces included) with an
    /// optional decimal part, or plain digits with one.
    private static let numberPattern = try! NSRegularExpression(pattern: #"-?\d{1,3}(?:[,.'’ ]\d{3})+(?:[.,]\d+)?|-?\d+(?:[.,]\d+)?"#)

    /// Every number written in the text, in one form: group separators dropped, the decimal part after a full stop,
    /// leading and trailing zeros trimmed ("4,857", "4 857" and "4857.00" are all "4857"). Both sides of a number
    /// match are read this way, so a grouping either side reads alike.
    static func numbers(_ text: String) -> [String] {
        let clean = normalized(text).replacingOccurrences(of: "−", with: "-")
        let range = NSRange(clean.startIndex..., in: clean)
        return numberPattern.matches(in: clean, range: range).compactMap { found in
            guard let span = Range(found.range, in: clean) else { return nil }
            var token = String(clean[span])
            let negative = token.hasPrefix("-")
            if negative { token.removeFirst() }
            var whole = token, fraction = ""
            // The last separator is the decimal point when what follows it is not a group of three ("4,857.5", "3,5").
            if let last = token.lastIndex(where: { ",.'’ ".contains($0) }) {
                let after = token[token.index(after: last)...]
                if after.count != 3, token[last] == "." || token[last] == "," {
                    whole = String(token[..<last])
                    fraction = String(after)
                }
            }
            whole = whole.filter(\.isNumber)
            while fraction.hasSuffix("0") { fraction.removeLast() }
            let trimmed = String(whole.drop { $0 == "0" })
            return (negative ? "-" : "") + (trimmed.isEmpty ? "0" : trimmed) + (fraction.isEmpty ? "" : "." + fraction)
        }
    }

    private static let regexLock = NSLock()
    nonisolated(unsafe) private static var regexCache = [String: NSRegularExpression?]()

    /// Patterns Foveo refuses: those that can run for minutes on a short string (a quantified group that holds a
    /// quantifier or an alternation, (a+)+ or (a|aa)*, and back-references), and look-arounds and inline flags,
    /// which Foveo for Chrome's linear-time matcher does not read. The same rule as Foveo for Chrome.
    /// Read group by group, however deep, so extra parentheses (`^((a+))+$`) hide nothing.
    static func runaway(_ pattern: String) -> Bool {
        let p = Array(pattern)
        var groups = [Bool]() // per open group: holds a quantifier or an alternation, at any depth
        var i = 0
        while i < p.count {
            let c = p[i]
            if c == "\\" {
                // A back-reference, or an octal escape (\012) that reads like one.
                if i + 1 < p.count, p[i + 1].isNumber && p[i + 1] != "0" || p[i + 1] == "k"
                    || p[i + 1] == "0" && i + 2 < p.count && p[i + 2].isNumber { return true }
                i += 2
                continue
            }
            if c == "[" {
                i += 1
                while i < p.count, p[i] != "]" { i += p[i] == "\\" ? 2 : 1 }
                i += 1
                continue
            }
            if c == "(" {
                groups.append(false)
                i += 1
                // (?: and (?<name> only: the group's kind, never a quantifier.
                if i < p.count, p[i] == "?" {
                    i += 1
                    if i < p.count, p[i] == ":" {
                        i += 1
                    } else if i + 1 < p.count, p[i] == "<", p[i + 1].isLetter || p[i + 1] == "_" {
                        while i < p.count, p[i] != ">" { i += 1 }
                        i += 1
                    } else {
                        return true
                    }
                }
                continue
            }
            if c == ")" {
                let risky = groups.popLast() ?? false
                i += 1
                let repeated = i < p.count && "+*{".contains(p[i])
                if risky && repeated { return true }
                if !groups.isEmpty { groups[groups.count - 1] = groups[groups.count - 1] || risky || repeated || (i < p.count && p[i] == "?") }
                continue
            }
            if "+*?{|".contains(c), !groups.isEmpty { groups[groups.count - 1] = true }
            i += 1
        }
        return false
    }

    /// The most text a regular expression is tested against, and for how long.
    static let regexText = 20_000
    static let regexBudget: TimeInterval = 0.05

    /// A regex of at most 200 characters, compiled once; nil when it does not compile or could run away.
    static func regex(_ pattern: String) -> NSRegularExpression? {
        guard pattern.count <= 200, !runaway(pattern) else { return nil }
        return regexLock.withLock {
            if let cached = regexCache[pattern] { return cached }
            let compiled = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            if regexCache.count > 64 { regexCache.removeAll() }
            regexCache[pattern] = compiled
            return compiled
        }
    }

    /// Whether `haystack` (what is there) matches `want` (what the plan asked for) in a mode.
    /// contains: `want` is in it. `either`: or it is in `want` (names: "Save" is wanted, "Save As…" is not the
    /// only way round). exact: equal. number: one of its numbers is the wanted number. regex: found in it.
    static func matches(_ haystack: String, _ want: String, mode: Mode, either: Bool = false) -> Bool {
        switch mode {
        case .contains:
            let have = normalize(haystack), need = normalize(want)
            // Nothing wanted: only nothing there matches (an empty field).
            guard !need.isEmpty else { return have.isEmpty }
            return have.contains(need) || (either && have.count >= 2 && need.contains(have))
        case .exact:
            return normalize(haystack) == normalize(want)
        case .word:
            let have = normalize(haystack), need = normalize(want)
            guard !need.isEmpty else { return false }
            let isWordChar: (Character) -> Bool = { $0.isLetter || $0.isNumber }
            var start = have.startIndex
            while start < have.endIndex, let range = have.range(of: need, range: start..<have.endIndex) {
                let beforeOK = range.lowerBound == have.startIndex || !isWordChar(have[have.index(before: range.lowerBound)])
                let afterOK = range.upperBound == have.endIndex || !isWordChar(have[range.upperBound])
                if beforeOK && afterOK { return true }
                start = have.index(after: range.lowerBound)
            }
            return false
        case .number:
            guard let need = numbers(want).first else { return false }
            return numbers(haystack).contains(need)
        case .regex:
            return regexSearch(haystack, want) ?? false
        }
    }

    /// A regex search, bounded: true found, false searched all of it and found nothing, nil could not tell (the
    /// pattern is refused or does not compile, the text is longer than `regexText`, or the search ran past its
    /// time budget). Nil proves neither that something is there nor that it is gone.
    static func regexSearch(_ haystack: String, _ want: String) -> Bool? {
        guard let pattern = regex(want) else { return nil }
        let have = normalized(haystack)
        // Never a prefix: cutting the text would make up an end for $ to match.
        guard have.utf16.count <= regexText else { return nil }
        var found = false, cut = false
        let end = Date().addingTimeInterval(regexBudget)
        pattern.enumerateMatches(in: have, options: [.reportProgress], range: NSRange(have.startIndex..., in: have)) { result, _, stop in
            if result != nil {
                found = true
                stop.pointee = true
            } else if Date() > end {
                cut = true
                stop.pointee = true
            }
        }
        return found ? true : cut ? nil : false
    }

    /// Levenshtein distance, capped: past `limit` it stops counting.
    static func distance(_ a: String, _ b: String, limit: Int = 3) -> Int {
        let a = Array(a), b = Array(b)
        guard abs(a.count - b.count) <= limit else { return limit + 1 }
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var row = [i] + Array(repeating: 0, count: b.count)
            var best = row[0]
            for j in 1...b.count {
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                best = min(best, row[j])
            }
            if best > limit { return limit + 1 }
            previous = row
        }
        return previous[b.count]
    }
}
