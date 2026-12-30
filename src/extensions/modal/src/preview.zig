// Minecode's native Helix and Vim extensions share these non-text bindings.
// The workbench resolves chords against the focused surface. No empty group or preview
// supplies a synthetic ITextEditor or borrows the Markdown source's cursor.
const std = @import("std");
const api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const adapter = @import("../../../vs/workbench/api/browser/modalHostAdapter.zig");
const command_line = @import("../../../vs/editor/contrib/modal/common/commandLine.zig");
const CommandLine = command_line.CommandLine;
const Engine = command_line.Engine;

const keymap = @import("../../../vs/editor/contrib/modal/common/keymap.zig");
const contextkey = @import("../../../vs/platform/contextkey/common/contextkey.zig");
const Binding = struct { []const u8, []const u8 };
pub const when_focused = "(markdownPreviewFocus || imagePreviewFocus) && !inputFocus && !webviewFindWidgetFocused";
pub const helix_workbench_when = "helix.active && (" ++ when_focused ++ " || (activeEditorGroupEmpty && emptyEditorGroupFocus && !inputFocus))";
const common = [_]Binding{
    .{ "g w", "minecode.action.focusHints" },
    .{ keymap.ctrl(keymap.control.backward), "workbench.action.navigateBack" },
    .{ keymap.ctrl(keymap.control.forward), "workbench.action.navigateForward" },
};

const scroll = [_]Binding{
    .{ "j", "scrollDown" },
    .{ "k", "scrollUp" },
    .{ keymap.ctrl(keymap.control.half_down), "halfPageDown" },
    .{ keymap.ctrl(keymap.control.half_up), "halfPageUp" },
    .{ keymap.ctrl(keymap.control.page_down), "pageDown" },
    .{ keymap.ctrl(keymap.control.page_up), "pageUp" },
    .{ "g g", "scrollToTop" },
};

pub fn bind(ctx: *const api.IExtensionContext, key: []const u8, command: []const u8, when: []const u8) !void {
    const bindings = ctx.keybindings orelse return;
    ctx.disposables.add(try bindings.register(.{ .key = key, .command = command, .when = when }));
}

