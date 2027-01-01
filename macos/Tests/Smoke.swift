import AppKit
import GhosttyKit

/// Exercise the linked surface and the real PTY with a disposable profile.
/// The production binary never bypasses its open panel.
@MainActor
func runSmoke(_ app: Application) {
    let fixture = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MINECODE_SMOKE_TARGET"]!)
    let settings = fixture.deletingLastPathComponent().appendingPathComponent("user-data/User/settings.json")
    var expectedExit = false
    func finish(_ status: Int32) -> Never {
        app.terminal?.stop()
        app.channel?.stop()
        exit(status)
    }
    func fail(_ message: String) -> Never {
        NSLog("FAIL: %@\n%@", message, screen(app))
        finish(1)
    }
    func waitFor(_ label: String, _ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() { NSLog("PASS: %@", label); return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        fail(label)
    }

    do { try app.launch(fixture) } catch { NSLog("Launch: %@", error.localizedDescription); finish(1) }
    let version = String(cString: ghostty_info().version)
    guard version == ProcessInfo.processInfo.environment["MINECODE_SMOKE_GHOSTTY_VERSION"]
    else { fail("expected pinned Ghostty release, got \(version)") }
    let view = app.terminal!
    let surface = view.surface!
    guard let controls = view.titlebarControls else { fail("missing title bar controls") }
    func fitsGrid() -> Bool {
        let size = ghostty_surface_size(surface)
        let pixels = view.convertToBacking(view.bounds)
        let scale = app.window!.backingScaleFactor
        return pixels.width == CGFloat(size.columns) * CGFloat(size.cell_width_px) + 4 * scale &&
            pixels.height == CGFloat(size.rows) * CGFloat(size.cell_height_px) + 8 * scale
    }
    func checkWindowLayout() {
        let window = app.window!
        let size = ghostty_surface_size(surface)
        let gridHeight = CGFloat(size.rows) * CGFloat(size.cell_height_px)
        let available = view.convertToBacking(view.bounds).height
        guard window.titleVisibility == .hidden, window.titlebarAppearsTransparent,
              window.titlebarSeparatorStyle == .none, view.bounds.height == window.frame.height,
              window.standardWindowButton(.closeButton) != nil,
              gridHeight > 0, gridHeight <= available else { fail("full window surface and unobstructed rows") }
        let frame = view.superview!
        var right = view.bounds.maxX
        for button in [controls.settings, controls.panel, controls.sidebar] {
            let rect = button.convert(button.bounds, to: nil)
            guard rect.maxX <= right, rect.minX >= view.bounds.maxX - controls.bounds.width,
                  rect.minY >= window.contentLayoutRect.maxY, rect.maxY <= view.bounds.maxY,
                  frame.hitTest(NSPoint(x: rect.midX, y: rect.midY)) === button
            else { fail("title bar placement and hit testing") }
            right = rect.minX
        }
    }
    func key(_ code: UInt16, _ text: String, flags: NSEvent.ModifierFlags = []) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                    windowNumber: app.window!.windowNumber, context: nil, characters: text,
                                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        view.keyDown(with: event)
    }
    view.onExit = {
        guard expectedExit else { fail("unexpected child exit") }
        if fixture.pathExtension == "txt" {
            guard let result = try? String(contentsOf: fixture, encoding: .utf8), result.hasPrefix("x中文Minecode")
            else { fail("save did not preserve the edit") }
        }
        NSLog("PASS: graceful exit")
        finish(0)
    }
    Task { @MainActor in
        let menu = NSApp.mainMenu!.items[0].submenu!
        menu.update()
        guard menu.items.map({ $0.title }) == ["About Minecode", "Settings", "", "Quit"],
              menu.items[2].isSeparatorItem, menu.items[1].keyEquivalent == ",", menu.items[3].keyEquivalent == "q"
        else { fail("application menu") }
        guard menu.items[0].image == nil else { fail("About should be text-only") }
        await waitFor("connected") { app.channel!.connected }
        await waitFor("layout actions ready") { controls.sidebar.isEnabled && controls.panel.isEnabled && controls.settings.isEnabled }
        checkWindowLayout()
        if fixture.hasDirectoryPath || fixture.pathExtension == "png" {
            if fixture.hasDirectoryPath {
                await waitFor("workspace") { screen(app).contains("desktop.txt") }
                // Exercise the integrated VT through the outer Ghostty surface.
                // Only shell output can contain the complete result string.
                let range = NSRange(location: NSNotFound, length: 0)
                key(35, "p", flags: .control)
                await waitFor("workspace Quick Access") { screen(app).contains("Search files") }
                view.insertText(">New Terminal", replacementRange: range)
                await waitFor("New Terminal command") { screen(app).contains("Terminal: New Terminal") }
                key(36, "\r")
                await waitFor("integrated shell prompt") { screen(app).contains("$") }
                view.insertText("printf 'Terminal%sResult\\n' Unique", replacementRange: range)
                key(36, "\r")
                await waitFor("integrated shell output") { screen(app).contains("TerminalUniqueResult") }
            } else {
                await waitFor("Kitty graphics placeholders") { screen(app).unicodeScalars.contains("\u{10eeee}") }
            }
            expectedExit = true
            app.quit()
            return
        }
        @MainActor func shortcut(_ code: UInt16, _ text: String) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                        timestamp: 0, windowNumber: app.window!.windowNumber,
                                        context: nil, characters: text, charactersIgnoringModifiers: text,
                                        isARepeat: false, keyCode: code)!
            guard NSApp.mainMenu!.performKeyEquivalent(with: event) else { fail("shortcut " + text) }
        }
        await waitFor("file and Chinese text") { screen(app).contains("Hello·世界") || screen(app).contains("Hello 世界") }
        let log = fixture.deletingLastPathComponent().appendingPathComponent("user-data/logs/main.log")
        await waitFor("extension host with an installed runtime") {
            (try? String(contentsOf: log, encoding: .utf8))?.contains("startup: extension-host-ready=") == true
        }
        guard view.layer?.contentsGravity == .topLeft, fitsGrid() else { fail("top-left, whole-cell startup grid") }
        let originalSidebar = controls.sidebar.state
        controls.sidebar.performClick(nil)
        await waitFor("toggle primary side bar") { controls.sidebar.state != originalSidebar }
        key(11, "b", flags: .control)
        await waitFor("sidebar shortcut updates title bar") { controls.sidebar.state == originalSidebar }
        controls.panel.performClick(nil)
        await waitFor("show panel") { controls.panel.state == .on && screen(app).contains("PROBLEMS") }
        controls.panel.performClick(nil)
        await waitFor("hide panel") { controls.panel.state == .off && !screen(app).contains("PROBLEMS") }
        controls.settings.performClick(nil)
        await waitFor("title bar settings") { screen(app).contains("Search settings") }
        key(53, "\u{1b}")
        await waitFor("dismiss title bar settings") { !screen(app).contains("Search settings") }
        menu.performActionForItem(at: 0)
        guard let about = NSApp.windows.first(where: { $0.isVisible && $0 is NSPanel })
        else { fail("About Minecode") }
        about.close()
        app.window!.makeKeyAndOrderFront(nil)
        shortcut(43, ",")
        await waitFor("both font settings") {
            let text = screen(app)
            return text.contains("Editor: Font Family") && text.contains("Editor: Font Size") && text.contains("Menlo")
        }
        let initial = ghostty_surface_size(surface)
        try #"{"editor.fontFamily":"'No such family', Monaco","editor.fontSize":20,"workbench.sideBar.location":"right"}"#
            .write(to: settings, atomically: true, encoding: .utf8)
        await waitFor("live font change") {
            ghostty_surface_size(surface).cell_height_px > initial.cell_height_px && fitsGrid()
        }
        await waitFor("sidebar icon follows placement") { controls.sidebar.divider == .right }
        try ##"{"editor.fontFamily":"'No such family', Monaco","editor.fontSize":20,"workbench.colorCustomizations":{"sideBar.background":"#30353a","editor.background":"#101010"}}"##
            .write(to: settings, atomically: true, encoding: .utf8)
        await waitFor("frame follows the sidebar independently of the font and editor") {
            app.window!.backgroundColor == TerminalView.windowColor(0x30353a)
        }
        try #"{"files.hotExit":"off"}"#.write(to: settings, atomically: true, encoding: .utf8)
        await waitFor("reset to default") {
            ghostty_surface_size(surface).cell_height_px < initial.cell_height_px && fitsGrid() &&
                controls.sidebar.divider == .left &&
                app.window!.backgroundColor == TerminalView.windowColor(TerminalView.defaultBackground)
        }
        key(53, "\u{1b}")
        await waitFor("return to editor") { !screen(app).contains("Search settings") }
        let before = ghostty_surface_size(surface)
        let window = app.window!
        for proposed in [window.minSize, NSSize(width: 850, height: 520)] {
            let snapped = view.gridSize(for: proposed)
            window.setFrame(NSRect(origin: window.frame.origin, size: snapped), display: true)
            guard fitsGrid(), snapped.width >= window.minSize.width, snapped.height >= window.minSize.height,
                  abs(snapped.width - proposed.width) < CGFloat(before.cell_width_px),
                  abs(snapped.height - proposed.height) < CGFloat(before.cell_height_px)
            else { fail("resize to whole cells above the window minimum") }
        }
        let slight = NSSize(width: window.frame.width + 1, height: window.frame.height + 1)
        guard view.gridSize(for: slight) == window.frame.size
        else { fail("drag inside a cell should keep the current size") }
        NSLog("PASS: whole-cell resizing")
        await waitFor("resize") { ghostty_surface_size(surface).columns < before.columns }
        checkWindowLayout()
        @MainActor func line(_ needle: String) -> Int? {
            screen(app).components(separatedBy: "\n").firstIndex { $0.contains(needle) }
        }
        let rowHeight = CGFloat(ghostty_surface_size(surface).cell_height_px) / app.window!.backingScaleFactor
        let gridTop = view.bounds.maxY - CGFloat(TerminalView.topPadding)
        // Ghostty reflows the previous frame before Minecode handles SIGWINCH.
        // Wait for a complete editor frame at the new width before sampling.
        let edge = "╭" + String(repeating: "─", count: Int(ghostty_surface_size(surface).columns) - 2) + "╮"
        await waitFor("editor after resize") { line(edge) != nil && line("Minecode") != nil }
        // End the drag inside the same column. The old frame is still visible
        // until Ghostty coalesces the resize and the child handles SIGWINCH.
        var grid = ghostty_surface_size(surface)
        app.window!.setContentSize(NSSize(width: view.bounds.width + 1, height: view.bounds.height))
        if ghostty_surface_size(surface).columns != grid.columns {
            // Padding and font metrics can put the first step on a boundary.
            grid = ghostty_surface_size(surface)
            let widerEdge = "╭" + String(repeating: "─", count: Int(grid.columns) - 2) + "╮"
            await waitFor("editor at column boundary") { line(widerEdge) != nil && line("Hello") != nil }
            app.window!.setContentSize(NSSize(width: view.bounds.width + 1, height: view.bounds.height))
        }
        try await Task.sleep(nanoseconds: 600_000_000)
        let resized = ghostty_surface_size(surface)
        guard resized.width_px != grid.width_px, resized.columns == grid.columns, resized.rows == grid.rows,
              line("Minecode") != nil, line("Hello") != nil else { fail("editor after pixel-only resize") }
        NSLog("PASS: editor after pixel-only resize")
        let editorLine = line("Minecode")
        key(35, "p", flags: .control)
        await waitFor("Quick Access in the title bar") {
            guard let query = line("Search files") else { return false }
            return gridTop - CGFloat(query) * rowHeight >= app.window!.contentLayoutRect.maxY
        }
        key(53, "\u{1b}")
        await waitFor("dismiss without moving the editor") {
            line("Search files") == nil && line("Minecode") == editorLine
        }
        let range = NSRange(location: NSNotFound, length: 0)
        key(7, "x")
        view.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: range)
        view.insertText("中文", replacementRange: range)
        await waitFor("key and IME commit") { screen(app).contains("x中文Minecode") }
        // Ghostty exposes viewport text here. Locate the edit after the
        // single-cell gutter characters, before any double-width text.
        let lines = screen(app).components(separatedBy: "\n")
        guard let target = lines.firstIndex(where: { $0.contains("x中文Minecode") }),
              let start = lines[target].range(of: "x中文Minecode")?.lowerBound else { fail("missing edited line") }
        let column = lines[target][..<start].count
        let cellWidth = CGFloat(ghostty_surface_size(surface).cell_width_px) / app.window!.backingScaleFactor
        let firstLine = NSPoint(x: (CGFloat(column) + 0.5) * cellWidth,
                                y: gridTop - (CGFloat(target) + 0.5) * rowHeight)
        for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
            let click = NSEvent.mouseEvent(with: type, location: firstLine,
                                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: app.window!.windowNumber, context: nil,
                                           eventNumber: 1, clickCount: 1, pressure: 1)!
            if type == .rightMouseDown { view.rightMouseDown(with: click) }
            else { view.rightMouseUp(with: click) }
        }
        await waitFor("right click") { screen(app).contains("Copy") }
        key(53, "\u{1b}")
        await waitFor("dismiss context menu") { !screen(app).contains("Copy") }
        app.window!.performClose(nil)
        await waitFor("dirty close") { screen(app).contains("Do you want to save") }
        key(53, "\u{1b}")
        await waitFor("cancel") { !screen(app).contains("Do you want to save") && screen(app).contains("x中文Minecode") }
        shortcut(12, "q")
        await waitFor("retry Quit") { screen(app).contains("Do you want to save") }
        expectedExit = true
        key(36, "\r")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 45) { fail("timeout") }
}

@MainActor
func screen(_ app: Application) -> String {
    guard let surface = app.terminal?.surface else { return "" }
    let start = ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0)
    let end = ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0)
    let selection = ghostty_selection_s(top_left: start, bottom_right: end, rectangle: false)
    var text = ghostty_text_s()
    guard ghostty_surface_read_text(surface, selection, &text) else { return "" }
    defer { ghostty_surface_free_text(surface, &text) }
    return String(cString: text.text)
}
