// One MenuBarExtra per way of labelling it.
import AppKit
import SwiftUI

let mode = Bundle.main.object(forInfoDictionaryKey: "ProbeMode") as! String
let name = "Probe App"
let symbol = "door.left.hand.open"

struct Titled: App {
    var body: some Scene {
        MenuBarExtra(name, systemImage: symbol) { Text("x") }.menuBarExtraStyle(.window)
    }
}
struct Custom: App {
    var body: some Scene {
        MenuBarExtra { Text("x") } label: {
            switch mode {
            case "label": Label(name, systemImage: symbol)
            case "label-modifier": Label(name, systemImage: symbol).accessibilityLabel(name)
            case "image-modifier": Image(systemName: symbol).accessibilityLabel(name)
            default: Image(nsImage: NSImage(systemSymbolName: symbol, accessibilityDescription: name)!)
            }
        }.menuBarExtraStyle(.window)
    }
}

@main enum Main {
    static func main() {
        if mode == "title-init" { Titled.main() } else { Custom.main() }
    }
}
