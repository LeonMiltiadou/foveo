import AppKit
import ApplicationServices

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// One accessibility element as Hands sees it: read in a single batched call, never written into.
struct HandsNode {
    let element: AXUIElement
    let axRole: String
    let subrole: String
    let role: String
    let name: String
    let value: Any?
    let enabled: Bool
    let focused: Bool
    let frame: CGRect?
    let identifier: String
    let children: [AXUIElement]
    let titleElement: AXUIElement?

    var secure: Bool { subrole == "AXSecureTextField" || axRole == "AXSecureTextField" }

    var valueText: String? {
        guard !secure else { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber, !HandsValidator.isBool(number) { return number.stringValue }
        return nil
    }

    /// 0 or 1 for checkboxes, switches and radio buttons.
    var checked: Bool? {
        guard ["checkbox", "switch", "radio"].contains(role), let number = value as? NSNumber else { return nil }
        return number.intValue != 0
    }

    var fingerprint: String { [axRole, subrole, identifier, String(name.prefix(80))].joined(separator: "|") }
}

/// Reads the accessibility tree with short messaging timeouts and a wall budget, so a slow or hung app
/// can never hold a plan or a look: past the budget the outline is marked partial.
enum HandsAX {
    static let timeout: Float = 0.25
    static let wakeTimeout: Float = 0.6

    static let interactive: Set<String> = [
        "button", "link", "textbox", "searchbox", "checkbox", "switch", "radio", "combobox", "slider", "tab",
        "menuitem", "spinbutton", "row", "cell", "disclosure", "colorwell",
    ]
    static let context: Set<String> = ["window", "dialog", "toolbar", "tablist", "group", "list", "table", "tree", "heading", "menu", "document"]

    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        kAXPlaceholderValueAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute,
        kAXSizeAttribute, kAXIdentifierAttribute, "AXVisibleChildren", kAXChildrenAttribute, kAXTitleUIElementAttribute,
    ] as [CFString]

    /// Maps an AX role to the short role names agents use on every surface.
    static func role(_ axRole: String, _ subrole: String) -> String {
        switch axRole {
        case "AXButton", "AXMenuButton": return subrole == "AXTabButton" ? "tab" : "button"
        case "AXPopUpButton", "AXComboBox": return "combobox"
        case "AXCheckBox": return subrole == "AXSwitch" || subrole == "AXToggle" ? "switch" : "checkbox"
        case "AXRadioButton": return subrole == "AXTabButton" ? "tab" : "radio"
        case "AXTextField": return subrole == "AXSearchField" ? "searchbox" : "textbox"
        case "AXSecureTextField": return "textbox"
        case "AXTextArea": return "textbox"
        case "AXLink": return "link"
        case "AXSlider": return "slider"
        case "AXIncrementor": return "spinbutton"
        case "AXMenuItem", "AXMenuBarItem": return "menuitem"
        case "AXMenu": return "menu"
        case "AXRow": return "row"
        case "AXCell": return "cell"
        case "AXDisclosureTriangle": return "disclosure"
        case "AXColorWell": return "colorwell"
        case "AXSheet": return "dialog"
        case "AXWindow": return subrole == "AXDialog" || subrole == "AXSystemDialog" ? "dialog" : "window"
        case "AXToolbar": return "toolbar"
        case "AXTabGroup": return "tablist"
        case "AXGroup", "AXSplitGroup", "AXRadioGroup": return "group"
        case "AXList": return "list"
        case "AXTable": return "table"
        case "AXOutline": return "tree"
        case "AXHeading": return "heading"
        case "AXWebArea": return "document"
        case "AXStaticText": return "text"
        case "AXImage": return "img"
        default: return ""
        }
    }

    static func setTimeout(_ element: AXUIElement, _ seconds: Float = timeout) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> Any? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? { attribute(element, name) as? String }

    /// Gone from the app (closed window, removed control) rather than merely slow.
    static func isGone(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .invalidUIElement
    }

    static func windowID(_ element: AXUIElement) -> CGWindowID? {
        var id = CGWindowID(0)
        return _AXUIElementGetWindow(element, &id) == .success && id != 0 ? id : nil
    }

