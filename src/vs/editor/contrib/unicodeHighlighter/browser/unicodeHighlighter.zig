// Port of `src/vs/editor/contrib/unicodeHighlighter/browser/unicodeHighlighter.ts`.
// A cell underline and theme background replace the CSS box outline.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const unicode = @import("../../../common/services/unicodeTextModelHighlighter.zig");
const model = @import("../../../common/model.zig");
const async_mod = @import("../../../../base/common/async.zig");
const Token = @import("../../../../base/common/cancellation.zig").CancellationToken;
const Banner = @import("bannerController.zig").BannerController;
const Request = struct { editor: *Editor, version: u32, viewport: bool };
const Result = unicode.IUnicodeHighlightsResult;

pub const UnicodeHighlighter = struct {
    pub const ID = "editor.contrib.unicodeHighlighter";
    const Scheduler = async_mod.RunOnceScheduler(*UnicodeHighlighter);
    editor: *Editor,
    listeners: [6]?Subscription = @splat(null),
    scheduler: Scheduler,
    pending: async_mod.CancelablePromise(@This(), Request, Result) = .{},
    ids: []const u64 = &.{},
    options: model.ModelDecorationOptions,
    banner: Banner = .{},
    viewport: bool = false,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor, .scheduler = Scheduler.init(self, run, 250), .options = model.ModelDecorationOptions.init("unicode-highlight", .NeverGrowsWhenTypingAtEdges) };
        self.options.showIfCollapsed = true;
        self.options.className = "unicode-highlight";
        self.options.inlineClassName = "unicode-highlight";
        try self.banner.overlay.createOverlayWidget(editor, &self.banner);
        editor.addScrollListener(.{ .context = self, .callback = scroll });
        errdefer self.release();
        self.listeners[0] = try editor.on_will_change_model.listenSignal(self, stop);
        self.listeners[1] = try editor.on_did_change_model.listenSignal(self, bind);
        self.listeners[2] = try editor.on_did_change_model_content.listenSignal(self, changed);
        self.listeners[3] = try editor.on_did_change_configuration.listenDisposable(self, configuration);
        self.listeners[4] = try editor.on_did_change_window.listenSignal(self, bind);
        self.listeners[5] = try editor.on_did_layout_change.listenSignal(self, layout);
        try self.bind();
        return self;
    }
    fn configuration(event: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent, self: *@This()) !void {
        if (event.hasChanged(.unicodeHighlighting)) try self.bind();
    }
    fn bind(self: *@This()) !void {
        try self.stop();
        self.banner.closed = false;
        const m = self.editor.getModel() orelse return;
        self.viewport = m.isTooLargeForSyncing();
        self.options.hideInCommentTokens = !self.editor.unicode_options.includeComments;
        self.options.hideInStringTokens = !self.editor.unicode_options.includeStrings;
        if (self.editor.window_queue) |q| self.scheduler.attachWindow(q);
        try self.changed();
    }
    fn scroll(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.layout() catch {};
    }
    fn layout(self: *@This()) !void {
        if (self.viewport) try self.changed();
    }
    fn changed(self: *@This()) !void {
        self.pending.cancel();
        const m = self.editor.getModel() orelse return;
        const opts = self.editor.unicode_options;
        if (!m.mightContainNonBasicASCII() or !(opts.nonBasicASCII or opts.ambiguousCharacters or opts.invisibleCharacters)) return self.stop();
        if (self.editor.window_queue != null) self.scheduler.schedule(async_mod.nowMs(self.editor.clockIo()), null) else try self.update();
    }
    fn run(self: *@This()) void {
        self.update() catch {};
    }
    pub fn update(self: *@This()) !void {
        const m = self.editor.getModel() orelse return;
        try self.pending.start(self.editor.allocator, self.editor.window_queue, self, .{ .editor = self.editor, .version = m.getVersionId(), .viewport = self.viewport }, compute, apply);
    }
    fn compute(req: Request, a: std.mem.Allocator, token: Token) !Result {
        try token.throwIfCancellationRequested();
        const e = req.editor;
        return @import("../../../common/services/editorWebWorker.zig").computeUnicodeHighlights(a, e.clockIo(), e.model.interface(), e.unicode_options, if (req.viewport) e.visibleModelRange() else null);
    }
    fn apply(self: *@This(), req: Request, result: Result) !void {
        if (self.editor.model.getVersionId() != req.version) return;
        if (result.hasMore) {
            try self.decorate(&.{});
            const max = @max(result.nonBasicAsciiCharacterCount, result.ambiguousCharacterCount, result.invisibleCharacterCount);
            if (result.nonBasicAsciiCharacterCount == max) return self.banner.show("This document contains many non-basic ASCII unicode characters", "editor.unicodeHighlight.nonBasicASCII");
            if (result.ambiguousCharacterCount == max) return self.banner.show("This document contains many ambiguous unicode characters", "editor.unicodeHighlight.ambiguousCharacters");
            return self.banner.show("This document contains many invisible unicode characters", "editor.unicodeHighlight.invisibleCharacters");
        }
        if (self.banner.overlay.visible) try self.banner.hide();
        const a = self.editor.allocator;
        var deltas: std.ArrayList(model.ModelDeltaDecoration) = .empty;
        defer deltas.deinit(a);
        for (result.ranges) |r| {
            const opts = self.editor.unicode_options;
            const kind = try @import("../../../common/tokens/lineTokens.zig").getStandardTokenTypeAtPosition(self.editor.model.interface(), r.getStartPosition());
            if ((!opts.includeComments and kind == .Comment) or (!opts.includeStrings and kind == .String)) continue;
            try deltas.append(a, .{ .range = r, .options = &self.options });
        }
        try self.decorate(deltas.items);
    }
    fn decorate(self: *@This(), deltas: []const model.ModelDeltaDecoration) !void {
        const m = self.editor.getModel() orelse return;
        if (self.ids.len == 0 and deltas.len == 0) return;
        const ids = try m.deltaDecorations(self.ids, deltas, @intFromPtr(self.editor));
        m.getAllocator().free(self.ids);
        self.ids = ids;
    }
    fn stop(self: *@This()) !void {
        self.pending.cancel();
        self.scheduler.cancel();
        if (self.banner.overlay.visible) try self.banner.hide();
        try self.decorate(&.{});
    }
    fn release(self: *@This()) void {
        self.editor.removeScrollListener(.{ .context = self, .callback = scroll });
        self.stop() catch {};
        self.banner.overlay.dispose();
        for (self.listeners) |l| if (l) |sub| sub.dispose();
    }
    pub fn dispose(self: *@This()) void {
        self.release();
        self.editor.allocator.destroy(self);
    }
};

