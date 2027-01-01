import AppKit
import GhosttyKit

/// The callbacks and C structs here match Ghostty 1.4.0's internal embedder API.
final class TerminalView: NSView {
    var onExit: (() -> Void)?
    private var app: ghostty_app_t?
    private(set) var surface: ghostty_surface_t?
    private var configFile: URL!
    private weak var channel: WindowChannel?
    weak var titlebarControls: TitlebarControls?
    static let topPadding = 6
    private static let bottomPadding = 2
    private static let sidePadding = 2
    // VS Code 2026 Dark's sideBar.background, until the first theme event.
    static let defaultBackground: UInt32 = 0x191a1b
    private var currentAppearance = ""

    static func windowColor(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    private var pointer = NSCursor.arrow
    private var area: NSTrackingArea?
    var marked = NSAttributedString()
    var markedSelection = NSRange(location: NSNotFound, length: 0)
    var keyText: String?

    override var acceptsFirstResponder: Bool { true }

    private static func view(_ data: UnsafeMutableRawPointer?) -> TerminalView {
        Unmanaged<TerminalView>.fromOpaque(data!).takeUnretainedValue()
    }

    func start(_ target: URL, channel: WindowChannel) throws {
        self.channel = channel
        guard let resources = Bundle.main.resourceURL, let binary = Bundle.main.executableURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        setenv("GHOSTTY_RESOURCES_DIR", resources.appendingPathComponent("ghostty").path, 1)
        let inherited = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        // Finder normally omits user and Homebrew tools from PATH. The
        // editor selects a compatible installed Bun or falls back to Node.
        let bunBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".bun/bin")
        let paths = [inherited, bunBin.path, "/opt/homebrew/bin", "/usr/local/bin"]
        setenv("PATH", paths.joined(separator: ":"), 1)
        guard ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) == GHOSTTY_SUCCESS else {
            throw CocoaError(.executableRuntimeMismatch)
        }
        configFile = channel.directory.appendingPathComponent("config")
        let config = try makeConfig(appearance: Self.backgroundConfig(Self.defaultBackground))
        defer { ghostty_config_free(config) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        var callbacks = ghostty_runtime_config_s()
        callbacks.userdata = context
        callbacks.wakeup_cb = { data in
            let view = TerminalView.view(data)
            DispatchQueue.main.async { if let app = view.app { ghostty_app_tick(app) } }
        }
        callbacks.action_cb = { app, _, action in
            let view = TerminalView.view(ghostty_app_userdata(app))
            switch action.tag {
            case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
                DispatchQueue.main.async { view.onExit?() }
            case GHOSTTY_ACTION_CELL_SIZE:
                DispatchQueue.main.async { view.cellSizeDidChange() }
            case GHOSTTY_ACTION_MOUSE_SHAPE:
                view.updatePointer(action.action.mouse_shape)
            case GHOSTTY_ACTION_MOUSE_VISIBILITY:
                NSCursor.setHiddenUntilMouseMoves(action.action.mouse_visibility == GHOSTTY_MOUSE_HIDDEN)
            default: return false
            }
            return true
        }
        callbacks.close_surface_cb = { data, _ in
            let view = TerminalView.view(data)
            DispatchQueue.main.async {
                if let surface = view.surface, ghostty_surface_process_exited(surface) { view.onExit?() }
            }
        }
        callbacks.read_clipboard_cb = { data, location, state, _, _, _ in
            guard location == GHOSTTY_CLIPBOARD_STANDARD, let surface = TerminalView.view(data).surface,
                  let text = NSPasteboard.general.string(forType: .string) else {
                return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE
            }
            text.withCString { ptr in
                "text/plain".withCString { mime in
                    var item = ghostty_clipboard_content_s(mime: mime, data: ptr, len: text.utf8.count)
                    withUnsafePointer(to: &item) { item in
                        var reply = ghostty_clipboard_complete_s()
                        reply.contents = item
                        reply.contents_len = 1
                        ghostty_surface_complete_clipboard_request(surface, &reply, state)
                    }
                }
            }
            return GHOSTTY_CLIPBOARD_READ_STARTED
        }
        callbacks.confirm_read_clipboard_cb = { data, _, state, _ in
            if let surface = TerminalView.view(data).surface {
                ghostty_surface_deny_clipboard_request(surface, state)
            }
        }
        callbacks.write_clipboard_cb = { _, location, items, count, confirm in
            guard location == GHOSTTY_CLIPBOARD_STANDARD, !confirm, let items else { return }
            for item in UnsafeBufferPointer(start: items, count: count) {
                guard let mime = item.mime, String(cString: mime).hasPrefix("text/plain"),
                      let bytes = item.data, let text = String(bytes: Data(bytes: bytes, count: item.len), encoding: .utf8)
                else { continue }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                break
            }
        }
        guard let app = ghostty_app_new(&callbacks, config) else { throw CocoaError(.executableLoad) }
        self.app = app
        var options = ghostty_surface_config_new()
        options.platform_tag = GHOSTTY_PLATFORM_MACOS
        options.platform.macos.nsview = context
        options.userdata = context
        options.scale_factor = Double(window?.backingScaleFactor ?? 1)
        let folder = target.hasDirectoryPath ? target : target.deletingLastPathComponent()
        // On macOS Ghostty 1.4.0 already prefixes the command with exec -l.
        let command = [binary.path, "--minecode-desktop", channel.endpoint, target.path]
            .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        surface = folder.path.withCString { cwd in
            command.withCString { cmd in
                options.working_directory = cwd
                options.command = cmd
                return ghostty_surface_new(app, &options)
            }
        }
        guard surface != nil else { throw CocoaError(.executableLoad) }
        activate(NSApp.isActive)
    }

