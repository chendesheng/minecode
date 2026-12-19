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
const URI = @import("../../../../base/common/uri.zig").URI;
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
    pub fn interface(self: *@This()) hover.IEditorHoverParticipant {
        const rendering = self.markdown.interface();
        return .{ .context = &self.markdown, .hover_ordinal = 5, .compute_sync = computeSync, .render_hover_parts = rendering.render_hover_parts, .get_accessible_content = rendering.get_accessible_content, .handle_hide = rendering.handle_hide };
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
        for (decorations) |d| {
            if (!d.range.containsRange(&anchor.getRange()) or std.mem.indexOfScalar(u64, highlighter.ids, d.id) == null) continue;
            const text = try self.editor.model.getValueInRange(d.range, null);
            defer text.deinit();
            const reason = try unicode.UnicodeTextModelHighlighter.computeUnicodeHighlightReason(a, text.items, self.editor.unicode_options) orelse continue;
            const code = std.unicode.utf8Decode(text.items) catch continue;
            const label = try formatCodePointMarkdown(a, code, reason == .Invisible);
            const reason_text = switch (reason) {
                .Invisible => try std.fmt.allocPrint(a, "The character {s} is invisible.", .{label}),
                .NonBasicAscii => try std.fmt.allocPrint(a, "The character {s} is not a basic ASCII character.", .{label}),
                .Ambiguous => |v| try std.fmt.allocPrint(a, "The character {s} could be confused with the {s}character {s}, which is more common in source code.", .{ label, if (v.confusableWith <= 127) "ASCII " else "", try formatCodePointMarkdown(a, @intCast(v.confusableWith), false) }),
            };
            if ((try seen.getOrPut(a, reason_text)).found_existing) continue;
            const kind = try @import("../../../common/tokens/lineTokens.zig").getStandardTokenTypeAtPosition(self.editor.model.interface(), d.range.startPosition());
            const target = try commandTarget(a, code, reason, kind == .Comment, kind == .String);
            const message = try std.fmt.allocPrint(a, "{s} [Adjust settings]({s})", .{ reason_text, target });
            try items.append(a, try self.markdown.createMarkdownHoverWithTrust(a, d.range, &.{message}, false, 300 + items.items.len, true));
        }
        return items.items;
    }
    fn formatCodePointMarkdown(a: std.mem.Allocator, code: u21, invisible: bool) ![]const u8 {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(code, &buf);
        if (invisible) return std.fmt.allocPrint(a, "\x60U+{x:0>4}\x60", .{code});
        return std.fmt.allocPrint(a, "\x60U+{x:0>4}\x60 \"\x60{s}\x60\"", .{ code, buf[0..n] });
    }
};

fn commandTarget(a: std.mem.Allocator, code: u21, reason: unicode.UnicodeHighlighterReason, in_comment: bool, in_string: bool) ![]const u8 {
    var args_object: std.json.ObjectMap = .empty;
    try args_object.put(a, "codePoint", .{ .integer = @intCast(code) });
    var reason_object: std.json.ObjectMap = .empty;
    switch (reason) {
        .Ambiguous => |amb| {
            try reason_object.put(a, "kind", .{ .integer = @backingInt(unicode.UnicodeHighlighterReasonKind.Ambiguous) });
            var buf: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(@intCast(amb.confusableWith), &buf);
            try reason_object.put(a, "confusableWith", .{ .string = try a.dupe(u8, buf[0..len]) });
            var locales: std.json.Array = .init(a);
            for (amb.notAmbiguousInLocales) |locale| try locales.append(.{ .string = locale });
            try reason_object.put(a, "notAmbiguousInLocales", .{ .array = locales });
        },
        .Invisible => try reason_object.put(a, "kind", .{ .integer = @backingInt(unicode.UnicodeHighlighterReasonKind.Invisible) }),
        .NonBasicAscii => try reason_object.put(a, "kind", .{ .integer = @backingInt(unicode.UnicodeHighlighterReasonKind.NonBasicAscii) }),
    }
    try args_object.put(a, "reason", .{ .object = reason_object });
    try args_object.put(a, "inComment", .{ .bool = in_comment });
    try args_object.put(a, "inString", .{ .bool = in_string });
    var args: std.json.Array = .init(a);
    try args.append(.{ .object = args_object });
    const json = try std.json.Stringify.valueAlloc(a, std.json.Value{ .array = args }, .{});
    var uri = try URI.from(a, .{ .scheme = "command", .path = show_id, .query = json }, true);
    defer uri.deinit();
    return try uri.toStringEncoded(a);
}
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
            if (arg.as(ShowExcludeOptionsArgs)) |args| return showExcludeOptions(accessor, args.*);
            try showExcludeOptionsFromJson(accessor, arg);
        }
    }.run },
};

