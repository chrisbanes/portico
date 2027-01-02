// drive <pid> info | press | hit-press | mouse | keyboard | state
import AppKit
import ApplicationServices

let pid = pid_t(CommandLine.arguments[1])!
let verb = CommandLine.arguments[2]
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 5)

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success ? value : nil
}
func describe(_ e: AXUIElement) -> String {
    var owner: pid_t = 0; AXUIElementGetPid(e, &owner)
    var names: CFArray?; let code = AXUIElementCopyActionNames(e, &names)
    let texts = ["AXRole", "AXSubrole", "AXIdentifier", "AXTitle", "AXDescription", "AXValue", "AXEnabled"].map { "\($0)=\(attr(e, $0).map { "\($0)" } ?? "-")" }
    return "owner=\(NSRunningApplication(processIdentifier: owner)?.localizedName ?? "?") \(texts.joined(separator: " ")) frame=\(frame(e)) actions=\(names as? [String] ?? []) (\(code.rawValue))"
}
func frame(_ e: AXUIElement) -> CGRect {
    var p = CGPoint.zero, s = CGSize.zero
    if let v = attr(e, "AXPosition") { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = attr(e, "AXSize") { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    return CGRect(origin: p, size: s)
}
func extra() -> AXUIElement {
    for _ in 0..<15 {
        if let bar = attr(app, "AXExtrasMenuBar"), let first = (attr(bar as! AXUIElement, "AXChildren") as? [AXUIElement])?.first { return first }
        sleep(1)
    }
    print("no extras menu bar item"); exit(1)
}
func walk(_ e: AXUIElement, _ depth: Int = 0) -> Bool {
    if depth > 15 { return false }
    if attr(e, "AXIdentifier") as? String == "settings" || attr(e, "AXTitle") as? String == "Probe settings" { return true }
    return ((attr(e, "AXChildren") as? [AXUIElement]) ?? []).contains { walk($0, depth + 1) }
}
func post(_ type: CGEventType, _ at: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: .left)!.post(tap: .cghidEventTap)
    usleep(120_000)
}
func key(_ code: CGKeyCode, _ flags: CGEventFlags) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        e.flags = flags; e.post(tap: .cghidEventTap); usleep(80_000)
    }
}
func hit() -> AXUIElement? {
    let f = frame(extra()); var e: AXUIElement?
    let code = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(f.midX), Float(f.midY), &e)
    print("hit-test code \(code.rawValue)")
    return e
}

switch verb {
case "info":
    print("trusted=\(AXIsProcessTrusted())"); print("item: \(describe(extra()))")
    if let e = hit() { print("at its centre: \(describe(e))") }
case "press": print("AXPress code \(AXUIElementPerformAction(extra(), "AXPress" as CFString).rawValue)")
case "hit-press": if let e = hit() { print("AXPress on hit code \(AXUIElementPerformAction(e, "AXPress" as CFString).rawValue)") }
case "hover":
    let f = frame(extra()); post(.mouseMoved, CGPoint(x: f.midX, y: f.midY))
case "mouse":
    let f = frame(extra()), c = CGPoint(x: f.midX, y: f.midY)
    post(.mouseMoved, c); post(.leftMouseDown, c); post(.leftMouseUp, c); print("clicked \(c)")
case "keyboard":
    _ = extra(); key(100, [.maskControl, .maskSecondaryFn]); sleep(1)
    var f: CFTypeRef?
    AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), "AXFocusedUIElement" as CFString, &f)
    print("focused: \(f.map { describe($0 as! AXUIElement) } ?? "-")")
    key(36, [])
case "state":
    let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]])
        .filter { $0["kCGWindowOwnerPID"] as? pid_t == pid }
        .map { "layer \($0["kCGWindowLayer"]!) \(($0["kCGWindowBounds"] as! [String: Any]).map { "\($0)=\($1)" }.sorted().joined(separator: ","))" }
    print("windows on screen: \(windows)")
    print("AX windows: \(((attr(app, "AXWindows") as? [AXUIElement]) ?? []).count) AX settings element: \(walk(app))")
default: exit(64)
}
