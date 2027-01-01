import AppKit

/// A trailing accessory keeps the controls in the native draggable title bar,
/// outside the terminal's pointer routing and keyboard focus.
final class TitlebarControls: NSView {
    let sidebar = TitlebarButton("Toggle Primary Side Bar", x: 0, divider: .left)
    let panel = TitlebarButton("Toggle Panel", x: 26, divider: .bottom)
    let settings = TitlebarButton("Settings", x: 52)

    init(channel: WindowChannel) {
        super.init(frame: NSRect(x: 0, y: 0, width: 84, height: 22))
        for button in [sidebar, panel, settings] {
            button.target = channel
            button.autoresizingMask = [.minYMargin, .maxYMargin]
            addSubview(button)
        }
        sidebar.action = #selector(WindowChannel.toggleSidebar)
        panel.action = #selector(WindowChannel.togglePanel)
        settings.action = #selector(WindowChannel.openSettings)
        settings.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settings.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        settings.imagePosition = .imageOnly
        updateColors(TerminalView.defaultBackground)
    }

    required init?(coder: NSCoder) { nil }

    func disconnect() {
        for button in [sidebar, panel, settings] { button.isEnabled = false }
    }

    func update(_ update: WindowChannel.Update) {
        if let background = update.background { updateColors(background) }
        guard let sidebarVisible = update.sidebarVisible, let panelVisible = update.panelVisible else { return }
        sidebar.divider = update.sidebarRight == true ? .right : .left
        sidebar.state = sidebarVisible ? .on : .off
        panel.state = panelVisible ? .on : .off
        for button in [sidebar, panel, settings] { button.isEnabled = true }
    }

    private func updateColors(_ rgb: UInt32) {
        let color = TerminalView.windowColor(rgb)
        let light = color.redComponent * 0.299 + color.greenComponent * 0.587 + color.blueComponent * 0.114 > 0.5
        for button in [sidebar, panel, settings] {
            button.ink = light ? .black : .white
        }
        settings.contentTintColor = settings.ink.withAlphaComponent(0.5)
    }
}

final class TitlebarButton: NSButton {
    enum Divider { case left, right, bottom }
    var divider: Divider? { didSet { needsDisplay = true } }
    var ink: NSColor = .white { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    init(_ label: String, x: CGFloat, divider: Divider? = nil) {
        self.divider = divider
        super.init(frame: NSRect(x: x, y: 0, width: 22, height: 22))
        title = ""
        toolTip = label
        setAccessibilityLabel(label)
        setButtonType(.momentaryChange)
        isBordered = false
        isEnabled = false
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovering || isHighlighted) {
            ink.withAlphaComponent(isHighlighted ? 0.16 : 0.09).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
        guard let divider else {
            super.draw(dirtyRect)
            return
        }
        // Match the 14-point outline and fill only the visible pane.
        let frame = bounds.insetBy(dx: 4.5, dy: 4.5)
        let outline = NSBezierPath(roundedRect: frame, xRadius: 2, yRadius: 2)
        let edge: CGRectEdge = switch divider {
        case .left: .minXEdge
        case .right: .maxXEdge
        case .bottom: isFlipped ? .maxYEdge : .minYEdge
        }
        let pane = frame.divided(atDistance: 5, from: edge).slice
        if state == .on {
            NSGraphicsContext.saveGraphicsState()
            outline.addClip()
            ink.withAlphaComponent(0.15).setFill()
            pane.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        if divider == .bottom {
            let y = isFlipped ? pane.minY : pane.maxY
            outline.move(to: NSPoint(x: frame.minX, y: y))
            outline.line(to: NSPoint(x: frame.maxX, y: y))
        } else {
            let x = divider == .left ? pane.maxX : pane.minX
            outline.move(to: NSPoint(x: x, y: frame.minY))
            outline.line(to: NSPoint(x: x, y: frame.maxY))
        }
        ink.withAlphaComponent(isEnabled ? 0.5 : 0.25).setStroke()
        outline.stroke()
    }
}