    static func pid(_ element: AXUIElement) -> pid_t? {
        var pid = pid_t(0)
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    static func point(_ value: Any?) -> CGPoint? {
        guard let value, CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    static func size(_ value: Any?) -> CGSize? {
        guard let value, CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }

    private static func isError(_ value: Any?) -> Bool {
        guard let value, CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return false }
        return AXValueGetType(value as! AXValue) == .axError
    }

    /// Every attribute Hands needs from one element, in one round trip.
    static func node(_ element: AXUIElement) -> HandsNode? {
        var values: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values)
        guard result == .success, let array = values as? [Any], array.count == attributes.count else { return nil }
        func at(_ index: Int) -> Any? { isError(array[index]) ? nil : array[index] }
        guard let axRole = at(0) as? String else { return nil }
        let subrole = at(1) as? String ?? ""
        let visible = at(11) as? [AXUIElement]
        let children = (visible?.isEmpty == false ? visible : nil) ?? at(12) as? [AXUIElement] ?? []
        var name = (at(2) as? String) ?? ""
        if name.isEmpty { name = at(3) as? String ?? "" }
        let titleElement = at(13).flatMap { CFGetTypeID($0 as CFTypeRef) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        if name.isEmpty, let titleElement { name = string(titleElement, kAXValueAttribute) ?? string(titleElement, kAXTitleAttribute) ?? "" }
        if name.isEmpty, axRole == "AXStaticText" { name = at(4) as? String ?? "" }
        if name.isEmpty, ["AXTextField", "AXTextArea", "AXComboBox"].contains(axRole) { name = at(5) as? String ?? "" }
        let frame: CGRect? = {
            guard let origin = point(at(8)), let size = size(at(9)) else { return nil }
            return CGRect(origin: origin, size: size)
        }()
        let secure = subrole == "AXSecureTextField" || axRole == "AXSecureTextField"
        return HandsNode(
            element: element, axRole: axRole, subrole: subrole, role: role(axRole, subrole),
            name: clean(name), value: secure ? nil : at(4), enabled: (at(6) as? Bool) ?? true,
            focused: (at(7) as? Bool) ?? false, frame: frame, identifier: at(10) as? String ?? "",
            children: children, titleElement: titleElement)
    }

    static func clean(_ text: String, _ limit: Int = 200) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return collapsed.count > limit ? String(collapsed.prefix(limit - 1)) + "…" : collapsed
    }

    /// Depth-first over the window, visible children first. `visit` returns false to skip a subtree.
    /// Returns true when the walk ran out of time or nodes (the result is partial).
    @discardableResult
    static func walk(_ root: AXUIElement, budget: TimeInterval = 0.25, maxNodes: Int = 4000,
                     visit: (HandsNode, _ depth: Int, _ parents: [HandsNode]) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(budget)
        var stack: [(AXUIElement, Int, [HandsNode])] = [(root, 0, [])]
        var count = 0
        while let (element, depth, parents) = stack.popLast() {
            if Date() > deadline || count >= maxNodes { return true }
            count += 1
            guard let node = node(element) else { continue }
            guard visit(node, depth, parents), depth < 60 else { continue }
            let chain = parents + [node]
            for child in node.children.reversed() { stack.append((child, depth + 1, chain)) }
        }
        return false
    }
}

/// Generation-stamped refs (`g4:e12`) for the Mac executor. Each element keeps one number for as long
/// as the app keeps it alive, with its fingerprint recorded per look generation. A ref from the current
/// generation resolves directly; an older one gets one identity re-check, never a nearest-match guess.
final class HandsRefs {
    private static let keep = 4
    private(set) var generation = 0
    private var numbers = [AXElementKey: Int]()
    private var elements = [Int: AXUIElement]()
    private var fingerprints = [Int: [Int: String]]()
    private var next = 1

