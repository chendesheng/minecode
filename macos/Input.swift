import AppKit
import GhosttyKit

extension TerminalView: NSTextInputClient {
    private func mods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var bits: UInt32 = 0
        if flags.contains(.shift) { bits |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { bits |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { bits |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { bits |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { bits |= GHOSTTY_MODS_CAPS.rawValue }
        return ghostty_input_mods_e(rawValue: bits)
    }

    private func position(_ event: NSEvent) {
        guard let surface else { return }
        let p = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, p.x, bounds.height - p.y, mods(event.modifierFlags))
    }

    private func button(_ event: NSEvent, _ button: ghostty_input_mouse_button_e, _ down: Bool) {
        guard let surface else { return }
        position(event)
        _ = ghostty_surface_mouse_button(surface, down ? GHOSTTY_MOUSE_PRESS : GHOSTTY_MOUSE_RELEASE,
                                         button, mods(event.modifierFlags))
    }

    override func mouseDown(with event: NSEvent) { button(event, GHOSTTY_MOUSE_LEFT, true) }
    override func mouseUp(with event: NSEvent) { button(event, GHOSTTY_MOUSE_LEFT, false) }
    override func rightMouseDown(with event: NSEvent) { button(event, GHOSTTY_MOUSE_RIGHT, true) }
    override func rightMouseUp(with event: NSEvent) { button(event, GHOSTTY_MOUSE_RIGHT, false) }
    override func otherMouseDown(with event: NSEvent) { button(event, GHOSTTY_MOUSE_MIDDLE, true) }
    override func otherMouseUp(with event: NSEvent) { button(event, GHOSTTY_MOUSE_MIDDLE, false) }
    override func mouseMoved(with event: NSEvent) { position(event) }
    override func mouseDragged(with event: NSEvent) { position(event) }
    override func rightMouseDragged(with event: NSEvent) { position(event) }
    override func otherMouseDragged(with event: NSEvent) { position(event) }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        position(event)
        let phase: ghostty_input_mouse_momentum_e
        switch event.momentumPhase {
        case .began: phase = GHOSTTY_MOUSE_MOMENTUM_BEGAN
        case .changed: phase = GHOSTTY_MOUSE_MOMENTUM_CHANGED
        case .ended: phase = GHOSTTY_MOUSE_MOMENTUM_ENDED
        case .cancelled: phase = GHOSTTY_MOUSE_MOMENTUM_CANCELLED
        case .stationary: phase = GHOSTTY_MOUSE_MOMENTUM_STATIONARY
        case .mayBegin: phase = GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN
        default: phase = GHOSTTY_MOUSE_MOMENTUM_NONE
        }
        let flags = Int32(phase.rawValue << 1) | (event.hasPreciseScrollingDeltas ? 1 : 0)
        ghostty_surface_mouse_scroll(surface, event.scrollingDeltaX, event.scrollingDeltaY, flags)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Let the native menu handle its own accelerators.
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              event.charactersIgnoringModifiers == "v", let surface,
              let text = NSPasteboard.general.string(forType: .string) else { return false }
        ghostty_surface_paste_text(surface, text, UInt(text.utf8.count))
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard let surface else { return }
        // Preserve the original key for Ghostty and only strip Option for
        // AppKit text translation when the terminal consumes it as Alt.
        let translated = ghostty_surface_key_translation_mods(surface, mods(event.modifierFlags))
        var typing = event
        if event.modifierFlags.contains(.option), translated.rawValue & GHOSTTY_MODS_ALT.rawValue == 0 {
            let flags = event.modifierFlags.subtracting(.option)
            typing = NSEvent.keyEvent(with: event.type, location: event.locationInWindow,
                                       modifierFlags: flags, timestamp: event.timestamp,
                                       windowNumber: event.windowNumber, context: nil,
                                       characters: event.characters(byApplyingModifiers: flags) ?? "",
                                       charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                                       isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
        }
        let wasMarked = hasMarkedText()
        keyText = ""
        interpretKeyEvents([typing])
        let text = keyText ?? ""
        keyText = nil
        if hasMarkedText() { return }
        if wasMarked {
            commit(text)
            return
        }
        key(event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS,
            text: text, consumed: typing.modifierFlags.intersection([.shift, .option]))
    }

    override func keyUp(with event: NSEvent) {
        if !hasMarkedText() { key(event, action: GHOSTTY_ACTION_RELEASE, text: "") }
    }

    private func key(_ event: NSEvent, action: ghostty_input_action_e, text: String,
                     consumed: NSEvent.ModifierFlags = []) {
        guard let surface else { return }
        var input = ghostty_input_key_s()
        input.action = action
        input.keycode = UInt32(event.keyCode)
        input.mods = mods(event.modifierFlags)
        input.unshifted_codepoint = event.characters(byApplyingModifiers: [])?.unicodeScalars.first?.value ?? 0
        if let code = text.unicodeScalars.first?.value, code >= 32, code != 127,
           !(0xF700...0xF8FF).contains(code) {
            input.consumed_mods = mods(consumed)
            text.withCString { input.text = $0; _ = ghostty_surface_key(surface, input) }
        } else {
            _ = ghostty_surface_key(surface, input)
        }
    }

    override func doCommand(by selector: Selector) {
        // AppKit selectors (arrows, Return, etc.) are sent as physical keys.
    }

    private func commit(_ text: String) {
        guard !text.isEmpty, let surface else { return }
        ghostty_surface_text(surface, text, UInt(text.utf8.count))
    }

    func insertText(_ value: Any, replacementRange: NSRange) {
        let text = (value as? NSAttributedString)?.string ?? (value as? String ?? "")
        if hasMarkedText() { unmarkText() }
        if keyText != nil { keyText?.append(text) } else { commit(text) }
    }

    func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = value as? NSAttributedString ?? NSAttributedString(string: value as? String ?? "")
        markedSelection = selectedRange
        if let surface {
            ghostty_surface_preedit(surface, marked.string, UInt(marked.string.utf8.count))
        }
    }

    func unmarkText() {
        marked = NSAttributedString()
        markedSelection = NSRange(location: NSNotFound, length: 0)
        if let surface { ghostty_surface_preedit(surface, nil, 0) }
    }

    func hasMarkedText() -> Bool { marked.length > 0 }
    func markedRange() -> NSRange { NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: marked.length) }
    func selectedRange() -> NSRange { markedSelection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface, let window else { return .zero }
        var x = 0.0, y = 0.0, width = 0.0, height = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        let rect = NSRect(x: x, y: bounds.height - y, width: width, height: height)
        return window.convertToScreen(convert(rect, to: nil))
    }
}
