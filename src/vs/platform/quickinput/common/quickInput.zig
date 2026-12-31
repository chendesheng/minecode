// Portable subset of `src/vs/platform/quickinput/common/quickInput.ts`.
//
// Exposes quick access and one-shot pick results and visibility events through
// IQuickInputService. The quick-pick data model
// includes items, separators, activation modes and pick ownership options.
// Items can also carry row actions and resolved shortcut chords.

const std = @import("std");

pub const IPickOptions = struct {
    placeholder: []const u8 = "",
    active_id: ?[]const u8 = null,
};

/// Terminal Promise adaptation: a dismissed pick returns null, an accepted
/// pick borrows its item until the result handler completes.
pub const PickResultHandler = *const fn (*anyopaque, ?*const Item) anyerror!void;

pub const InputResultHandler = *const fn (*anyopaque, ?[]const u8) anyerror!void;

pub const ValueSelection = struct { start: usize, end: usize };

/// Port of `IKeyMods` and its helpers from `quickInput.ts`.
pub const KeyMods = struct {
    ctrl_cmd: bool,
    alt: bool,
    shift: bool,
};

pub const no_key_mods = KeyMods{ .ctrl_cmd = false, .alt = false, .shift = false };

pub fn isKeyModified(key_mods: KeyMods) bool {
    return key_mods.ctrl_cmd or key_mods.alt or key_mods.shift;
}

/// A session models upstream IQuickInput's visible controller. The owner
/// retains borrowed item and string storage until hide or replacement.
/// Port of `IQuickInputButton`. `always_visible` is upstream `alwaysVisible`:
/// item buttons are otherwise shown only on the hovered/focused row.
pub const Button = struct {
    handle: i64,
    tooltip: []const u8 = "",
    checked: ?bool = null,
    glyph: u21 = '⋯',
    always_visible: bool = false,
};

pub const SessionOptions = struct {
    items: []const QuickPickItem = &.{},
    buttons: []const Button = &.{},
    placeholder: []const u8 = "",
    title: []const u8 = "",
    prompt: []const u8 = "",
    validation_message: []const u8 = "",
    value: []const u8 = "",
    value_selection: ?ValueSelection = null,
    active_id: ?[]const u8 = null,
    selected_ids: []const []const u8 = &.{},
    free_input: bool = false,
    can_select_many: bool = false,
    match_on_description: bool = false,
    match_on_detail: bool = false,
    sort_by_label: bool = false,
    password: bool = false,
    enabled: bool = true,
    busy: bool = false,
    ignore_focus_out: bool = false,
};

pub const SessionUpdate = struct {
    items: ?[]const QuickPickItem = null,
    buttons: ?[]const Button = null,
    placeholder: ?[]const u8 = null,
    title: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    validation_message: ?[]const u8 = null,
    value: ?[]const u8 = null,
    value_selection: ?ValueSelection = null,
    active_id: ?[]const u8 = null,
    selected_ids: ?[]const []const u8 = null,
    can_select_many: ?bool = null,
    match_on_description: ?bool = null,
    match_on_detail: ?bool = null,
    sort_by_label: ?bool = null,
    password: ?bool = null,
    enabled: ?bool = null,
    busy: ?bool = null,
    ignore_focus_out: ?bool = null,
};

pub const SessionCallbacks = struct {
    context: *anyopaque,
    on_accept: *const fn (*anyopaque, []const u8, []const []const u8) void,
    on_hide: *const fn (*anyopaque) void,
    on_value: ?*const fn (*anyopaque, []const u8) void = null,
    on_active: ?*const fn (*anyopaque, ?[]const u8) void = null,
    on_selection: ?*const fn (*anyopaque, []const []const u8) void = null,
    on_button: ?*const fn (*anyopaque, ?[]const u8, Button) void = null,
};