    struct AXElementKey: Hashable {
        let element: AXUIElement
        static func == (a: Self, b: Self) -> Bool { CFEqual(a.element, b.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    @discardableResult
    func nextGeneration() -> Int {
        generation += 1
        fingerprints[generation] = [:]
        for old in fingerprints.keys where old <= generation - Self.keep { fingerprints[old] = nil }
        if elements.count > 20_000 {
            // A long session: forget elements the app has already destroyed.
            for (number, element) in elements where HandsAX.isGone(element) {
                elements[number] = nil
                numbers[AXElementKey(element: element)] = nil
            }
        }
        return generation
    }

    func register(_ node: HandsNode) -> String {
        let key = AXElementKey(element: node.element)
        let number: Int
        if let known = numbers[key] { number = known } else {
            number = next
            next += 1
            numbers[key] = number
            elements[number] = node.element
        }
        if generation == 0 { nextGeneration() }
        fingerprints[generation, default: [:]][number] = node.fingerprint
        return "g\(generation):e\(number)"
    }

    enum Failure: String, Error { case staleRef = "stale_ref", notFound = "not_found", ambiguous = "ambiguous_target" }

    func resolve(_ ref: String) -> Result<HandsNode, Failure> {
        guard let match = ref.wholeMatch(of: #/g(\d+):e(\d+)/#), let gen = Int(match.output.1), let number = Int(match.output.2),
              let element = elements[number] else { return .failure(.staleRef) }
        guard let node = HandsAX.node(element) else { return .failure(.staleRef) }
        if gen == generation { return .success(node) }
        guard let seen = fingerprints[gen]?[number], seen == node.fingerprint else { return .failure(.staleRef) }
        return .success(node)
    }
}

/// Mac windows Hands may drive, and the window a target names.
enum HandsWindows {
    /// Chromium browsers: their tabs belong to Foveo for Chrome, and walking their web content would wake
    /// the browser's whole accessibility engine.
    static let browsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]

    struct Info {
        let id: CGWindowID
        let pid: pid_t
        let app: String
        let title: String
        let bounds: CGRect
        /// False for a window on another Space, or minimized: Foveo brings it forward before acting there.
        var onScreen = true
    }

    /// Normal app windows on every Space: the ones on screen first, front to back, then the rest. Leaves out
    /// tiny or invisible helper windows, and windows elsewhere that have no title or belong to a background app.
    static func list() -> [Info] {
        let onScreen = rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let all = rows(CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID))
        // Without Screen Recording, macOS withholds other apps' window titles: then a window elsewhere is
        // listed untitled rather than silently left out.
        return merge(onScreen: onScreen, all: all, titled: CGPreflightScreenCaptureAccess()) { pid in
            NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
        }
    }

    /// The window list as plain rows, so the merge below can be tested without a screen.
    static func rows(_ raw: CFArray?) -> [[String: Any]] { (raw as? [[String: Any]]) ?? [] }

    static func merge(onScreen: [[String: Any]], all: [[String: Any]], titled: Bool = true, regular: (pid_t) -> Bool) -> [Info] {
        var seen = Set<CGWindowID>()
        var out = [Info]()
        for row in onScreen {
            guard let info = info(row), seen.insert(info.id).inserted else { continue }
            out.append(info)
        }
        for row in all {
            guard var info = info(row), !seen.contains(info.id) else { continue }
            // Elsewhere: only titled windows of apps that show in the Dock, never their hidden helpers (when
            // titles can be read at all).
            guard !info.title.isEmpty || !titled, !info.app.isEmpty, regular(info.pid) else { continue }
            seen.insert(info.id)
            info.onScreen = false
            out.append(info)
        }
        return out
    }

    private static func info(_ entry: [String: Any]) -> Info? {
        guard entry[kCGWindowLayer as String] as? Int == 0,
              let id = entry[kCGWindowNumber as String] as? Int,
              let pid = entry[kCGWindowOwnerPID as String] as? Int,
              (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
        let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
        guard bounds.width > 40, bounds.height > 30 else { return nil }
        return Info(id: CGWindowID(id), pid: pid_t(pid), app: entry[kCGWindowOwnerName as String] as? String ?? "",
                    title: entry[kCGWindowName as String] as? String ?? "", bounds: bounds)
    }

    /// The window under a point on screen, front to back: the first normal window there, or any window of the
    /// login window or a security prompt. Foveo's own pill and brackets never count.
    static func owner(at point: CGPoint) -> (id: CGWindowID, pid: pid_t, layer: Int)? {
        let raw = rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        return owner(at: point, in: raw, me: getpid()) { HandsGuard.systemSecurity.contains(bundleID($0)) }
    }

    static func owner(at point: CGPoint, in rows: [[String: Any]], me: pid_t, security: (pid_t) -> Bool) -> (id: CGWindowID, pid: pid_t, layer: Int)? {
        for entry in rows {
            guard let id = entry[kCGWindowNumber as String] as? Int, let pid = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.contains(point) else { continue }
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            if pid == me, !HandsGuard.isOwnAllowed(CGWindowID(id)) { continue }
            if layer == 0 || security(pid) { return (CGWindowID(id), pid, layer) }
        }
        return nil
    }

    static func bundleID(_ pid: pid_t) -> String { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "" }

    /// The AX window element for a window number, by asking its app.
    static func element(for id: CGWindowID, pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app)
        guard let windows = HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        return windows.first { HandsAX.windowID($0) == id }
    }
}