    private static func backgroundConfig(_ rgb: UInt32) -> String {
        String(format: "background = #%06x", rgb & 0xffffff)
    }

    private func makeConfig(appearance: String) throws -> ghostty_config_t {
        // Quick input occupies the grid over the transparent title bar.
        let settings = """
        keybind = clear
        window-padding-x = \(Self.sidePadding)
        window-padding-y = \(Self.topPadding),\(Self.bottomPadding)
        window-padding-color = background
        macos-option-as-alt = true
        shell-integration = none
        clipboard-read = deny
        clipboard-write = allow
        mouse-hide-while-typing = true
        \(appearance)
        """
        try settings.write(to: configFile, atomically: true, encoding: .utf8)
        guard let config = ghostty_config_new() else { throw CocoaError(.executableLoad) }
        ghostty_config_load_file(config, configFile.path)
        ghostty_config_finalize(config)
        if ghostty_config_diagnostics_count(config) > 0 {
            let diagnostic = String(cString: ghostty_config_get_diagnostic(config, 0).message)
            ghostty_config_free(config)
            throw NSError(domain: "Minecode", code: 1, userInfo: [NSLocalizedDescriptionKey: diagnostic])
        }
        return config
    }

    func setAppearance(family: String, size: Double, background: UInt32) {
        guard let surface else { return }
        let appearance = Self.backgroundConfig(background) + "\n" + Self.fontConfig(family: family, size: size)
        guard appearance != currentAppearance else { return }
        do {
            let config = try makeConfig(appearance: appearance)
            defer { ghostty_config_free(config) }
            ghostty_surface_update_config(surface, config)
            window?.backgroundColor = Self.windowColor(background)
            currentAppearance = appearance
            updateTitlebar()
        } catch { NSLog("Window appearance: %@", error.localizedDescription) }
    }

    static func fontConfig(family: String, size: Double) -> String {
        // On macOS Ghostty scales 72 dpi by the display backing scale, so a
        // VS Code logical pixel corresponds to one point before Retina scaling.
        var lines = ["font-size = \(size)"]
        var names = Set<String>()
        let allowed = CharacterSet.alphanumerics.union(.nonBaseCharacters)
            .union(CharacterSet(charactersIn: " _+'\"-,."))
        let safe = family.unicodeScalars.allSatisfy { allowed.contains($0) } ? family : ""
        for name in (safe + ", Menlo, Monaco, Courier New").split(separator: ",") {
            let value = name.trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
            guard !value.isEmpty, value.lowercased() != "monospace", !value.contains("\""),
                  names.insert(value.lowercased()).inserted else { continue }
            lines.append("font-family = \(value)")
        }
        return lines.joined(separator: "\n")
    }

    func stop() {
        onExit = nil
        if let surface { ghostty_surface_free(surface); self.surface = nil }
        if let app { ghostty_app_free(app); self.app = nil }
    }

    func focus(_ active: Bool) {
        if let surface { ghostty_surface_set_focus(surface, active) }
    }

    func activate(_ active: Bool) {
        if let app { ghostty_app_set_focus(app, active) }
    }

