import AppKit
import ApplicationServices

/// Read only the requested level of the application's own menu bar. Never open
/// a menu to discover it, search other branches, or guess from a shortcut.
enum HandsApplicationMenu {
    typealias Failure = HandsMacExecutor.Failure
    typealias Items = Result<[HandsNode], Failure>

    static func title(_ step: JSONObject) -> String {
        (step["path"] as? [String] ?? []).joined(separator: " › ")
    }

    static func choices(pid: pid_t, path: [String]) -> Items {
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app)
        guard var menu = HandsAX.related(app, kAXMenuBarAttribute) else { return .failure(Failure(code: "not_found")) }
        let deadline = Date().addingTimeInterval(1.5)
        for depth in 0...path.count {
            guard let children = HandsAX.attribute(menu, kAXChildrenAttribute) as? [AXUIElement],
                  children.count <= 256 else { return .failure(Failure(code: "unsupported")) }
            var items = [HandsNode]()
            for child in children {
                guard Date() < deadline else { return .failure(Failure(code: "app_not_responding")) }
                guard HandsAX.pid(child) == pid,
                      let node = HandsAX.node(child) else { return .failure(Failure(code: "target_changed")) }
                guard node.axRole == (depth == 0 ? "AXMenuBarItem" : "AXMenuItem"),
                      let title = HandsAX.string(child, kAXTitleAttribute), !title.isEmpty,
                      depth > 0 || !["Apple", ""].contains(title), node.subrole != "AXAppleMenu",
                      !title.contains("›"), title == HandsAX.clean(title, 80) else { continue }
                guard node.name == title else { continue }
                items.append(node)
            }
            guard depth < path.count else { return .success(items) }
            switch unique(items, label: path[depth]) {
            case .failure(let failure): return .failure(failure)
            case .success(let parent):
                guard parent.children.count == 1, let sub = parent.children.first,
                      HandsAX.string(sub, kAXRoleAttribute) == "AXMenu" else { return .failure(Failure(code: "not_found")) }
                menu = sub
            }
        }
        return .failure(Failure(code: "not_found"))
    }

    private static func unique(_ items: [HandsNode], label: String) -> Result<HandsNode, Failure> {
        let matches = items.filter { $0.name == label }
        guard let item = matches.first else { return .failure(Failure(code: "not_found")) }
        guard matches.count == 1 else { return .failure(Failure(code: "ambiguous_target")) }
        guard item.enabled else { return .failure(Failure(code: "disabled")) }
        return .success(item)
    }

    static func item(pid: pid_t, step: JSONObject) -> Result<HandsNode, Failure> {
        guard let path = step["path"] as? [String], (2...5).contains(path.count), let last = path.last,
              title(step).utf16.count <= 120 else { return .failure(Failure(code: "invalid_input")) }
        return choices(pid: pid, path: Array(path.dropLast())).flatMap { unique($0, label: last) }.flatMap { node in
            if node.childrenFailed { return .failure(Failure(code: "app_not_responding")) }
            guard node.children.isEmpty else { return .failure(Failure(code: "disabled")) }
            var enabledValue: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(node.element, kAXEnabledAttribute as CFString, &enabledValue)
            guard err == .success else {
                return .failure(Failure(code: err == .noValue || err == .attributeUnsupported ? "disabled" : "app_not_responding"))
            }
            guard enabledValue as? Bool == true else { return .failure(Failure(code: "disabled")) }
            return .success(node)
        }
    }
}
