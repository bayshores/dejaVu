import AppKit

// dejaVu has no Dock icon and no windows. It lives in the menu bar only.
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
