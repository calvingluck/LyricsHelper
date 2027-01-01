import Cocoa

/// The windows you work in (Song Map, Mashup Finder, Timing Check Results, Suggested Lyric Fixes, Needs Better
/// Lyrics). While any is open, hidden or minimized included, the app is in Command-Tab and the
/// Dock; when the last one closes it is menu-bar only again. The floating lyrics window doesn't
/// count: it stays up all the time.
@MainActor
enum WorkWindows {
    private static var open: Set<NSWindow> = []
    private static var observer: NSObjectProtocol?

    static func show(_ w: NSWindow) {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let w = note.object as? NSWindow, open.remove(w) != nil, open.isEmpty else { return }
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
        open.insert(w)
        if NSApp.mainMenu == nil { NSApp.mainMenu = menu() }    // a regular app needs a menu bar
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Quit has no Command-Q: that would also end the menu-bar lyrics when only the window was meant.
    private static func menu() -> NSMenu {
        let app = NSMenu()
        app.addItem(withTitle: "Hide Lyrics Helper", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Lyrics Helper", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let main = NSMenu()
        for m in [app, window] {
            let item = NSMenuItem()
            item.submenu = m
            main.addItem(item)
        }
        return main
    }
}
