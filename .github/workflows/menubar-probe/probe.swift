// Minimal menu bar items. Each logs when its menu or window really opens.
import AppKit
import SwiftUI

let mode = Bundle.main.object(forInfoDictionaryKey: "ProbeMode") as! String
func log(_ text: String) {
    let url = URL(fileURLWithPath: "/tmp/probe-\(mode).log")
    let line = "\(ISO8601DateFormatter.string(from: Date(), timeZone: .gmt, formatOptions: [.withInternetDateTime, .withFractionalSeconds])) \(text)\n"
    if let handle = try? FileHandle(forWritingTo: url) { handle.seekToEndOfFile(); handle.write(line.data(using: .utf8)!) }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

struct Content: View {
    var body: some View {
        Button("Probe settings") { log("BUTTON") }
            .accessibilityIdentifier("settings").padding(40)
            .onAppear { log("APPEAR") }
    }
}
struct WindowApp: App {
    var body: some Scene {
        MenuBarExtra("Probe \(mode)", systemImage: "star") { Content() }.menuBarExtraStyle(.window)
    }
}
struct MenuApp: App {
    var body: some Scene {
        MenuBarExtra("Probe \(mode)", systemImage: "star") { Button("Probe settings") { log("BUTTON") } }.menuBarExtraStyle(.menu)
    }
}

final class Delegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var item: NSStatusItem!
    var panel: NSPanel?
    func applicationDidFinishLaunching(_ note: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button!.image = NSImage(systemSymbolName: "star", accessibilityDescription: "Probe \(mode)")
        item.button!.setAccessibilityLabel("Probe \(mode)")
        if mode == "appkit-menu" {
            let menu = NSMenu()
            menu.addItem(withTitle: "Probe settings", action: nil, keyEquivalent: "")
            menu.delegate = self
            item.menu = menu
        } else if mode == "appkit-action" {
            item.button!.target = self
            item.button!.action = #selector(act)
        } else {
            #if SDK27
            if #available(macOS 27, *) { item.expandedInterfaceDelegate = self }
            #endif
        }
        log("READY")
    }
    func menuWillOpen(_ menu: NSMenu) { log("OPENED menu") }
    @objc func act() { log("OPENED action \(NSApp.currentEvent.map { "\($0.type.rawValue)" } ?? "no event")"); show() }
    func show() {
        let panel = NSPanel(contentRect: NSRect(x: 400, y: 400, width: 200, height: 100), styleMask: [.nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: Content())
        panel.level = .popUpMenu
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
    }
}
#if SDK27
@available(macOS 27, *)
extension Delegate: NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) { log("OPENED session"); show() }
    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) { log("ENDED session"); panel?.close() }
}
#endif

@main enum Main {
    static func main() {
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil) { log("KEY \(type(of: $0.object!))") }
        let tracking = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { _ in log("TRACKING menu") }
        withExtendedLifetime((observer, tracking)) {
            switch mode {
            case "swiftui-window": WindowApp.main()
            case "swiftui-menu": MenuApp.main()
            default:
                let delegate = Delegate()
                NSApplication.shared.delegate = delegate
                NSApplication.shared.setActivationPolicy(.accessory)
                withExtendedLifetime(delegate) { NSApplication.shared.run() }
            }
        }
    }
}
