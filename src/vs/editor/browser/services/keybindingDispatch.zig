// Terminal adaptation for the editor/workbench keybinding boundary.
//
// Upstream editor actions register with `CommandsRegistry` and the workbench's
// `IKeybindingService` resolves and executes them. The terminal editor keeps a
// per-widget command table because its actions close over the editor instance,
// but the service itself belongs to the host: this contract lets the widget
// dispatch a decoded key and look a command's shortcut up through the
// workbench-owned service, including user keybinding overrides.
const std = @import("std");
const Allocator = std.mem.Allocator;
const input = @import("ui").input;
const ResolvedKeybinding = @import("../../../base/common/keybindings.zig").ResolvedKeybinding;

pub const KeybindingDispatch = struct {
    context: *anyopaque,
    /// Dispatches one decoded terminal key. `target` is the editor whose
    /// command table owns the resolved command; the host routes execution
    /// there instead of assuming the active editor. Null when the workbench's
    /// single window keybinding listener already resolves editor defaults.
    dispatch: ?*const fn (context: *anyopaque, target: *anyopaque, event: input.KeyEvent) anyerror!bool = null,
    /// Query the window resolver without executing the command or entering
    /// chord mode. Standalone editors may have no workbench resolver.
    soft_dispatch: ?*const fn (context: *anyopaque, event: input.KeyEvent) ?@import("../../../platform/keybinding/common/keybindingResolver.zig").ResolutionResult = null,
    /// Routes printable character typing through the workbench `"type"` command
    /// (upstream `CoreEditingCommands.Type`), allowing modal extensions to
    /// override `"type"` and delegate to `"default:type"`. Returns true when a
    /// stacked `"type"` override handled the input.
    execute_type: ?*const fn (context: *anyopaque, target: *anyopaque, text: []const u8) anyerror!bool = null,
    /// Resolves a command's first keybinding for labels and menus.
    lookup: *const fn (context: *anyopaque, allocator: Allocator, command_id: []const u8) anyerror!?ResolvedKeybinding,
};
