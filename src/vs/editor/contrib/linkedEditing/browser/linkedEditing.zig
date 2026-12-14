// Port of `src/vs/editor/contrib/linkedEditing/browser/linkedEditing.ts`.
// UTF-8 common prefixes and suffixes are trimmed at code point boundaries.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const debounce = @import("../../../common/services/languageFeatureDebounce.zig");
const async_mod = @import("../../../../base/common/async.zig");
const strings = @import("../../../../base/common/strings.zig");
const languages = @import("../../../common/languages.zig");
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const browser = @import("../../../browser/editorBrowser.zig");
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Token = @import("../../../../base/common/cancellation.zig").CancellationToken;
const Registry = @import("../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(languages.LinkedEditingRangeProvider);
const Response = languages.LinkedEditingRanges;
const RegExp = @import("regexp").RegExp;
const Request = struct { registry: *Registry, model: *TextModel, position: Position, version: u32, started: i64 = 0 };

fn getLinkedEditingRanges(req: Request, a: std.mem.Allocator, token: Token) !?Response {
    for (try req.registry.orderedWithSelectors(a, req.model, false)) |entry| {
        try token.throwIfCancellationRequested();
        if (!req.registry.hasRegistration(entry.registration_time)) continue;
        const p = entry.provider;
        if (p.provide_linked_editing_ranges(p.context, a, req.model.interface(), req.position, token) catch continue) |result| if (result.ranges.len != 0) return result;
    }
    return null;
}

pub const LinkedEditingContribution = struct {
    pub const ID = "editor.contrib.linkedEditing";
    const Scheduler = async_mod.RunOnceScheduler(*LinkedEditingContribution);
    editor: *Editor,
    debounce_info: ?debounce.IFeatureDebounceInformation = null,
    debounce_model: ?debounce.ModelRef = null,
    listeners: [9]?Subscription = @splat(null),
    provider: ?Subscription = null,
    enabled: bool = false,
    decorations: @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDecorationsCollection,
    update: Scheduler,
    sync: Scheduler,
    pending: async_mod.CancelablePromise(@This(), Request, ?Response) = .{},
    position: ?Position = null,
    version: u32 = 0,
    pattern: ?RegExp = null,
    ignore_change: bool = false,
    debounce_duration: ?i64 = null,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        self.* = .{ .editor = editor, .decorations = editor.createDecorationsCollection(), .update = Scheduler.init(self, runUpdate, 50), .sync = Scheduler.init(self, runSync, 0) };
        errdefer self.dispose();
        self.listeners[0] = try editor.on_will_change_model.listenSignal(self, clearRanges);
        self.listeners[1] = try editor.on_did_change_model.listenSignal(self, reinitialize);
        self.listeners[2] = try editor.on_did_change_model_language.listenSignal(self, reinitialize);
        self.listeners[3] = try editor.on_did_change_language_features.listenSignal(self, bind);
        self.listeners[4] = try editor.on_did_change_configuration.listenDisposable(self, configuration);
        self.listeners[5] = try editor.on_did_change_cursor_position.listenSignal(self, trigger);
        self.listeners[6] = try editor.on_did_change_model_content.listenDisposable(self, content);
        self.listeners[7] = try editor.on_did_change_window.listenSignal(self, bind);
        self.listeners[8] = try editor.on_did_change_contribution_services.listenSignal(self, reinitialize);
        try self.bind();
        return self;
    }
    fn configuration(event: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent, self: *@This()) !void {
        if (event.hasChanged(.linkedEditing) or event.hasChanged(.renameOnType)) try self.reinitialize();
    }
    fn bind(self: *@This()) !void {
        if (self.provider) |sub| sub.dispose();
        self.provider = null;
        if (self.editor.language_features) |f| self.provider = try f.linked_editing_range_provider.on_did_change.listenSignal(self, reinitialize);
        if (self.editor.window_queue) |q| {
            self.update.attachWindow(q);
            self.sync.attachWindow(q);
        }
        try self.reinitialize();
    }
    fn reinitialize(self: *@This()) !void {
        if (self.debounce_model) |ref| ref.deinit(self.editor.allocator);
        self.debounce_model = null;
        self.debounce_info = null;
        try self.clearRanges();
        const e = self.editor;
        self.enabled = e.hasModel() and (e.contribution_options.linked_editing or e.contribution_options.rename_on_type) and e.language_features != null and e.language_features.?.linked_editing_range_provider.has(e.model);
        if (!self.enabled) return;
        if (e.contribution_services) |services| {
            if (services.invokeFunction(debounce.getService, .{})) |service| {
                const registry = &e.language_features.?.linked_editing_range_provider;
                self.debounce_model = try debounce.ModelRef.fromRegistry(e.allocator, registry, e.model);
                self.debounce_info = try service.for_(@intFromPtr(registry), "Linked Editing", .{ .max = 200 });
            } else |_| {}
        }
        try self.updateRanges(false);
    }
    fn trigger(self: *@This()) !void {
        if (!self.enabled) return;
        if (self.editor.window_queue != null) self.update.schedule(async_mod.nowMs(self.editor.clockIo()), self.debounce_duration orelse if (self.debounce_info) |info| @as(i64, @intFromFloat(info.get(self.debounce_model.?))) else self.update.delay_ms) else try self.updateRanges(false);
    }
    fn content(event: @import("../../../common/textModelEvents.zig").InternalModelContentChangeEvent, self: *@This()) !void {
        if (self.ignore_change or !self.enabled) return;
        if (self.decorations.getRange(0)) |reference| {
            for (event.contentChangedEvent.changes.items) |change| if (reference.intersectRanges(&change.range) == null) return self.trigger();
            self.version = self.editor.model.getVersionId();
            if (self.editor.window_queue != null) self.sync.schedule(async_mod.nowMs(self.editor.clockIo()), 0) else try self.syncRanges();
            return;
        }
        try self.trigger();
    }
    fn runUpdate(self: *@This()) void {
        self.updateRanges(false) catch {};
    }
    fn runSync(self: *@This()) void {
        self.syncRanges() catch {};
    }
    pub fn setDebounceDuration(self: *@This(), ms: i64) void {
        self.debounce_duration = ms;
    }
    pub fn updateRanges(self: *@This(), force: bool) !void {
        const e = self.editor;
        if (!e.hasModel() or (!self.enabled and !force) or e.cursorCount() > 1) return self.clearRanges();
        const f = e.language_features orelse return self.clearRanges();
        const pos = e.getSelection().getPosition();
        const version = e.model.getVersionId();
        const inside = if (self.decorations.getRange(0)) |r| r.containsPosition(&pos) else false;
        if (self.position) |old| if (self.version == version and (pos.equals(old) or inside)) return;
        if (!inside) try self.clearRanges();
        self.position = pos;
        self.version = version;
        try self.pending.start(e.allocator, e.window_queue, self, .{ .registry = &f.linked_editing_range_provider, .model = e.model, .version = version, .position = pos, .started = async_mod.nowMs(e.clockIo()) }, getLinkedEditingRanges, accept);
    }
    fn setVisible(self: *@This(), value: bool) void {
        if (self.editor.linked_editing_visible == value) return;
        self.editor.linked_editing_visible = value;
        self.editor.on_did_change_linked_editing.fire(value) catch {};
    }
    fn accept(self: *@This(), req: Request, response: ?Response) !void {
        if (req.model != self.editor.getModel() or req.model.getVersionId() != req.version) return;
        try self.recordDuration(req.started);
        const data = response orelse return self.clearRanges();
        const primary = for (data.ranges, 0..) |r, i| {
            if (r.containsPosition(&req.position)) break i;
        } else return self.clearRanges();
        const d = try self.editor.allocator.alloc(browser.Decoration, data.ranges.len);
        defer self.editor.allocator.free(d);
        for (data.ranges, 0..) |r, i| d[if (i == primary) 0 else if (i < primary) i + 1 else i] = .{ .kind = .linked_editing, .range = r };
        if (self.pattern) |*p| p.deinit();
        self.pattern = null;
        if (data.word_pattern) |source| self.pattern = try RegExp.init(source, .{ .ignore_case = data.ignore_case });
        self.sync.cancel();
        try self.decorations.set(d);
        self.setVisible(true);
    }
    pub fn syncRanges(self: *@This()) !void {
        const e = self.editor;
        const r = self.decorations.getRange(0) orelse return self.clearRanges();
        if (r.startLineNumber != r.endLineNumber or e.read_only) return self.clearRanges();
        const text = try e.model.getValueInRange(r, null);
        defer text.deinit();
        var lang = e.language_config_service.interface().getLanguageConfiguration(e.languageId());
        const pattern = self.pattern orelse lang.getWordDefinition();
        if (text.items.len != 0) {
            const match = pattern.search(text.items) orelse return self.clearRanges();
            defer match.deinit();
            if (match.length() != text.items.len) return self.clearRanges();
        }
        var edits: std.ArrayList(browser.TextEdit) = .empty;
        defer edits.deinit(e.allocator);
        for (1..self.decorations.ids.len) |i| {
            var range = self.decorations.getRange(i) orelse continue;
            var replacement = text.items;
            if (range.startLineNumber == range.endLineNumber) {
                const old = try e.model.getValueInRange(range, null);
                defer old.deinit();
                var prefix = strings.commonPrefixLength(old.items, replacement);
                while (prefix != 0 and prefix < replacement.len and replacement[prefix] & 0xc0 == 0x80) prefix -= 1;
                var suffix = strings.commonSuffixLength(old.items[prefix..], replacement[prefix..]);
                while (suffix != 0 and replacement[replacement.len - suffix] & 0xc0 == 0x80) suffix -= 1;
                range.startColumn += prefix;
                range.endColumn -= suffix;
                replacement = replacement[prefix .. replacement.len - suffix];
                if (range.startColumn == range.endColumn and replacement.len == 0) continue;
            }
            try edits.append(e.allocator, .{ .range = range, .text = replacement });
        }
        if (edits.items.len == 0) return;
        self.ignore_change = true;
        defer self.ignore_change = false;
        const prev = e.prev_edit_operation_type;
        defer e.prev_edit_operation_type = prev;
        e.model.popStackElement();
        try e.executeEdits(edits.items);
    }
    pub fn clearRanges(self: *@This()) !void {
        self.pending.cancel();
        self.position = null;
        self.update.cancel();
        self.sync.cancel();
        self.setVisible(false);
        if (self.pattern) |*p| p.deinit();
        self.pattern = null;
        try self.decorations.clear();
    }
    fn recordDuration(self: *@This(), started: i64) !void {
        if (self.debounce_info) |info| {
            const elapsed = @max(0, async_mod.nowMs(self.editor.clockIo()) - started);
            _ = try info.update(self.debounce_model.?, @floatFromInt(elapsed));
        }
    }
    pub fn dispose(self: *@This()) void {
        if (self.debounce_model) |ref| ref.deinit(self.editor.allocator);
        if (self.provider) |sub| sub.dispose();
        for (self.listeners) |l| if (l) |sub| sub.dispose();
        self.clearRanges() catch {};
        self.editor.allocator.destroy(self);
    }
};

