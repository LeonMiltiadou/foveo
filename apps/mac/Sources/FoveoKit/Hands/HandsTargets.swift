import ApplicationServices
import Foundation

/// How a step's target, a check and a look's find read the controls of a window (the schema's Match), and
/// what a step that found nothing was near.
enum HandsTargets {
    /// Roles a target may name that cover more than one of Foveo's roles.
    static let aliases: [String: Set<String>] = [
        "textbox": ["textbox", "searchbox"], "searchbox": ["searchbox", "textbox"], "switch": ["switch", "checkbox"],
        "checkbox": ["checkbox", "switch"], "popup": ["combobox"], "select": ["combobox"],
    ]

    static func roles(_ role: String) -> Set<String> { aliases[role] ?? [role] }

    /// An exact match is taken over a partial one when a target resolves.
    enum Grade { case exact, partial }

    /// A {role, name}, {role, value} or {text} target as a test of one control. Nil for a target that can match
    /// nothing (an empty name or text, a ref).
    static func grader(_ target: JSONObject) -> ((HandsNode) -> Grade?)? {
        let mode = HandsText.Mode(target["match"])
        // A regular expression that does not compile, or could run away, matches nothing and proves nothing.
        if mode == .regex, HandsText.regex(target.string("name") + target.string("value") + target.string("text")) == nil { return nil }
        if let role = target["role"] as? String {
            let roles = roles(role)
            if let value = target["value"] as? String {
                let want = HandsText.normalize(value)
                return { node in
                    guard roles.contains(node.role), !node.secure, let have = node.valueText,
                          HandsText.matches(have, value, mode: mode) else { return nil }
                    // The mode decides what matches; an equal value then ranks first.
                    return HandsText.normalize(have) == want ? .exact : .partial
                }
            }
            let name = target.string("name")
            let want = HandsText.normalize(name)
            guard !want.isEmpty else { return nil }
            return { node in
                guard roles.contains(node.role), HandsText.normalize(node.name) == want && (mode == .contains || mode == .exact)
                        || HandsText.matches(node.name, name, mode: mode, either: true) else { return nil }
                return HandsText.normalize(node.name) == want ? .exact : .partial
            }
        }
        let text = target.string("text")
        guard !HandsText.normalize(text).isEmpty else { return nil }
        return { node in
            HandsText.matches(node.name, text, mode: mode) || HandsText.matches(node.valueText ?? "", text, mode: mode) ? .exact : nil
        }
    }

    /// For a regex target: whether a control the grader passed over is not proven unwanted. Only a search that
    /// read all its text and found nothing proves that; one that could not tell (text too long, out of time), or
    /// that found a match this time, keeps a check from calling the target gone. Nil for other modes, where
    /// every comparison decides.
    static func undecided(_ target: JSONObject) -> ((HandsNode) -> Bool)? {
        guard HandsText.Mode(target["match"]) == .regex else { return nil }
        let open = { (have: String?, want: String) in have.map { HandsText.regexSearch($0, want) != false } ?? false }
        if let role = target["role"] as? String {
            let roles = roles(role)
            if let value = target["value"] as? String {
                return { node in roles.contains(node.role) && !node.secure && open(node.valueText, value) }
            }
            let name = target.string("name")
            return { node in roles.contains(node.role) && open(node.name, name) }
        }
        let text = target.string("text")
        return { node in open(node.name, text) || open(node.valueText, text) }
    }

    /// What a name, value or text target asked for, as a step that found nothing reports it.
    static func wanted(_ target: JSONObject) -> JSONObject? {
        guard target["ref"] == nil else { return nil }
        var out = JSONObject()
        if let role = target["role"] as? String { out["role"] = String(role.prefix(64)) }
        for key in ["name", "value", "text"] { if let text = target[key] as? String { out[key] = String(text.prefix(200)) } }
        return out.isEmpty ? nil : out
    }