pub const Preview = struct {
    engine: Engine,
    window: api.IWindowService,
    commands: api.ICommandService,
    status: api.IStatusEntry,
    active: ?api.IContextKey = null,
    prompt: CommandLine,
    editing: bool = false,
    keys: ?api.IContextKeyService,
    bindings: ?api.IKeybindingService,
    focus_listener: ?usize = null,
    dispatch_listener: ?usize = null,
    count_key: ?api.IContextKey = null,
    count: u32 = 0,
    appended_digit: bool = false,

    pub fn init(engine: Engine, ctx: *const api.IExtensionContext, status: api.IStatusEntry) Preview {
        return .{
            .engine = engine,
            .keys = ctx.context_keys,
            .bindings = ctx.keybindings,
            .window = ctx.window,
            .commands = ctx.commands,
            .status = status,
            .prompt = CommandLine.init(ctx.allocator),
        };
    }

    pub fn register(self: *Preview, comptime engine: Engine, ctx: *const api.IExtensionContext) !void {
        @setEvalBranchQuota(10000);
        const prefix = @tagName(engine) ++ ".";
        if (ctx.context_keys) |keys| {
            self.active = try keys.createKey(prefix ++ "active", .{ .boolean = false });
            self.active.?.set(.{ .boolean = true });
            self.count_key = try keys.createKey("previewScrollCount", .{ .number = 0 });
            self.focus_listener = try keys.listen(.{ .context = self, .callback = focusChanged });
        }
        if (self.bindings) |bindings| {
            if (bindings.on_did_dispatch) |event| self.dispatch_listener = try event.listen(self, didDispatch);
        }
        const when = prefix ++ "active && " ++ when_focused;
        inline for (.{ .{ "previewCommandLine", begin }, .{ "nextTab", next }, .{ "previousTab", previous }, .{ "closeGroup", close } }) |item| {
            ctx.disposables.add(try ctx.commands.register(prefix ++ item[0], "", .{ .context = self, .run = item[1], .show_in_palette = false }));
        }
        const bindings = ctx.keybindings orelse return;
        ctx.disposables.add(try ctx.commands.register(prefix ++ "previewCount", "", .{ .context = self, .run = clear, .run_with_argument = digit, .show_in_palette = false }));
        var rules: std.ArrayList(api.KeybindingRule) = .empty;
        defer rules.deinit(ctx.allocator);
        const workbench_when = if (engine == .helix) helix_workbench_when else when;
        try rules.append(ctx.allocator, .{ .key = "shift+;", .command = prefix ++ "previewCommandLine", .when = workbench_when });
        inline for (comptime keymap.tabBindings(engine)) |tab| {
            try rules.append(ctx.allocator, .{ .key = "g " ++ (comptime keymap.key(tab[0])), .command = prefix ++ (if (tab[1] == 1) "nextTab" else "previousTab"), .when = when });
        }
        for (common) |item| try rules.append(ctx.allocator, .{
            .key = item[0],
            .command = item[1],
            .when = workbench_when,
            .args = if (engine == .helix and std.mem.eql(u8, item[1], "minecode.action.focusHints")) .{ .string = "select" } else null,
        });
        inline for ("0123456789") |ch| {
            const name = &[_]u8{ch};
            try rules.append(ctx.allocator, .{
                .key = name,
                .command = prefix ++ "previewCount",
                .args = .{ .string = name },
                .when = if (ch == '0') when ++ " && previewScrollCount" else when,
            });
        }
        try rules.append(ctx.allocator, .{ .key = "escape", .command = prefix ++ "previewCount", .when = when ++ " && previewScrollCount" });
        inline for (.{ .{ "markdownPreviewFocus", "markdown.preview." }, .{ "imagePreviewFocus", "imagePreview." } }) |surface| {
            const focus = prefix ++ "active && " ++ surface[0] ++ " && !inputFocus && !webviewFindWidgetFocused";
            inline for (scroll) |item| try rules.append(ctx.allocator, .{ .key = item[0], .command = surface[1] ++ item[1], .when = focus });
            try rules.append(ctx.allocator, .{ .key = comptime if (engine == .helix) "g " ++ keymap.key(keymap.helix_end) else keymap.key(keymap.vim_end), .command = surface[1] ++ "scrollToBottom", .when = focus });
            if (engine == .vim) {
                try rules.append(ctx.allocator, .{ .key = comptime keymap.ctrl(keymap.control.vim_down), .command = surface[1] ++ "scrollDown", .when = focus });
                try rules.append(ctx.allocator, .{ .key = comptime keymap.ctrl(keymap.control.vim_up), .command = surface[1] ++ "scrollUp", .when = focus });
            }
        }
        const image = prefix ++ "active && imagePreviewFocus && !inputFocus && !webviewFindWidgetFocused";
        try rules.append(ctx.allocator, .{ .key = "h", .command = "imagePreview.scrollLeft", .when = image });
        try rules.append(ctx.allocator, .{ .key = "l", .command = "imagePreview.scrollRight", .when = image });
        inline for (.{ (comptime keymap.ctrl(keymap.control.window)) ++ " ", "space w " }, 0..) |leader, index| {
            if (engine == .vim and index == 1) continue;
            inline for (comptime keymap.windowBindings(engine)) |item| {
                const action = item[1];
                const command = comptime switch (action) {
                    .wclose => prefix ++ "closeGroup",
                    .transpose_view => "helix.transpose_view",
                    else => action.command().?,
                };
                try rules.append(ctx.allocator, .{ .key = leader ++ (comptime keymap.key(item[0])), .command = command, .when = workbench_when });
                if (engine == .helix and comptime std.ascii.isLower(@intCast(item[0]))) {
                    try rules.append(ctx.allocator, .{ .key = leader ++ "ctrl+" ++ (comptime keymap.key(item[0])), .command = command, .when = workbench_when });
                }
            }
        }
        ctx.disposables.add(try bindings.registerMany(ctx.allocator, rules.items));
    }

    fn focusChanged(event: contextkey.ContextKeyChangeEvent, ctx: *anyopaque) !void {
        const self = from(ctx);
        const empty_changed = self.engine == .helix and event.affectsSome(&.{"emptyEditorGroupFocus"});
        if (!empty_changed and !event.affectsSome(&.{ "markdownPreviewFocus", "imagePreviewFocus" })) return;
        if (empty_changed and self.keys.?.contextMatchesRules(&.{ .Defined = "emptyEditorGroupFocus" })) return;
        if (self.keys.?.contextMatchesRules(&.{ .Defined = "markdownPreviewFocus" }) or
            self.keys.?.contextMatchesRules(&.{ .Defined = "imagePreviewFocus" })) return;
        self.clearCount();
        if (self.bindings) |bindings| if (bindings.cancel_chord_fn) |cancel_chord| cancel_chord(bindings.context);
    }

    fn digit(ctx: *anyopaque, argument: api.CommandArgument) !void {
        const name = adapter.keyNameFromArgument(argument) orelse return;
        if (name.len != 1 or !std.ascii.isDigit(name[0])) return;
        const self = from(ctx);
        self.count = self.count *| 10 +| (name[0] - '0');
        self.appended_digit = true;
        if (self.count_key) |key| key.set(.{ .number = @floatFromInt(self.count) });
        var buffer: [16]u8 = undefined;
        self.status.setText(try std.fmt.bufPrint(&buffer, "{d}", .{self.count}));
    }

    fn didDispatch(_: void, self: *Preview) !void {
        if (!self.appended_digit) self.clearCount();
        self.appended_digit = false;
    }

    fn clear(ctx: *anyopaque) !void {
        from(ctx).clearCount();
    }

    fn clearCount(self: *Preview) void {
        if (self.count == 0) return;
        self.count = 0;
        self.appended_digit = false;
        if (self.count_key) |key| key.reset();
        if (!self.editing) self.status.setText("");
    }

    pub fn deinit(self: *Preview) void {
        if (self.focus_listener) |id| self.keys.?.unlisten(id);
        if (self.dispatch_listener) |id| self.bindings.?.on_did_dispatch.?.unlisten(id);
        self.cancel();
        if (self.count_key) |key| key.dispose();
        self.prompt.input.deinit();
        if (self.active) |key| {
            key.reset();
            key.dispose();
        }
    }

    fn from(context: *anyopaque) *Preview {
        return @ptrCast(@alignCast(context));
    }

    fn next(context: *anyopaque) !void {
        try from(context).window.switchTab(1);
    }
    fn previous(context: *anyopaque) !void {
        try from(context).window.switchTab(-1);
    }
    fn close(context: *anyopaque) !void {
        try from(context).window.closeActiveGroup();
    }

    fn begin(context: *anyopaque) !void {
        const self = from(context);
        if (self.editing) return;
        self.prompt.begin();
        self.editing = true;
        self.show();
    }

    fn show(self: *Preview) void {
        self.status.setInput(if (self.engine == .vim) "-- NORMAL -- :" else "NOR :", &self.prompt.input);
    }

    pub fn cancel(self: *Preview) void {
        self.clearCount();
        if (!self.editing) return;
        self.editing = false;
        self.prompt.input.focused = false;
        self.status.setText("");
    }

    pub fn handleKey(self: *Preview, event: *const api.KeyInputEvent) !void {
        switch (self.prompt.handleKey(event, self.engine)) {
            .editing => self.show(),
            .cancel => self.cancel(),
            .accept => {
                // Restore focus before executing a command that may replace
                // the tab or synchronously dispose the preview.
                self.cancel();
                const command = std.mem.trim(u8, self.prompt.input.getValue(), " \t");
                if (command.len == 0) return;
                const result = try CommandLine.executeWorkbench(command, self.engine, adapter.window(self.window), adapter.commands(self.commands));
                if (result == .unhandled) {
                    const empty = if (self.keys) |keys| keys.contextMatchesRules(&.{ .Defined = "activeEditorGroupEmpty" }) else false;
                    self.window.setMessage(if (empty) "Helix: command unavailable without an editor" else "Command unavailable in a file preview");
                }
            },
        }
    }
};
