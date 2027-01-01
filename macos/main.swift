import AppKit
import GhosttyKit

final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    var channel: WindowChannel?
    var terminal: TerminalView?
    var window: NSWindow?
    private var finished = false
    private let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        ?? ProcessInfo.processInfo.processName

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu(title: appName)
        let bar = NSMenu()
        bar.addItem(withTitle: appName, action: nil, keyEquivalent: "").submenu = menu
        let aboutItem = menu.addItem(withTitle: "About \(appName)", action: #selector(about), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(withTitle: "Settings", action: #selector(settings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(quit), keyEquivalent: "q").target = self
        NSApp.mainMenu = bar
        // AppKit supplies an info.circle symbol when installing the app menu.
        aboutItem.image = nil
        NSApp.activate(ignoringOtherApps: true)
        #if MINECODE_SMOKE
        DispatchQueue.main.async { runSmoke(self) }
        #else
        DispatchQueue.main.async { self.chooseTarget() }
        #endif
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action != #selector(settings) || channel?.connected == true
    }

    @objc func about() {
        let info = Bundle.main.infoDictionary ?? [:]
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: appName,
            .applicationVersion: info["CFBundleShortVersionString"] ?? "",
            .version: String((info["MinecodeRevision"] as? String ?? "").prefix(10))
        ])
    }

    @objc func settings() { channel?.openSettings() }
    @objc func quit() { NSApp.terminate(nil) }

    private func chooseTarget() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.begin { reply in
            guard reply == .OK, let url = picker.url else { self.finish(); return }
            do { try self.launch(url) }
            catch {
                NSAlert(error: error).runModal()
                self.finish()
            }
        }
    }

    func launch(_ url: URL) throws {
        let channel = try WindowChannel()
        self.channel = channel
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        self.window = window
        window.isReleasedWhenClosed = false
        window.title = url.lastPathComponent + " — " + appName
        // Keep the accessible window name and native controls. Let the
        // workbench paint all the way through the draggable area.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = TerminalView.windowColor(TerminalView.defaultBackground)
        window.contentMinSize = NSSize(width: 360, height: 200)
        window.delegate = self
        window.acceptsMouseMovedEvents = true
        let view = TerminalView(frame: window.contentView!.bounds)
        terminal = view
        view.onExit = { [weak self] in self?.finish() }
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        let controls = TitlebarControls(channel: channel)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = controls
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)
        view.titlebarControls = controls
        window.center()
        try view.start(url, channel: channel)
        channel.disconnected = { [weak controls] in controls?.disconnect() }
        channel.receive = { [weak view, weak controls] update in
            controls?.update(update)
            if let family = update.family, let size = update.size, let background = update.background {
                view?.setAppearance(family: family, size: size, background: background)
            }
        }
        window.makeFirstResponder(view)
        window.makeKeyAndOrderFront(nil)
        view.resizeSurface()
    }

    func windowDidBecomeKey(_ notification: Notification) { terminal?.focus(true) }
    func windowDidResignKey(_ notification: Notification) { terminal?.focus(false) }
    func windowDidChangeScreen(_ notification: Notification) { terminal?.resizeSurface() }
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        // Let AppKit choose the exact bounds for zoom and window tiling.
        guard sender.inLiveResize else { return frameSize }
        return terminal?.gridSize(for: frameSize) ?? frameSize
    }
    func applicationDidBecomeActive(_ notification: Notification) { terminal?.activate(true) }
    func applicationDidResignActive(_ notification: Notification) { terminal?.activate(false) }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        quit()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !finished, let channel else { return .terminateNow }
        // Return to the event loop so the workbench can show a save dialog.
        // Only the child-exit callback completes termination.
        window?.makeKeyAndOrderFront(nil)
        channel.quit()
        return .terminateCancel
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminal?.stop()
        channel?.stop()
    }
}

@MainActor
@_cdecl("minecode_app_main")
public func minecodeAppMain() {
    let app = NSApplication.shared
    let delegate = Application()
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