const command = @import("../../../browser/editorExtensions.zig").EditorCommand;
const keys = @import("../../../../base/common/keyCodes.zig");
const context = @import("../../../../platform/contextkey/common/contextkey.zig");
const weight = @backingInt(@import("../../../../platform/keybinding/common/keybindingsRegistry.zig").KeybindingWeight.EditorContrib);
const focus = context.Expr{ .Defined = "editorTextFocus" };
const visible = context.Expr{ .Defined = "LinkedEditingInputVisible" };
const can_start = context.Expr{ .And = @constCast(&[_]*const context.Expr{ &command.writable, &.{ .Defined = "editorHasRenameProvider" } }) };
fn start(editor: browser.ICodeEditor) !void {
    if (editor.getContribution(LinkedEditingContribution)) |c| try c.updateRanges(true);
}
fn cancel(editor: browser.ICodeEditor) !void {
    if (editor.getContribution(LinkedEditingContribution)) |c| try c.clearRanges();
}
pub const editor_actions = blk: {
    var a = command.action(.{ .id = "editor.action.linkedEditing", .title = "Start Linked Editing", .precondition = &can_start }, true, start);
    a.keybindings = &.{.{ .id = "editor.action.linkedEditing", .weight = weight, .when = &focus, .bindings = .{ .primary = keys.KeyMod.CtrlCmd | keys.KeyMod.Shift | @backingInt(keys.KeyCode.F2) } }};
    var b = command.action(.{ .id = "cancelLinkedEditingInput", .title = "Cancel Linked Editing", .precondition = &visible }, false, cancel);
    b.f1 = false;
    b.keybindings = &.{.{ .id = "cancelLinkedEditingInput", .weight = weight + 99, .when = &focus, .bindings = .{ .primary = @backingInt(keys.KeyCode.Escape), .secondary = &.{keys.KeyMod.Shift | @backingInt(keys.KeyCode.Escape)} } }};
    break :blk [_]@import("../../../../platform/actions/common/actions.zig").Action2{ a, b };
};

/// The caller retains the model and the request arena for the command result.
pub const ExecuteLinkedEditingArgs = struct {
    model: *TextModel,
    position: Position,
    arena: std.mem.Allocator,
    result: *?Response,
};
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Argument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;
pub const execute_provider_action: @import("../../../../platform/actions/common/actions.zig").Action2 = .{
    .command = .{ .id = "_executeLinkedEditingProvider", .title = "Execute Linked Editing Provider" },
    .context = @constCast(&{}),
    .run_fn = struct {
        fn run(_: *anyopaque, _: Accessor) !void {
            return error.InvalidArgument;
        }
    }.run,
    .run_with_argument_fn = struct {
        fn run(_: *anyopaque, accessor: Accessor, arg: Argument) !void {
            const args = arg.as(ExecuteLinkedEditingArgs) orelse return error.InvalidArgument;
            const features = try accessor.get(@import("../../../common/services/languageFeatures.zig").language_features_service_id);
            args.result.* = try getLinkedEditingRanges(.{ .registry = features.linked_editing_range_provider, .model = args.model, .position = args.position, .version = args.model.getVersionId() }, args.arena, .None);
        }
    }.run,
};