    /// Only break ties between suggestions. Numbered neighbours never make a target resolve.
    static func neighbourGap(_ wanted: String, _ name: String) -> Int {
        func parts(_ raw: String) -> (Substring, Int, Substring)? {
            let text = HandsText.normalize(raw)
            guard let start = text.firstIndex(where: \.isNumber) else { return nil }
            let digits = text[start...].prefix(while: \.isNumber)
            guard let number = Int(digits) else { return nil }
            return (text[..<start], number, text[digits.endIndex...])
        }
        guard let a = parts(wanted), let b = parts(name), a.0 == b.0, a.2 == b.2 else { return .max }
        return abs(a.1 - b.1)
    }

    /// How close a control is to what a step wanted; lower is closer, nil is not near at all. Items of an open
    /// menu or sheet (`onTop`) come first. Then, in order: the wanted name under another role, a name inside the
    /// wanted one or around it, one a typo or two away (edit distance 2 at most), and the same role under another name.
    static func nearRank(wantRole: String?, want: String, role: String, name: String, onTop: Bool) -> Int? {
        let w = HandsText.normalize(want), h = HandsText.normalize(name)
        guard !w.isEmpty, !h.isEmpty else { return nil }
        let sameRole = wantRole.map { roles($0).contains(role) } ?? false
        let tier: Int
        if h == w {
            guard wantRole != nil, !sameRole else { return nil }
            tier = 0
        } else if h.contains(w) || (h.count >= 2 && w.contains(h)) {
            tier = 1
        } else if HandsText.distance(h, w, limit: 2) <= 2 {
            tier = 2
        } else if sameRole {
            tier = 3
        } else {
            return nil
        }
        return (onTop ? 0 : 10) + tier
    }
}

/// The rules that keep a compact look to what an agent can use: an unnamed control that says nothing is left
/// out, and runs of identical lines fold into one.
enum HandsLookNoise {
    /// Editable controls stay even when empty and unnamed: they are where text goes. Rows stay for the shape of
    /// a table, and fold into one line when they repeat.
    static let kept: Set<String> = ["textbox", "searchbox", "combobox", "row"]

    /// Whether a compact look leaves a control out: an interactive control with no name, no value, no focus and no
    /// checked state, and nothing named under it. An unnamed color well always (and anything unnamed in a sidebar,
    /// which there is only a color tag).
    static func dropped(role: String, name: String, value: String?, focused: Bool, checked: Bool?, secure: Bool,
                        namedBelow: Bool, inSidebar: Bool) -> Bool {
        guard HandsAX.interactive.contains(role), name.isEmpty, !focused, !secure else { return false }
        if role == "colorwell" || inSidebar { return !namedBelow || role == "colorwell" }
        if kept.contains(role) { return false }
        return (value ?? "").isEmpty && checked == nil && !namedBelow
    }

    private static let refPattern = try! NSRegularExpression(pattern: #" \[g\d+:(?:f\d+:)?e\d+\]"#)

    /// Runs of 3 or more consecutive lines that differ only in their ref (each at the same indent) fold into one:
    /// `row ×23 (unnamed) [first ref]`.
    static func collapseRuns(_ lines: [String]) -> [String] {
        func split(_ line: String) -> (text: String, ref: String) {
            let range = NSRange(line.startIndex..., in: line)
            guard let found = refPattern.firstMatch(in: line, range: range), let span = Range(found.range, in: line) else { return (line, "") }
            var text = line
            text.removeSubrange(span)
            return (text, String(line[span]))
        }
        var out = [String]()
        var index = 0
        while index < lines.count {
            let (text, ref) = split(lines[index])
            var end = index + 1
            while end < lines.count, !ref.isEmpty, split(lines[end]).text == text { end += 1 }
            let count = end - index
            let namedItem = text.trimmingCharacters(in: .whitespaces)
            if count >= 3, !namedItem.hasPrefix("row \""), !namedItem.hasPrefix("cell \"") {
                let unnamed = !text.contains("\"") ? " (unnamed)" : ""
                // The words stay where they were, the count after the name: `row ×23 (unnamed) [g4:e9]`.
                let core = text.replacingOccurrences(of: #"^(\s*\S+(?: "[^"]*")?)"#, with: "$1 ×\(count)\(unnamed)", options: .regularExpression)
                out.append(core + ref)
            } else {
                out.append(contentsOf: lines[index..<end])
            }
            index = end
        }
        return out
    }
}
