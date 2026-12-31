//! Checkbox control on top of the DOM `<input type=checkbox>`.
//!
//! The DOM input keeps browser semantics: checked and disabled state, focus,
//! Space/click activation, and `input`/`change` events. The terminal has no
//! native checkbox painting, so this control owns the themed cell artwork and
//! the shared creation defaults used by the settings toggle and Markdown task
//! lists. `Theme` defaults to the Nerd Font glyphs; pass `plain_theme` when the
//! terminal's icon mode is plain.

const dom = @import("../dom/dom.zig");
const style_mod = @import("../style/style.zig");

pub const Checkbox = struct {
    pub const Theme = dom.CheckboxGlyphs;
    pub const nerd_theme: Theme = .{
        .checked = "\u{f0135}",
        .unchecked = "\u{f0131}",
        .indeterminate = "\u{f0374}",
    };
    pub const plain_theme: Theme = .{};

    pub const Options = struct {
        checked: bool = false,
        indeterminate: bool = false,
        disabled: bool = false,
        theme: Theme = nerd_theme,
        /// Accessible name and tooltip. Upstream Toggle sets both attributes.
        title: ?[]const u8 = null,
        style: style_mod.Style = .{},
        change: ?dom.Listener = null,
    };

    /// Creates a checkbox and appends it to `parent`.
    pub fn create(parent: *dom.Node, options: Options) !*dom.Node {
        const node = try createDetached(parent.ownerDocument(), options);
        _ = try parent.appendChild(node);
        return node;
    }

    /// Creates an unattached checkbox for owners that wrap or mount the node
    /// later, such as a Markdown inline span inside an anchor.
    pub fn createDetached(doc: *dom.Document, options: Options) !*dom.Node {
        const node = try doc.createElement(.input);
        try node.setAttribute("type", "checkbox");
        if (options.checked) try node.setAttribute("checked", "");
        try node.setCheckboxGlyphs(options.theme);
        if (options.indeterminate) node.setIndeterminate(true);
        if (options.title) |title| {
            try node.setAttribute("title", title);
            try node.setAttribute("aria-label", title);
        }
        try node.setStyle(options.style);
        if (options.disabled) try node.setDisabled(true);
        if (options.change) |listener| try node.addEventListener(listener);
        return node;
    }
};
