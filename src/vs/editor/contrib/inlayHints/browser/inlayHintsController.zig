// Port of `src/vs/editor/contrib/inlayHints/browser/inlayHintsController.ts`.
// Provider fragments become tracked injected-text decorations and retain their
// label-part metadata through view projection and mouse hit testing. Window
// deadlines replace browser timers. Fixed terminal cells replace pixel fonts.
// The native provider currently returns a single viewport fragment per
// request. Replace that fragment in one editor-owned decoration transaction.
const StableEditorScrollState = @import("../../../browser/stableEditorScroll.zig").StableEditorScrollState;
const ModelDecorationsChangeAccessor = @import("../../../common/model/textModel.zig").ModelDecorationsChangeAccessor;
const ITextModel = @import("../../../common/model.zig").ITextModel;
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorMouseEvent = @import("../../../browser/editorBrowser.zig").EditorMouseEvent;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Range = @import("../../../common/core/range.zig").Range;
const languages = @import("../../../common/languages.zig");
const model_types = @import("../../../common/model.zig");
const Registry = @import("../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(languages.InlayHintsProvider);
const fragments = @import("inlayHints.zig");
const Fragments = fragments.InlayHintsFragments;
const Part = fragments.RenderedInlayHintLabelPart;
const styles = @import("inlayHintsContribution.zig");
const locations = @import("inlayHintsLocations.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const time = @import("../../../../base/common/timeCompat.zig");
const positions = @import("../../../../base/common/utf16Position.zig");
const events = @import("../../../common/textModelEvents.zig");
const editor_common = @import("../../../common/editorCommon.zig");
const ScrollEvent = @import("../../../../base/common/scrollable.zig").ScrollEvent;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const Options = @import("../../../common/config/editorOptions.zig").EditorInlayHintsOptions;

const ViewBinding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const View = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
pub const Services = struct {
    registry: *Registry,
    window: *dispatch.Queue,
    commands: languages.CommandHost,
};
pub const InlayHintsController = struct {
    const Click = union(enum) { insert, navigate: bool, menu: struct { x: usize, y: usize } };
    pub const ID = "editor.contrib.InlayHints";
    editor: *Editor,
    view_listeners: ?ViewBinding.Listeners = null,
    services: ?Services = null,
    model: ?*TextModel = null,
    mounted_view: ?*View = null,
    options: Options = .{},
    alt_link: bool = false,
    /// Mouse-driven press state for `on/offUnlessPressed`; the terminal has
    /// no modifier-only emitter, so the last mouse event supplies it.
    trigger_modifier_held: bool = false,
    timer: dispatch.Task = .{},
    pending: ?*Fragments = null,
    active: ?*Fragments = null,
    request_version: u32 = 0,
    active_version: u32 = 0,
    decorations: []u64 = &.{},
    parts: []const *Part = &.{},
    on_will_change_hints: Emitter(void),
    scroll_listener: ?usize = null,
    registry_listener: ?usize = null,
    content_listener: ?usize = null,
    language_listener: ?usize = null,
    will_change_listener: ?usize = null,
    did_change_listener: ?usize = null,
    mouse_listener: ?usize = null,
    provider_listeners: std.ArrayList(ProviderListener) = .empty,
    click_pending: ?IDisposable = null,
    click_part: ?*Part = null,
    click: Click = .insert,
    click_starting: bool = false,
    inline_resolve: ?anyerror!?languages.InlayHint = null,
    last_click_part: ?*Part = null,
    last_click_ms: i64 = 0,
    /// Upstream `_activeInlayHintPart`: the part under the pointer while the
    /// alt/ctrl trigger modifier is held. Stored by item/index because a
    /// re-render replaces the arena-allocated Part pointers.
    active_item: ?*fragments.InlayHintItem = null,
    active_part_index: ?usize = null,
    /// Upstream `_cursorInfo`: after typing, the next render fixes the widths
    /// of hints before the cursor so it does not jump while they refresh.
    typing_line: ?usize = null,
    typing_until_ms: i64 = 0,
    fixed_widths: std.ArrayList(usize) = .empty,
    const ProviderListener = struct { emitter: *Emitter(void), id: usize };

    pub fn create(editor: *Editor) !*InlayHintsController {
        const self = try editor.allocator.create(InlayHintsController);
        self.* = .{ .editor = editor, .on_will_change_hints = .init(editor.allocator) };
        errdefer self.dispose();
        self.view_listeners = try (try ViewBinding.ensure(editor)).listen(self, onView);
        return self;
    }

    fn canMount(editor: *Editor) bool {
        return editor.window_queue != null and editor.contribution_services != null and editor.language_features != null;
    }

    fn resolveServices(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, window: *dispatch.Queue) !Services {
        const features = try accessor.get(@import("../../../common/services/languageFeatures.zig").language_features_service_id);
        return .{ .registry = features.inlay_hints_provider, .window = window, .commands = (try accessor.get(languages.provider_command_host_id)).* };
    }

    fn onView(self: *InlayHintsController) !void {
        const editor = self.editor;
        const view = ViewBinding.currentView(editor) orelse return self.unmountView();
        if (!canMount(editor)) return self.unmountView();
        const services = editor.contribution_services.?.invokeFunction(resolveServices, .{editor.window_queue.?}) catch |err| switch (err) {
            error.UnknownService => return self.unmountView(),
            else => return err,
        };
        if (self.mounted_view == view and self.services != null and self.services.?.registry == services.registry and self.services.?.window == services.window) return;
        self.unmountView();
        const options = &view.terminal_view_host.options;
        try self.bind(services, options.get(.inlayHints));
        errdefer self.unbind();
        try view.addConfigurationListener(.{ .context = self, .notify = onConfiguration });
        self.mounted_view = view;
        self.configure(options.get(.inlayHints), options.get(.multiCursorModifier) != .alt_key);
    }
    fn onConfiguration(context: *anyopaque, event: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent) void {
        const self: *InlayHintsController = @ptrCast(@alignCast(context));
        if (event.hasChanged(.inlayHints) or event.hasChanged(.multiCursorModifier)) {
            const options = &self.mounted_view.?.terminal_view_host.options;
            self.configure(options.get(.inlayHints), options.get(.multiCursorModifier) != .alt_key);
        }
    }
    pub fn unmountView(self: *InlayHintsController) void {
        if (self.mounted_view) |view| view.removeConfigurationListener(.{ .context = self, .notify = onConfiguration });
        self.mounted_view = null;
        self.unbind();
    }

    fn bind(self: *InlayHintsController, services: Services, options: Options) !void {
        self.unbind();
        self.services = services;
        self.options = options;
        self.timer = .{ .queue = services.window, .context = self, .run = onDeadline };
        errdefer self.unbind();
        self.registry_listener = try services.registry.on_did_change.listen(self, onRegistry);
        self.mouse_listener = try self.editor.on_did_mouse_event.listen(self, onMouse);
        self.will_change_listener = try self.editor.on_will_change_model.listen(self, onWillChange);
        self.did_change_listener = try self.editor.on_did_change_model.listen(self, onDidChange);
        try self.attachModel();
    }
    pub fn unbind(self: *InlayHintsController) void {
        self.detachModel();
        if (self.registry_listener) |id| self.services.?.registry.on_did_change.unlisten(id);
        if (self.mouse_listener) |id| self.editor.on_did_mouse_event.unlisten(id);
        if (self.will_change_listener) |id| self.editor.on_will_change_model.unlisten(id);
        if (self.did_change_listener) |id| self.editor.on_did_change_model.unlisten(id);
        self.registry_listener = null;
        self.mouse_listener = null;
        self.will_change_listener = null;
        self.did_change_listener = null;
        self.timer.queue = null;
        self.services = null;
    }
    pub fn dispose(self: *InlayHintsController) void {
        if (self.view_listeners) |listeners| listeners.dispose(self.editor);
        self.unmountView();
        self.fixed_widths.deinit(self.editor.allocator);
        self.on_will_change_hints.deinit();
        self.editor.allocator.destroy(self);
    }
    fn attachModel(self: *InlayHintsController) !void {
        if (!self.editor.hasModel()) return;
        self.model = self.editor.model;
        self.scroll_listener = try self.editor.view_layout.onDidScroll().listen(self, onScroll);
        self.content_listener = try self.model.?.onDidChangeContentWithContextId(self, onContent);
        self.language_listener = try self.model.?.listenDidChangeLanguage(self, onLanguage);
        try self.rebind();
    }
    fn detachModel(self: *InlayHintsController) void {
        if (self.scroll_listener) |id| self.editor.view_layout.onDidScroll().unlisten(id);
        self.scroll_listener = null;
        self.cancelPending();
        self.clearActive();
        self.unbindProviders();
        if (self.model) |model| {
            if (self.content_listener) |id| model.removeDidChangeContentListener(id);
            if (self.language_listener) |id| model.removeDidChangeLanguageListener(id);
        }
        self.content_listener = null;
        self.language_listener = null;
        self.model = null;
    }
    fn unbindProviders(self: *InlayHintsController) void {
        for (self.provider_listeners.items) |listener| listener.emitter.unlisten(listener.id);
        self.provider_listeners.deinit(self.editor.allocator);
        self.provider_listeners = .empty;
    }
    fn rebind(self: *InlayHintsController) !void {
        self.cancelPending();
        self.clearActive();
        self.unbindProviders();
        const model = self.model orelse return;
        const svc = self.services orelse return;
        const providers = try svc.registry.ordered(self.editor.allocator, model, false);
        defer self.editor.allocator.free(providers);
        for (providers) |provider| if (provider.on_did_change) |event| {
            const id = try event.listen(self, onProviderChanged);
            errdefer event.unlisten(id);
            try self.provider_listeners.append(self.editor.allocator, .{ .emitter = event, .id = id });
        };
        self.schedule();
    }
    pub fn configure(self: *InlayHintsController, options: Options, alt_link: bool) void {
        self.alt_link = alt_link;
        if (std.meta.eql(self.options, options)) return;
        self.options = options;
        self.rebind() catch {};
    }
    fn onWillChange(_: editor_common.IModelChangedEvent, self: *InlayHintsController) !void {
        self.detachModel();
    }
    fn onDidChange(_: editor_common.IModelChangedEvent, self: *InlayHintsController) !void {
        try self.attachModel();
    }
    fn onRegistry(_: usize, self: *InlayHintsController) !void {
        try self.rebind();
    }
    fn onLanguage(_: events.ModelLanguageChangedEvent, self: *InlayHintsController) !void {
        try self.rebind();
    }
    fn onProviderChanged(_: void, self: *InlayHintsController) !void {
        self.schedule();
    }
    fn onContent(_: events.InternalModelContentChangeEvent, self: *InlayHintsController) !void {
        // Existing decorations track the edit until fresh hints arrive;
        // their cached provider edits must no longer be invoked.
        self.cancelClick();
        self.on_will_change_hints.fire({}) catch {};
        self.captureFixedWidths();
        self.schedule();
    }
    fn captureFixedWidths(self: *InlayHintsController) void {
        self.fixed_widths.clearRetainingCapacity();
        self.typing_line = null;
        const request = self.active orelse return;
        const position = self.editor.modelCursorPosition();
        self.typing_line = position.lineNumber;
        self.typing_until_ms = time.milliTimestamp(self.editor.clockIo()) + 800;
        for (request.items) |*item| {
            if (item.hint.position.lineNumber != position.lineNumber) continue;
            if (item.anchor.range.endColumn > position.column) continue;
            var units: usize = 0;
            for (item.hint.label) |label| units += positions.utf16OffsetForColumn(label.label, label.label.len + 1) - 1;
            self.fixed_widths.append(self.editor.allocator, units) catch return;
        }
    }
    fn onScroll(event: ScrollEvent, self: *InlayHintsController) !void {
        if (event.scrollTopChanged or event.heightChanged) self.schedule();
    }
    fn visible(self: *const InlayHintsController) bool {
        return switch (self.options.enabled) {
            .on => true,
            .off => false,
            .offUnlessPressed => self.trigger_modifier_held,
            .onUnlessPressed => !self.trigger_modifier_held,
        };
    }
    fn enabled(self: *InlayHintsController) bool {
        const svc = self.services orelse return false;
        const model = self.model orelse return false;
        return self.visible() and svc.registry.has(model);
    }
    fn cancelPending(self: *InlayHintsController) void {
        self.timer.schedule(null);
        if (self.pending) |request| request.deinit();
        self.pending = null;
    }
    fn schedule(self: *InlayHintsController) void {
        self.cancelPending();
        if (self.enabled()) self.timer.schedule(time.milliTimestamp(self.editor.clockIo()) + 150);
    }
    fn onDeadline(context: *anyopaque, _: i64, _: bool) bool {
        const self: *InlayHintsController = @ptrCast(@alignCast(context));
        self.begin() catch {};
        return true;
    }
    fn begin(self: *InlayHintsController) !void {
        if (!self.enabled()) return;
        const model = self.model.?;
        const svc = self.services.?;
        const range = self.editor.visibleModelRange();
        const viewport = @max(1, range.endLineNumber -| range.startLineNumber);
        const first = @max(1, range.startLineNumber -| viewport);
        const last = @min(model.getLineCount(), range.endLineNumber +| viewport);
        const request = try Fragments.create(self.editor.allocator, svc.registry, model, .init(first, 1, last, model.getLineMaxColumn(last)), .{ .context = self, .complete = ready });
        self.pending = request;
        self.request_version = model.getVersionId();
        request.start();
    }
    fn ready(context: *anyopaque, request: *Fragments) void {
        const self: *InlayHintsController = @ptrCast(@alignCast(context));
        self.pending = null;
        if (self.model != request.model or request.model.getVersionId() != self.request_version) {
            request.deinit();
            return self.schedule();
        }
        // Keep the old fragment's label data alive until the model has
        // replaced its decorations and dispatched the injected-text event.
        const previous = self.active;
        defer if (previous) |old| old.deinit();
        self.resetInteraction();
        self.active = request;
        self.active_version = self.request_version;
        self.renderHints() catch self.clearActive();
    }
    fn resetInteraction(self: *InlayHintsController) void {
        self.cancelClick();
        self.last_click_part = null;
        self.active_item = null;
        self.active_part_index = null;
        if (self.active != null) self.on_will_change_hints.fire({}) catch {};
    }
    fn clearActive(self: *InlayHintsController) void {
        self.resetInteraction();
        if (self.model) |model| {
            if (self.decorations.len > 0) {
                const empty = model.deltaDecorations(self.decorations, &.{}, @intFromPtr(self.editor)) catch &.{};
                model.getAllocator().free(empty);
            }
            model.getAllocator().free(self.decorations);
        } else {
            self.editor.allocator.free(self.decorations);
        }
        self.decorations = &.{};
        self.parts = &.{};
        if (self.active) |request| request.deinit();
        self.active = null;
    }
    fn appendDecoration(a: std.mem.Allocator, list: *std.ArrayList(model_types.ModelDeltaDecoration), item: *fragments.InlayHintItem, label: []const u8, class: ?[]const u8, data: ?*anyopaque, stop: model_types.InjectedTextCursorStops) !void {
        const options = try a.create(model_types.ModelDecorationOptions);
        options.* = .init("InlayHint", .AlwaysGrowsWhenTypingAtEdges);
        options.editor_scoped = true;
        options.showIfCollapsed = item.anchor.range.isEmpty();
        options.collapseOnReplaceEdit = !item.anchor.range.isEmpty();
        const injected: model_types.InjectedTextOptions = .{ .content = label, .inlineClassName = class, .inlineClassNameAffectsLetterSpacing = false, .attachedData = data, .cursorStops = stop };
        if (item.anchor.direction == .before) options.before = injected else options.after = injected;
        try list.append(a, .{ .range = item.anchor.range, .options = options });
    }
    fn unitsForItem(label: []const languages.InlayHintLabelPart) usize {
        var units: usize = 0;
        for (label) |part| units += positions.utf16OffsetForColumn(part.label, part.label.len + 1) - 1;
        return units;
    }

    fn renderHints(self: *InlayHintsController) !void {
        const request = self.active orelse return;
        const cursor = self.editor.modelCursorPosition();
        if (self.typing_line != null and (self.typing_line.? != cursor.lineNumber or time.milliTimestamp(self.editor.clockIo()) > self.typing_until_ms)) {
            self.fixed_widths.clearRetainingCapacity();
            self.typing_line = null;
        }
        const fix_widths = self.typing_line != null and self.fixed_widths.items.len > 0;
        var cursor_item_index: usize = 0;
        var width_fixed = false;
        const a = request.arena.allocator();
        var decorations: std.ArrayList(model_types.ModelDeltaDecoration) = .empty;
        var parts: std.ArrayList(*Part) = .empty;
        var current_line: usize = 0;
        var length: usize = 0;
        for (request.items) |*item| {
            // Upstream stops adding injected-text decorations at 1500.
            if (decorations.items.len >= 1500) break;
            if (item.hint.position.lineNumber != current_line) {
                current_line = item.hint.position.lineNumber;
                length = 0;
            }
            if (self.options.maximum_length != 0 and length >= self.options.maximum_length) continue;
            const class = switch (item.hint.kind orelse @as(languages.InlayHintKind, .Type)) {
                .Type => if (item.hint.kind != null) styles.type_class else styles.hint_class,
                .Parameter => styles.parameter_class,
            };
            const item_units = unitsForItem(item.hint.label);
            const fixed_target: ?usize = if (fix_widths and item.hint.position.lineNumber == cursor.lineNumber and item.anchor.range.endColumn <= cursor.column) blk: {
                const target = if (cursor_item_index < self.fixed_widths.items.len) self.fixed_widths.items[cursor_item_index] else 0;
                cursor_item_index += 1;
                break :blk if (target > item_units) target else null;
            } else null;
            if (item.hint.padding_left) try appendDecoration(a, &decorations, item, " ", null, null, .None);
            if (self.options.padding) try appendDecoration(a, &decorations, item, " ", class, null, .None);
            for (item.hint.label, 0..) |part, index| {
                const label = try a.dupe(u8, part.label);
                for (label) |*byte| if (byte.* == '\n' or byte.* == '\r' or byte.* == '\t') {
                    byte.* = ' ';
                };
                const units = positions.utf16OffsetForColumn(label, label.len + 1) - 1;
                var shown: []const u8 = if (self.options.maximum_length != 0 and length + units > self.options.maximum_length) blk: {
                    const remaining = self.options.maximum_length -| length;
                    const cut = positions.columnForUtf16Offset(label, remaining) -| 1;
                    break :blk try std.fmt.allocPrint(a, "{s}…", .{label[0..cut]});
                } else label;
                const is_last = index + 1 == item.hint.label.len;
                if (is_last) if (fixed_target) |target| {
                    const padding = target - item_units;
                    const padded = try a.alloc(u8, shown.len + padding);
                    @memcpy(padded[0..shown.len], shown);
                    @memset(padded[shown.len..], ' ');
                    shown = padded;
                    width_fixed = true;
                };
                length += units;
                const data = try a.create(Part);
                data.* = .{ .item = item, .index = index };
                try parts.append(a, data);
                const part_class = if (self.active_item == item and self.active_part_index == index)
                    try std.fmt.allocPrint(a, "{s} {s}", .{ class, styles.link_class })
                else
                    class;
                try appendDecoration(a, &decorations, item, shown, part_class, data, if (is_last and !item.hint.padding_right and !self.options.padding) .Right else .None);
                if (self.options.maximum_length != 0 and length >= self.options.maximum_length) break;
            }
            if (self.options.padding) try appendDecoration(a, &decorations, item, " ", class, null, if (!item.hint.padding_right) .Right else .None);
            if (item.hint.padding_right) try appendDecoration(a, &decorations, item, " ", null, null, .Right);
        }
        if (width_fixed) {
            self.fixed_widths.clearRetainingCapacity();
            self.typing_line = null;
        }
        const scroll_state = StableEditorScrollState.capture(self.editor);
        _ = try self.editor.changeDecorations(void, DecorationUpdate{
            .controller = self,
            .decorations = decorations.items,
            .parts = parts.items,
        }, replaceDecorations);
        scroll_state.restore(self.editor);
    }

    const DecorationUpdate = struct {
        controller: *InlayHintsController,
        decorations: []const model_types.ModelDeltaDecoration,
        parts: []const *Part,
    };

    fn replaceDecorations(accessor: *ModelDecorationsChangeAccessor, update: DecorationUpdate) !void {
        const self = update.controller;
        const next = try accessor.deltaDecorations(self.decorations, update.decorations);
        accessor.model.getAllocator().free(self.decorations);
        self.decorations = next;
        self.parts = update.parts;
    }

    pub fn partAt(self: *InlayHintsController, event: EditorMouseEvent) ?*Part {
        return self.partFromTarget(event.target);
    }
    pub fn partFromTarget(self: *InlayHintsController, target: @import("../../../browser/editorBrowser.zig").MouseTarget) ?*Part {
        const detail = target.detail orelse return null;
        if (detail != .content_text) return null;
        const text = detail.content_text.injected_text orelse return null;
        const data = text.options.attachedData orelse return null;
        for (self.parts) |part| if (@as(*anyopaque, @ptrCast(part)) == data) return part;
        return null;
    }
    pub fn partByIdentity(self: *InlayHintsController, identity: *const anyopaque) ?*Part {
        for (self.parts) |part| if (@as(*const anyopaque, @ptrCast(part)) == identity) return part;
        return null;
    }
    fn onMouse(event: EditorMouseEvent, self: *InlayHintsController) !void {
        const part = self.partAt(event);
        const trigger = if (self.alt_link) event.event.mods.alt else event.event.mods.ctrl;
        if (trigger != self.trigger_modifier_held) {
            const was_visible = self.visible();
            self.trigger_modifier_held = trigger;
            if (was_visible != self.visible()) {
                if (self.visible()) self.schedule() else self.clearActive();
            }
        }
        const active = if (trigger) part else null;
        const active_item = if (active) |value| value.item else null;
        const active_index = if (active) |value| value.index else null;
        if (self.active_item != active_item or self.active_part_index != active_index) {
            self.active_item = active_item;
            self.active_part_index = active_index;
            self.renderHints() catch {};
        }
        if (part == null) {
            self.last_click_part = null;
            return;
        }
        if (event.event.button == .right) {
            if (event.event.kind == .down) {
                const view = self.mounted_view orelse return;
                const surface = view.surfaceContext();
                self.resolveClick(part.?, .{ .menu = .{ .x = surface.x + event.event.x, .y = surface.y + event.event.y } });
                event.event.preventDefault();
            }
            return;
        }
        if (event.event.button != .left) return;
        const clicked = part.?;
        const modifier = trigger;
        if (modifier) {
            if (event.event.kind == .down) {
                event.event.preventDefault();
                return;
            }
            if (event.event.kind == .up) {
                event.event.preventDefault();
                const gesture = @import("../../gotoSymbol/browser/link/clickLinkGesture.zig").ClickLinkGesture;
                self.resolveClick(clicked, .{ .navigate = gesture.sideBySide(event, self.editor.contribution_options.multi_cursor_modifier) });
            }
        } else if (event.event.kind == .up) {
            const now = time.milliTimestamp(self.editor.clockIo());
            if (self.last_click_part == clicked and now - self.last_click_ms <= 400) {
                self.last_click_part = null;
                self.resolveClick(clicked, .insert);
                event.event.preventDefault();
            } else {
                self.last_click_part = clicked;
                self.last_click_ms = now;
            }
        }
    }
    fn cancelClick(self: *InlayHintsController) void {
        if (self.click_pending) |pending| pending.dispose();
        self.click_pending = null;
        self.click_part = null;
    }
    fn resolveClick(self: *InlayHintsController, part: *Part, click: Click) void {
        self.cancelClick();
        if (self.active == null or self.model == null or self.model.?.getVersionId() != self.active_version) return;
        self.click_part = part;
        self.click = click;
        if (!part.item.resolved) if (part.item.provider.resolve_inlay_hint) |resolve| {
            self.click_starting = true;
            const request = resolve(part.item.provider.context, self.active.?.arena.allocator(), self.model.?.interface(), part.item.hint, .{ .context = self, .complete = clickReady }) catch {
                self.click_starting = false;
                return self.cancelClick();
            };
            self.click_starting = false;
            if (self.inline_resolve) |reply| {
                self.inline_resolve = null;
                clickReady(self, reply);
            } else self.click_pending = request;
            return;
        };
        clickReady(self, part.item.hint);
    }
    fn clickReady(context: *anyopaque, result: anyerror!?languages.InlayHint) void {
        const self: *InlayHintsController = @ptrCast(@alignCast(context));
        if (self.click_starting) {
            self.inline_resolve = result;
            return;
        }
        self.click_pending = null;
        const part = self.click_part orelse return;
        self.click_part = null;
        if (result catch null) |hint| {
            part.item.hint = hint;
            part.item.resolved = true;
        }
        const services = self.services orelse return;
        if (part.index >= part.item.hint.label.len) return;
        const label = part.item.hint.label[part.index];
        switch (self.click) {
            .insert => {
                locations.applyTextEdits(self.editor, part.item.hint.text_edits) catch {};
                self.schedule();
            },
            .menu => |point| {
                const instantiation = self.editor.contribution_services orelse return;
                instantiation.invokeFunction(locations.showGoToContextMenu, .{ self.editor, part, point.x, point.y }) catch |err|
                    self.editor.setMessage("Cannot open hint menu: {s}", .{@errorName(err)});
            },
            .navigate => |side| {
                if (label.location) |location| {
                    const instantiation = self.editor.contribution_services orelse return;
                    instantiation.invokeFunction(locations.goToDefinitionWithLocation, .{ self.editor, location, side }) catch |err|
                        self.editor.setMessage("Navigation failed: {s}", .{@errorName(err)});
                } else if (label.command) |command| services.commands.execute(services.commands.context, command) catch |err|
                    std.log.scoped(.inlay).warn("Command failed: {s}", .{@errorName(err)});
            },
        }
    }
};

pub fn EditorTests(comptime editor_factory: type) type {
    return struct {
        test "InlayHintsController: re-rendering active hints replaces old decorations instead of orphaning them" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var registry = Registry.init(allocator);
            defer registry.deinit();
            var queue: dispatch.Queue = .{ .io = io };
            defer queue.deinitWindowEvents();
            const editor = try editor_factory.createFromText(allocator, io, "const x = 1;\nanchor\n3\n4\n5\n6\n7\n8", "inlay-rerender.ts", 40, 5);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }

            const Provider = struct {
                fn request(_: *anyopaque, a: std.mem.Allocator, _: ITextModel, _: Range, callback: languages.InlayHintsCallback) anyerror!IDisposable {
                    const labels = try a.alloc(languages.InlayHintLabelPart, 1);
                    labels[0] = .{ .label = ": number" };
                    const hints = try a.alloc(languages.InlayHint, 1);
                    hints[0] = .{
                        .position = .{ .lineNumber = 1, .column = 8 },
                        .label = labels,
                        .kind = .Type,
                    };
                    callback.complete(callback.context, .{ .hints = hints });
                    return .none;
                }
            };
            const registration = try registry.register(.{ .language = "*" }, .{
                .context = @ptrFromInt(@alignOf(usize)),
                .request_inlay_hints = Provider.request,
            });
            defer registration.dispose();

            const NoopHost = struct {
                fn execute(_: *anyopaque, _: languages.Command) anyerror!void {}
            };
            const controller = editor.getContribution(InlayHintsController) orelse return error.MissingInlayHintsController;
            try controller.bind(.{
                .registry = &registry,
                .window = &queue,
                .commands = .{ .context = @ptrFromInt(@alignOf(usize)), .execute = NoopHost.execute },
            }, .{});
            // A hint above the viewport wraps the first line. Preserve the
            // same model text at the top even when this editor has focus.
            editor.setWordWrapOptions(.word_wrap_column, 14, .None, false);
            editor.setViewFocus(true);
            _ = editor.setTopViewLine(2);
            try controller.begin();
            try std.testing.expect(editor.viewLineCount() > editor.model.getLineCount());
            try std.testing.expectEqualStrings("anchor", (try editor.viewLineData(editor.topViewLine())).content);
            try std.testing.expectEqual(@as(usize, 1), controller.parts.len);

            // A new split builds projections while the original editor's
            // hints are already on the model. Only its own hints may wrap it.
            const split = try Editor.createViewFromEditor(editor, 40, 5);
            defer {
                split.deinit();
                allocator.destroy(split);
            }
            try std.testing.expectEqualStrings("const x = 1;", (try split.viewLineData(1)).content);
            split.setWordWrapOptions(.word_wrap_column, 14, .None, false);
            try std.testing.expectEqual(split.model.getLineCount(), split.viewLineCount());

            // Re-rendering (as happens on Ctrl/Alt hover) must replace the existing
            // model decorations rather than leaving the first batch orphaned.
            try controller.renderHints();
            const injected = try editor.model.getInjectedTextInLine(1);
            defer editor.model.getAllocator().free(injected);
            try std.testing.expectEqual(@as(usize, 1), injected.len);
            try std.testing.expectEqualStrings(": number", injected[0].options.content);
            try std.testing.expectEqual(@intFromPtr(editor), injected[0].ownerId);
            try std.testing.expectEqual(split.model.getLineCount(), split.viewLineCount());
            try std.testing.expectEqualStrings("const x = 1;", (try split.viewLineData(1)).content);

            // Clearing the active fragments destroys their arena; no orphaned
            // decorations may remain on the model.
            controller.clearActive();
            const after_clear = try editor.model.getInjectedTextInLine(1);
            defer editor.model.getAllocator().free(after_clear);
            try std.testing.expectEqual(@as(usize, 0), after_clear.len);
        }
    };
}
