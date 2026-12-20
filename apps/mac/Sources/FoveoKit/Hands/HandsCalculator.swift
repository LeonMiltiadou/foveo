import AppKit
import ApplicationServices

/// Calculator's keypad is not a text editor. Address only the system app's
/// own arithmetic buttons, never a process-wide substitute keyboard target.
struct HandsCalculator {
    typealias Bound = HandsMacExecutor.Bound

    static func input(_ step: JSONObject, in bound: Bound) -> String? {
        guard step["target"] == nil, bound.bundle == "com.apple.calculator" else { return nil }
        if step.string("do") == "type" {
            // Accept printed arithmetic without turning separated digits
            // into a different number or interpreting a newline as Equals.
            let text = step.string("text")
            guard text.range(of: #"[0-9.] +[0-9.]"#, options: .regularExpression) == nil else { return "" }
            return text.replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "×", with: "*")
                .replacingOccurrences(of: "÷", with: "/")
                .replacingOccurrences(of: "−", with: "-")
        }
        guard step.string("do") == "key" else { return nil }
        let key = step.string("key")
        if key == "Enter" { return "=" }
        return key.utf8.count == 1 && "0123456789+-*/.=".contains(key) ? key : nil
    }

    // Stable identifiers from the system keypad, independent of spoken labels.
    private static let symbols: [String: Character] = [
        "Zero": "0", "One": "1", "Two": "2", "Three": "3", "Four": "4",
        "Five": "5", "Six": "6", "Seven": "7", "Eight": "8", "Nine": "9",
        "Add": "+", "Subtract": "-", "Multiply": "*", "Divide": "/", "Equals": "=", "Decimal": ".",
    ]

    let display: [String]
    private let buttons: [Character: [HandsNode]]

    var hasDigits: Bool { "0123456789".allSatisfy { buttons[$0]?.count == 1 } }

    static func read(_ bound: Bound) -> HandsCalculator? {
        var display = [String]()
        var buttons = [Character: [HandsNode]]()
        let partial = HandsAX.walk(bound.window, budget: 0.5, strict: true) { node, _, _ in
            guard !node.secure else { return false }
            if node.axRole == "AXButton" {
                if let symbol = symbols[node.identifier] { buttons[symbol, default: []].append(node) }
                return false
            }
            if node.axRole == "AXStaticText", let value = node.valueText, value.contains(where: \.isNumber) {
                display.append(HandsText.normalized(value))
            }
            return true
        }
        guard !partial, !display.isEmpty else { return nil }
        return HandsCalculator(display: display, buttons: buttons)
    }

    func button(_ symbol: Character, in bound: Bound) -> HandsNode? {
        guard let choices = buttons[symbol], choices.count == 1, let button = choices.first,
              button.enabled, let frame = button.frame, !frame.isEmpty,
              HandsAX.pid(button.element) == bound.pid, HandsAX.belongs(button.element, to: bound.window),
              HandsAX.attribute(button.element, kAXEnabledAttribute) as? Bool == true,
              !HandsRules.words(button.said).contains(where: HandsRules.submitWords.contains) else { return nil }
        return button
    }
}