const hover = @import("../../hover/browser/hoverTypes.zig");
const Markdown = @import("../../hover/browser/markdownHoverParticipant.zig").MarkdownHoverParticipant;
const quick = @import("../../../../platform/quickinput/common/quickInput.zig");
const config = @import("../../../../platform/configuration/common/configuration.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const actions = @import("../../../../platform/actions/common/actions.zig");
const Argument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;
const prefix = "editor.action.unicodeHighlight.";
const show_id = prefix ++ "showExcludeOptions";
const title = "Configure Unicode Highlight Options";
pub const ShowExcludeOptionsArgs = struct {
    allocator: std.mem.Allocator,
    character: []const u8,
    reason: unicode.UnicodeHighlighterReason,
    in_comment: bool,
    in_string: bool,
};
pub const UnicodeHighlighterHoverParticipant = struct {
    editor: *Editor,
    markdown: Markdown,
    active: ?ShowExcludeOptionsArgs = null,
    pub fn interface(self: *@This()) hover.IEditorHoverParticipant {
        const rendering = self.markdown.interface();
        return .{ .context = &self.markdown, .hover_ordinal = 5, .compute_sync = computeSync, .render_hover_parts = render, .get_accessible_content = rendering.get_accessible_content, .handle_hide = rendering.handle_hide };
    }
    fn get(ctx: *anyopaque) *@This() {
        const markdown: *Markdown = @ptrCast(@alignCast(ctx));
        return @fieldParentPtr("markdown", markdown);
    }
    fn computeSync(ctx: *anyopaque, anchor: *const hover.HoverAnchor, decorations: []const model.ModelDecoration, _: hover.HoverStartSource) []const hover.IHoverPart {
        return get(ctx).parts(anchor, decorations) catch &.{};
    }
    fn parts(self: *@This(), anchor: *const hover.HoverAnchor, decorations: []const model.ModelDecoration) ![]const hover.IHoverPart {
        if (anchor.getType() != .range or !self.editor.hasModel()) return &.{};
        const a = self.markdown.parts_arena.allocator();
        const highlighter = self.editor.getInstantiatedContribution(UnicodeHighlighter) orelse return &.{};
        var items: std.ArrayList(hover.IHoverPart) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        self.active = null;
        for (decorations) |d| {
            if (!d.range.containsRange(&anchor.getRange()) or std.mem.indexOfScalar(u64, highlighter.ids, d.id) == null) continue;
            const text = try self.editor.model.getValueInRange(d.range, null);
            defer text.deinit();
            const reason = try unicode.UnicodeTextModelHighlighter.computeUnicodeHighlightReason(a, text.items, self.editor.unicode_options) orelse continue;
            const code = std.unicode.utf8Decode(text.items) catch continue;
            const label = try formatCodePointMarkdown(a, code, reason == .Invisible);
            const message = switch (reason) {
                .Invisible => try std.fmt.allocPrint(a, "The character {s} is invisible.", .{label}),
                .NonBasicAscii => try std.fmt.allocPrint(a, "The character {s} is not a basic ASCII character.", .{label}),
                .Ambiguous => |v| try std.fmt.allocPrint(a, "The character {s} could be confused with the {s}character {s}, which is more common in source code.", .{ label, if (v.confusableWith <= 127) "ASCII " else "", try formatCodePointMarkdown(a, @intCast(v.confusableWith), false) }),
            };
            if ((try seen.getOrPut(a, message)).found_existing) continue;
            const kind = try @import("../../../common/tokens/lineTokens.zig").getStandardTokenTypeAtPosition(self.editor.model.interface(), d.range.startPosition());
            self.active = .{ .allocator = self.editor.allocator, .reason = reason, .character = try a.dupe(u8, text.items), .in_comment = kind == .Comment, .in_string = kind == .String };
            try items.append(a, try self.markdown.createMarkdownHover(a, d.range, &.{message}, false, 300 + items.items.len));
        }
        return items.items;
    }
    fn formatCodePointMarkdown(a: std.mem.Allocator, code: u21, invisible: bool) ![]const u8 {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(code, &buf);
        if (invisible) return std.fmt.allocPrint(a, "\x60U+{x:0>4}\x60", .{code});
        return std.fmt.allocPrint(a, "\x60U+{x:0>4}\x60 \"\x60{s}\x60\"", .{ code, buf[0..n] });
    }
    fn render(ctx: *anyopaque, rc: *const hover.IEditorHoverRenderContext, items: []const hover.IHoverPart) ![]const hover.IRenderedHoverPart {
        const self = get(ctx);
        if (items.len != 0 and self.active != null) _ = rc.status_bar.add_action(rc.status_bar.context, .{ .label = "Adjust settings", .command_id = show_id, .run_context = self, .run = adjust });
        return self.markdown.interface().render_hover_parts.?(ctx, rc, items);
    }
    fn adjust(ctx: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        const services = self.editor.contribution_services orelse return;
        const args = self.active orelse return;
        services.invokeFunction(showExcludeOptions, .{args}) catch {};
    }
};
const Pick = struct {
    arena: std.heap.ArenaAllocator,
    service: config.IConfigurationService,
    char: []const u8,
    fn destroy(self: *@This()) void {
        const a = self.arena.child_allocator;
        self.arena.deinit();
        a.destroy(self);
    }
    fn selected(ctx: *anyopaque, choice: ?*const quick.Item) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        defer self.destroy();
        const id = (choice orelse return).id;
        const locale = std.mem.startsWith(u8, id, "locale:");
        if (!locale and !std.mem.eql(u8, id, "character")) return self.service.updateValue(id, .{ .bool = false }, .USER);
        const key = if (locale) "editor.unicodeHighlight.allowedLocales" else "editor.unicodeHighlight.allowedCharacters";
        const a = self.arena.allocator();
        var values: std.json.ObjectMap = .empty;
        if (self.service.getValue(key)) |v| if (v.* == .object) {
            var it = v.object.iterator();
            while (it.next()) |entry| try values.put(a, entry.key_ptr.*, entry.value_ptr.*);
        };
        try values.put(a, if (locale) id["locale:".len..] else self.char, .{ .bool = true });
        try self.service.updateValue(key, .{ .object = values }, .USER);
    }
};
fn showExcludeOptions(accessor: Accessor, args: ShowExcludeOptionsArgs) !void {
    const quick_input = try accessor.get(quick.quick_input_service_id);
    const service = try accessor.get(config.configuration_service_id);
    const pick = try args.allocator.create(Pick);
    pick.* = .{ .arena = .init(args.allocator), .service = service.*, .char = "" };
    errdefer pick.destroy();
    const a = pick.arena.allocator();
    pick.char = try a.dupe(u8, args.character);
    var items: std.ArrayList(quick.QuickPickItem) = .empty;
    if (args.reason == .Ambiguous) for (args.reason.Ambiguous.notAmbiguousInLocales) |locale| {
        try items.append(a, .{ .item = .{ .id = try std.fmt.allocPrint(a, "locale:{s}", .{locale}), .label = try std.fmt.allocPrint(a, "Allow unicode characters that are more common in the language \"{s}\".", .{locale}) } });
    };
    const code = try std.unicode.utf8Decode(pick.char);
    const label = if (args.reason == .Invisible) try std.fmt.allocPrint(a, "Exclude U+{x:0>4} (invisible character) from being highlighted", .{code}) else try std.fmt.allocPrint(a, "Exclude U+{x:0>4} \"{s}\" from being highlighted", .{ code, pick.char });
    try items.append(a, .{ .item = .{ .id = "character", .label = label } });
    if (args.in_comment or args.in_string) try items.append(a, .{ .item = if (args.in_comment) .{ .id = "editor.unicodeHighlight.includeComments", .label = "Disable highlighting in comments" } else .{ .id = "editor.unicodeHighlight.includeStrings", .label = "Disable highlighting in strings" } });
    const kind = switch (args.reason) {
        .Ambiguous => @as(usize, 0),
        .Invisible => 1,
        .NonBasicAscii => 2,
    };
    try items.append(a, .{ .item = .{ .id = disable_keys[kind], .label = editor_actions[kind].command.title } });
    try quick_input.pick(items.items, .{ .placeholder = title }, Pick.selected, pick);
}
const disable_keys = [_][]const u8{ "editor.unicodeHighlight.ambiguousCharacters", "editor.unicodeHighlight.invisibleCharacters", "editor.unicodeHighlight.nonBasicASCII" };
fn disable(comptime index: usize, comptime suffix: []const u8, comptime label: []const u8) actions.Action2 {
    return .{ .command = .{ .id = prefix ++ suffix, .title = label }, .context = @constCast(&{}), .run_fn = struct {
        fn run(_: *anyopaque, accessor: Accessor) !void {
            try (try accessor.get(config.configuration_service_id)).updateValue(disable_keys[index], .{ .bool = false }, .USER);
        }
    }.run };
}
pub const editor_actions = [_]actions.Action2{
    disable(0, "disableHighlightingOfAmbiguousCharacters", "Disable highlighting of ambiguous characters"),
    disable(1, "disableHighlightingOfInvisibleCharacters", "Disable highlighting of invisible characters"),
    disable(2, "disableHighlightingOfNonBasicAsciiCharacters", "Disable highlighting of non-basic ASCII characters"),
    .{ .command = .{ .id = show_id, .title = "Show Exclude Options" }, .context = @constCast(&{}), .run_fn = struct {
        fn run(_: *anyopaque, _: Accessor) !void {
            return error.InvalidArgument;
        }
    }.run, .run_with_argument_fn = struct {
        fn run(_: *anyopaque, accessor: Accessor, arg: Argument) !void {
            try showExcludeOptions(accessor, (arg.as(ShowExcludeOptionsArgs) orelse return error.InvalidArgument).*);
        }
    }.run },
};
