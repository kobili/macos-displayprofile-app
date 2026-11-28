import AppKit
import SwiftUI

@main
final class MyApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = DisplayStore()
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var menuDisplayID: UUID?

    // Run as a menu bar accessory with no Dock icon.
    static func main() {
        let app = NSApplication.shared
        let delegate = MyApp()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "display", accessibilityDescription: "Display Tool")
        item.button?.toolTip = "Display Tool"
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    // Keep Settings up to date after a display connection or mode change.
    func applicationDidChangeScreenParameters(_ notification: Notification) {
        store.refreshDisplays()
    }

    // Restore the saved modes while the app can still report any failures.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let failures = store.restoreDefaultModes()
        guard !failures.isEmpty else { return .terminateNow }

        let alert = NSAlert()
        alert.messageText = "Couldn’t restore all default display modes"
        alert.informativeText = failures.joined(separator: "\n")
        alert.addButton(withTitle: "Cancel Quit")
        alert.addButton(withTitle: "Quit Anyway")
        sender.activate()
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        store.refreshDisplays()

        // macOS replicates the status item across menu bars. The opening pointer
        // identifies the replica even when the status button's window is elsewhere.
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) }
            ?? statusItem?.button?.window?.screen
        let display = store.displays.first { $0.hardwareID == screen?.displayHardwareID }
        menuDisplayID = display?.id

        menu.removeAllItems()
        if let display {
            menu.addItem(NSMenuItem(title: display.name, action: nil, keyEquivalent: ""))
            let profiles = store.profiles(for: display.id)
            if profiles.isEmpty {
                menu.addItem(NSMenuItem(title: "No profiles for this display", action: nil, keyEquivalent: ""))
            }
            for profile in profiles {
                let available = display.modes.contains(profile.mode)
                let title = available ? profile.name : "\(profile.name) (Unavailable)"
                let item = NSMenuItem(title: title, action: available ? #selector(applyProfile(_:)) : nil, keyEquivalent: "")
                item.target = self
                // Resolve the profile by ID when selected, even if names are shared.
                item.representedObject = profile.id
                item.toolTip = profile.mode.summary
                item.state = profile.mode == display.currentMode ? .on : .off
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let quit = NSMenuItem(title: "Quit Display Tool", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    @objc private func applyProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let profile = store.profiles.first(where: { $0.id == id })
        else { return }
        do {
            try store.apply(profile)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t apply “\(profile.name)”"
            alert.informativeText = error.localizedDescription
            NSApp.activate()
            alert.runModal()
        }
    }

    // Reuse one Settings window and select the display that opened the menu.
    @objc private func showSettings() {
        store.refreshDisplays()
        if let menuDisplayID, store.displays.contains(where: { $0.id == menuDisplayID }) {
            store.selectedDisplayID = menuDisplayID
        }
        let window: NSWindow
        if let settingsWindow {
            window = settingsWindow
        } else {
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = "Display Tool Settings"
            window.contentMinSize = NSSize(width: 740, height: 510)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ContentView(store: store))
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