pub const IQuickInputService = struct {
    quick_access: @import("quickAccess.zig").IQuickAccessController,
    context: *anyopaque,
    pick_fn: *const fn (*anyopaque, []const QuickPickItem, IPickOptions, PickResultHandler, *anyopaque) anyerror!void,
    input_fn: *const fn (*anyopaque, []const u8, InputResultHandler, *anyopaque) anyerror!void,
    show_session_fn: *const fn (*anyopaque, SessionOptions, SessionCallbacks) anyerror!void,
    update_session_fn: *const fn (*anyopaque, *anyopaque, SessionUpdate) anyerror!bool,
    hide_session_fn: *const fn (*anyopaque, *anyopaque) void,
    on_show: *@import("../../../base/common/event.zig").Emitter(void),
    on_hide: *@import("../../../base/common/event.zig").Emitter(void),

    pub fn showSession(self: IQuickInputService, options: SessionOptions, callbacks: SessionCallbacks) !void {
        try self.show_session_fn(self.context, options, callbacks);
    }

    pub fn updateSession(self: IQuickInputService, owner: *anyopaque, update: SessionUpdate) !bool {
        return self.update_session_fn(self.context, owner, update);
    }

    pub fn hideSession(self: IQuickInputService, owner: *anyopaque) void {
        self.hide_session_fn(self.context, owner);
    }

    pub fn input(self: IQuickInputService, placeholder: []const u8, handler: InputResultHandler, context: *anyopaque) !void {
        try self.input_fn(self.context, placeholder, handler, context);
    }

    pub fn pick(self: IQuickInputService, items: []const QuickPickItem, options: IPickOptions, handler: PickResultHandler, context: *anyopaque) !void {
        try self.pick_fn(self.context, items, options, handler, context);
    }
};
pub const quick_input_service_id = @import("../../instantiation/common/instantiation.zig").ServiceIdentifier(IQuickInputService, "quickInputService");

/// Matched ranges borrowed from the pick provider. Mirrors upstream
/// `IQuickPickItemHighlights` for the two fields the terminal renders.
pub const Highlights = struct {
    label: []const @import("../../../base/common/filters.zig").Match = &.{},
    description: []const @import("../../../base/common/filters.zig").Match = &.{},
};

pub const ItemAction = enum { open_side, configure_keybinding, remove_history };

/// The picker can outlive the resolver that supplied its binding. Borrow
/// the display fields from the provider's pick arena, like the item label.
pub const Keybinding = struct {
    chords: []const @import("../../../base/common/keybindings.zig").ResolvedChord,
    aria_label: []const u8,
};

pub const Item = struct {
    actions: []const ItemAction = &.{},
    buttons: []const Button = &.{},
    file_icon: bool = false,
    icon: ?@import("../../theme/common/iconPresentation.zig").Icon = null,
    keybinding: ?Keybinding = null,
    id: []const u8 = "",
    label: []const u8,
    description: []const u8 = "",
    detail: []const u8 = "",
    always_show: bool = false,
    highlights: Highlights = .{},
    /// Runs when the item is accepted. The picker hides before this is called.
    accept_context: ?*anyopaque = null,
    accept: ?*const fn (context: *anyopaque) anyerror!void = null,
};

pub const Separator = struct {
    id: []const u8 = "",
    label: []const u8 = "",
    /// Upstream `IQuickPickSeparator.buttons`: action-bearing separators are
    /// standalone focusable section headers rather than inline group labels.
    buttons: []const Button = &.{},
};

pub const QuickPickItem = union(enum) {
    item: Item,
    separator: Separator,

    pub fn id(self: QuickPickItem) []const u8 {
        return switch (self) {
            .item => |value| value.id,
            .separator => |value| value.id,
        };
    }
};

pub const ItemActivation = enum {
    none,
    first,
    second,
    last,
};

pub const QuickPickOptions = struct {
    use_separators: bool = true,
};

test "quickInput: item and separator shape" {
    const item = QuickPickItem{ .item = .{ .id = "a", .label = "Alpha" } };
    const separator = QuickPickItem{ .separator = .{ .label = "group" } };
    try std.testing.expectEqualStrings("a", item.id());
    try std.testing.expectEqualStrings("", separator.id());
    try std.testing.expect(separator == .separator);
}
