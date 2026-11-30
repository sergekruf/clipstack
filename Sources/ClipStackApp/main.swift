import AppKit
import ClipCore
import ClipSystem

if CommandLine.arguments.contains("--probe-pasteboard") {
    PasteboardProbe.run()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
