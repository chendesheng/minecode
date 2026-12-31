// Port of the quick-input rendering path in
// `src/vs/base/browser/ui/keybindingLabel/keybindingLabel.ts`.
// Quick input owns each row's DOM lifetime and supplies resolved chords
// and an ARIA label from its item arena. It rebuilds the label with the row.
// Managed hovers, match highlighting and unbound labels are not ported.
const ui = @import("ui");
const OperatingSystem = @import("../../../common/platform.zig").OperatingSystem;
const UILabelProvider = @import("../../../common/keybindingLabels.zig").UILabelProvider;
const ResolvedChord = @import("../../../common/keybindings.zig").ResolvedChord;
const css = @import("keybindingLabel_css.zig");

pub const KeybindingLabel = struct {
    os: OperatingSystem,
    foreground: ui.Color,
    background: ?ui.Color,

    pub fn render(self: KeybindingLabel, container: *ui.Node, chords: []const ResolvedChord, aria_label: []const u8) !void {
        const doc = container.ownerDocument();
        const node = try doc.createElement(.div);
        try node.addClass(css.Class.monaco_keybinding);
        try node.setStyle(.{ .color = self.foreground });
        try node.setAttribute("aria-label", aria_label);
        _ = try container.appendChild(node);
        for (chords, 0..) |chord, index| {
            if (index > 0) try appendSeparator(node, .monaco_keybinding_key_chord_separator, " ");
            try self.renderChord(node, chord);
        }
    }

    fn renderChord(self: KeybindingLabel, parent: *ui.Node, chord: ResolvedChord) !void {
        const labels = UILabelProvider.labelsFor(self.os);
        if (chord.ctrl_key) try self.renderKey(parent, labels.ctrl_key, labels.separator);
        if (chord.shift_key) try self.renderKey(parent, labels.shift_key, labels.separator);
        if (chord.alt_key) try self.renderKey(parent, labels.alt_key, labels.separator);
        if (chord.meta_key) try self.renderKey(parent, labels.meta_key, labels.separator);
        if (chord.key_label) |label| {
            if (label.len > 0) try self.renderKey(parent, label, "");
        }
    }

    fn renderKey(self: KeybindingLabel, parent: *ui.Node, label: []const u8, separator: []const u8) !void {
        const doc = parent.ownerDocument();
        const key = try doc.createElement(.span);
        try key.addClass(css.Class.monaco_keybinding_key);
        try key.setAttribute("data-part", "keycap");
        if (self.background) |background| try key.setStyle(.{ .background = background });
        _ = try key.appendChild(try doc.createText(label));
        _ = try parent.appendChild(key);
        if (separator.len > 0) try appendSeparator(parent, .monaco_keybinding_key_separator, separator);
    }

    fn appendSeparator(parent: *ui.Node, class: css.Class, text: []const u8) !void {
        const doc = parent.ownerDocument();
        const span = try doc.createElement(.span);
        try span.addClass(class);
        _ = try span.appendChild(try doc.createText(text));
        _ = try parent.appendChild(span);
    }
};