const instantiation_mod = @import("../../../../platform/instantiation/common/instantiationService.zig");

fn showExcludeOptionsFromJson(accessor: Accessor, argument: Argument) !void {
    const values = argument.jsonArguments() orelse return error.InvalidArgument;
    if (values.len == 0 or values[0] != .object) return error.InvalidArgument;
    const instantiation = try accessor.get(instantiation_mod.instantiation_service_id);
    const allocator = instantiation.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const object = values[0].object;
    const code_point = object.get("codePoint") orelse return error.InvalidArgument;
    if (code_point != .integer) return error.InvalidArgument;
    const code = std.math.cast(u21, code_point.integer) orelse return error.InvalidArgument;
    var char_buf: [4]u8 = undefined;
    const char_len = try std.unicode.utf8Encode(code, &char_buf);
    const character = try a.dupe(u8, char_buf[0..char_len]);

    const reason_value = object.get("reason") orelse return error.InvalidArgument;
    if (reason_value != .object) return error.InvalidArgument;
    const reason_object = reason_value.object;
    const kind_value = reason_object.get("kind") orelse return error.InvalidArgument;
    if (kind_value != .integer) return error.InvalidArgument;
    var reason: unicode.UnicodeHighlighterReason = undefined;
    if (kind_value.integer == @backingInt(unicode.UnicodeHighlighterReasonKind.Ambiguous)) {
        const confusable_value = reason_object.get("confusableWith") orelse return error.InvalidArgument;
        const confusable: u21 = switch (confusable_value) {
            .string => |text| blk: {
                if (text.len == 0) return error.InvalidArgument;
                const length = std.unicode.utf8ByteSequenceLength(text[0]) catch return error.InvalidArgument;
                if (length > text.len) return error.InvalidArgument;
                break :blk try std.unicode.utf8Decode(text[0..length]);
            },
            .integer => |value| std.math.cast(u21, value) orelse return error.InvalidArgument,
            else => return error.InvalidArgument,
        };
        var locales: std.ArrayList([]const u8) = .empty;
        if (reason_object.get("notAmbiguousInLocales")) |locales_value| {
            if (locales_value != .array) return error.InvalidArgument;
            for (locales_value.array.items) |item| {
                if (item != .string) return error.InvalidArgument;
                try locales.append(a, item.string);
            }
        }
        reason = .{ .Ambiguous = .{
            .confusableWith = confusable,
            .notAmbiguousInLocales = try locales.toOwnedSlice(a),
        } };
    } else if (kind_value.integer == @backingInt(unicode.UnicodeHighlighterReasonKind.Invisible)) {
        reason = .{ .Invisible = {} };
    } else if (kind_value.integer == @backingInt(unicode.UnicodeHighlighterReasonKind.NonBasicAscii)) {
        reason = .{ .NonBasicAscii = {} };
    } else return error.InvalidArgument;

    const in_comment = switch (object.get("inComment") orelse return error.InvalidArgument) {
        .bool => |value| value,
        else => return error.InvalidArgument,
    };
    const in_string = switch (object.get("inString") orelse return error.InvalidArgument) {
        .bool => |value| value,
        else => return error.InvalidArgument,
    };
    try showExcludeOptions(accessor, .{
        .allocator = allocator,
        .character = character,
        .reason = reason,
        .in_comment = in_comment,
        .in_string = in_string,
    });
}
