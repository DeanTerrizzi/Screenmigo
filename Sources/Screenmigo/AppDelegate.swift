import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        setUpStatusItem()
        model.onAttentionNeeded = { [weak self] in self?.showMainWindow() }
        model.start()
        model.$sessions
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshStatusMenu() }
            .store(in: &cancellables)
        showMainWindow()
        WindowSnapshot.scheduleIfRequested { [weak self] in self?.window }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false // keep serving screens from the menu bar
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }

    @objc func showMainWindow() {
        if window == nil {
            let root = MainView()
                .environmentObject(model)
                .environmentObject(model.settings)
                .environmentObject(model.adb)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 820),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "Screenmigo"
            window.contentView = NSHostingView(rootView: root)
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 560, height: 480)
            window.center()
            window.setFrameAutosaveName("ScreenmigoMainWindow")
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Menus

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Screenmigo", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Screenmigo", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Screenmigo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        refreshStatusMenu()
    }

    private func refreshStatusMenu() {
        guard let statusItem = statusItem else { return }
        let count = model.sessions.count
        let image = NSImage(systemSymbolName: count > 0 ? "rectangle.fill.on.rectangle.fill" : "rectangle.on.rectangle",
                            accessibilityDescription: "Screenmigo")
        image?.isTemplate = true
        statusItem.button?.image = image

        let menu = NSMenu()
        let header = NSMenuItem(title: count == 0 ? "No screens connected" : "\(count) screen\(count == 1 ? "" : "s") connected",
                                action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for session in model.sessions {
            let item = NSMenuItem(title: "Disconnect \(session.name)", action: #selector(disconnectFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = session.id
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open Screenmigo", action: #selector(showMainWindow), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Screenmigo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    @objc private func disconnectFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { model.disconnect(id) }
    }
}
