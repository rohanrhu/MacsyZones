// Launch MacsyZones first. Run with "swift scripts/tests/late-window.swift"
// and keep the test window focused. Pass --control to skip the delay.
import Cocoa

final class TestWindow: NSWindow {
    var ready = CommandLine.arguments.contains("--control")

    override func accessibilitySubrole() -> NSAccessibility.Subrole? {
        ready ? .standardWindow : .dialog
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = TestWindow(
    contentRect: NSRect(x: 0, y: 0, width: 540, height: 300),
    styleMask: [.titled, .closable, .resizable, .miniaturizable],
    backing: .buffered, defer: false
)
let prompt = "Ready. Drag the title bar with the snap key held."
window.title = window.ready ? prompt : "Keep this window focused for 9 seconds"
window.center()
window.isReleasedWhenClosed = false
let closeObserver = NotificationCenter.default.addObserver(
    forName: NSWindow.willCloseNotification, object: window, queue: .main
) { _ in app.terminate(nil) }

DispatchQueue.main.async {
    app.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
}
// Change the subrole after the last scheduled scan, without switching apps
// or creating another window. No synthetic Accessibility events are sent.
if !window.ready {
    DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
        window.ready = true
        window.title = prompt
    }
}
app.run()
