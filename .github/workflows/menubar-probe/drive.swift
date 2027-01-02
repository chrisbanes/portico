// drive <pid>: every attribute of the status item, and any element that names the door symbol.
import ApplicationServices
import Foundation

let app = AXUIElementCreateApplication(pid_t(CommandLine.arguments[1])!)
AXUIElementSetMessagingTimeout(app, 5)
func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success ? value : nil
}
func dump(_ e: AXUIElement) -> String {
    var names: CFArray?; AXUIElementCopyAttributeNames(e, &names)
    return (names as? [String] ?? []).compactMap { name in
        guard !["AXParent", "AXChildren", "AXTopLevelUIElement", "AXWindow"].contains(name), let value = attr(e, name) else { return nil }
        return "  \(name)=\("\(value)".replacingOccurrences(of: "\n", with: " "))"
    }.joined(separator: "\n")
}
func search(_ e: AXUIElement, _ depth: Int = 0) {
    if depth > 15 { return }
    let texts = ["AXTitle", "AXDescription", "AXValue", "AXHelp"].compactMap { attr(e, $0) as? String }
    if texts.contains(where: { $0.localizedCaseInsensitiveContains("door") }) {
        print("door text: role=\(attr(e, "AXRole") ?? "-" as AnyObject) id=\(attr(e, "AXIdentifier") ?? "-" as AnyObject) \(texts)")
    }
    for child in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] { search(child, depth + 1) }
}
print("trusted=\(AXIsProcessTrusted())")
if let bar = attr(app, "AXExtrasMenuBar"), let item = (attr(bar as! AXUIElement, "AXChildren") as? [AXUIElement])?.first {
    print("status item:\n\(dump(item))")
} else { print("no status item") }
let windows = (attr(app, "AXWindows") as? [AXUIElement]) ?? []
print("windows=\(windows.count)")
windows.forEach { search($0) }