    // The full-size content view includes the title bar. Snap the grid inside
    // Ghostty's padding, which a plain NSWindow resize increment can't express.
    func gridSize(for proposed: NSSize) -> NSSize {
        guard let window, let surface, !window.styleMask.contains(.fullScreen) else { return proposed }
        let size = ghostty_surface_size(surface)
        guard size.cell_width_px > 0, size.cell_height_px > 0 else { return proposed }
        let scale = window.backingScaleFactor
        func snap(_ length: CGFloat, minimum: CGFloat, padding: Int, pixels: UInt32) -> CGFloat {
            // AppKit rounds window sizes to whole points. A half-point cell
            // on a 2x screen therefore needs two cells per resize step.
            let cell = CGFloat(pixels) / scale
            let step = cell.rounded() == cell ? cell : cell * 2
            let inset = CGFloat(padding)
            let steps = max(ceil((minimum - inset) / step), ((length - inset) / step).rounded())
            return inset + steps * step
        }
        let minimum = window.minSize
        return NSSize(width: snap(proposed.width, minimum: minimum.width,
                                  padding: 2 * Self.sidePadding, pixels: size.cell_width_px),
                      height: snap(proposed.height, minimum: minimum.height,
                                   padding: Self.topPadding + Self.bottomPadding, pixels: size.cell_height_px))
    }

    private func cellSizeDidChange() {
        guard let window, surface != nil else { return }
        defer { updateTitlebar() }
        guard !window.inLiveResize, !window.isZoomed else { return }
        var frame = window.frame
        let size = gridSize(for: frame.size)
        guard size != frame.size else { return }
        frame.origin.y = frame.maxY - size.height
        frame.size = size
        window.setFrame(frame, display: true)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // Ghostty schedules its own draw when the size changes.
        guard let surface else { return }
        setSurfaceSize(surface)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resizeSurface()
    }

    func resizeSurface() {
        guard let surface, let window else { return }
        let scale = window.backingScaleFactor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        CATransaction.commit()
        if let number = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            ghostty_surface_set_display_id(surface, number.uint32Value)
        }
        ghostty_surface_set_content_scale(surface, scale, scale)
        setSurfaceSize(surface)
        ghostty_surface_refresh(surface)
    }

    private func setSurfaceSize(_ surface: ghostty_surface_t) {
        let pixels = convertToBacking(bounds)
        ghostty_surface_set_size(surface, UInt32(max(1, pixels.width)), UInt32(max(1, pixels.height)))
        updateTitlebar()
    }

    private func updateTitlebar() {
        guard let surface, let window else { return }
        let size = ghostty_surface_size(surface)
        guard size.cell_height_px > 0, size.cell_width_px > 0 else { return }
        let scale = window.backingScaleFactor
        let height = max(0, bounds.maxY - window.contentLayoutRect.maxY - CGFloat(Self.topPadding))
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
        let leading = buttons.compactMap { window.standardWindowButton($0) }
            .map { convert($0.bounds, from: $0).maxX }.max() ?? 0
        // Quick Access is centered, so reserve the wider side on both edges.
        // During live resize AppKit can position the accessory after this callback.
        let trailing = titlebarControls?.bounds.width ?? 0
        let edge = max(leading, trailing)
        channel?.setTitlebar(rows: Int(ceil(height * scale / CGFloat(size.cell_height_px))),
                             inset: Int(ceil((edge + 8) * scale / CGFloat(size.cell_width_px))))
    }

    private func updatePointer(_ shape: ghostty_action_mouse_shape_e) {
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_TEXT: pointer = .iBeam
        case GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT: pointer = .iBeamCursorForVerticalLayout
        case GHOSTTY_MOUSE_SHAPE_POINTER: pointer = .pointingHand
        case GHOSTTY_MOUSE_SHAPE_GRAB: pointer = .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING, GHOSTTY_MOUSE_SHAPE_MOVE: pointer = .closedHand
        case GHOSTTY_MOUSE_SHAPE_CELL, GHOSTTY_MOUSE_SHAPE_CROSSHAIR: pointer = .crosshair
        case GHOSTTY_MOUSE_SHAPE_E_RESIZE, GHOSTTY_MOUSE_SHAPE_W_RESIZE,
             GHOSTTY_MOUSE_SHAPE_EW_RESIZE, GHOSTTY_MOUSE_SHAPE_COL_RESIZE: pointer = .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_N_RESIZE, GHOSTTY_MOUSE_SHAPE_S_RESIZE,
             GHOSTTY_MOUSE_SHAPE_NS_RESIZE, GHOSTTY_MOUSE_SHAPE_ROW_RESIZE: pointer = .resizeUpDown
        case GHOSTTY_MOUSE_SHAPE_COPY: pointer = .dragCopy
        case GHOSTTY_MOUSE_SHAPE_ALIAS: pointer = .dragLink
        case GHOSTTY_MOUSE_SHAPE_NO_DROP, GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED: pointer = .operationNotAllowed
        default: pointer = .arrow
        }
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: pointer) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(next)
        area = next
    }
}
