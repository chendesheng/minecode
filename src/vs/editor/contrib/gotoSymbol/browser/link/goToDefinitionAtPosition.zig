// Port of src/vs/editor/contrib/gotoSymbol/browser/link/goToDefinitionAtPosition.ts.
// The terminal paints the link underline. Provider work runs on the window
// scheduler and uses the same definition actions as keyboard navigation.
const std = @import("std");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const browser = @import("../../../../browser/editorBrowser.zig");
const EditorDecorationsCollection = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDecorationsCollection;
const Subscription = @import("../../../../../base/common/event.zig").SignalSubscription;
const dispatch = @import("../../../../../base/common/windowDispatch.zig");
const Cancellation = @import("../../../../../base/common/cancellation.zig").CancellationTokenSource;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const Link = @import("../../../../common/languages.zig").LocationLink;
const commands = @import("../goToCommands.zig");
const ClickLinkGesture = @import("clickLinkGesture.zig").ClickLinkGesture;

pub const GotoDefinitionAtPositionEditorContribution = struct {
    pub const ID = "editor.contrib.gotodefinitionatposition";
    editor: *Editor,
    gesture: ClickLinkGesture = .{},
    listeners: [7]?Subscription = @splat(null),
    registry: ?Subscription = null,
    current_word: ?Range = null,
    link_decorations: EditorDecorationsCollection,
    pending: ?*Request = null,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        self.* = .{ .editor = editor, .link_decorations = editor.createDecorationsCollection() };
        errdefer self.dispose();
        self.listeners[0] = try editor.on_did_mouse_event.listenDisposable(self, mouse);
        self.listeners[1] = try editor.on_will_change_model.listenSignal(self, reset);
        self.listeners[2] = try editor.on_did_change_model_content.listenSignal(self, reset);
        self.listeners[3] = try editor.on_did_change_cursor_selection.listenSignal(self, selection);
        self.listeners[4] = try editor.on_did_change_language_features.listenSignal(self, bind);
        self.listeners[5] = try editor.on_did_change_configuration.listenSignal(self, reset);
        self.listeners[6] = try editor.on_did_change_model_language.listenSignal(self, reset);
        try self.bind();
        editor.addScrollListener(.{ .context = self, .callback = onScroll });
        return self;
    }

    fn bind(self: *@This()) !void {
        try self.reset();
        if (self.registry) |listener| listener.dispose();
        self.registry = null;
        if (self.editor.language_features) |f| self.registry = try f.definition_provider.on_did_change.listenSignal(self, reset);
    }

    fn onScroll(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.reset() catch {};
    }

    fn selection(self: *@This()) !void {
        if (!self.editor.hasModel() or !self.editor.getSelection().isEmpty()) return self.reset();
        try self.clear();
    }

    fn reset(self: *@This()) !void {
        self.gesture.reset();
        try self.clear();
    }

    fn clear(self: *@This()) !void {
        if (self.pending) |request| {
            self.pending = null;
            request.task.detach();
            request.source.cancel();
            _ = request.future.cancel(request.window.io) catch &.{};
            request.dispose();
        }
        self.current_word = null;
        try self.link_decorations.clear();
    }

    fn mouse(e: browser.EditorMouseEvent, self: *@This()) !void {
        const modifier = self.editor.contribution_options.multi_cursor_modifier;
        const action = self.gesture.handle(e, modifier);
        if (action == .none) return;
        if (action == .cancel) return self.clear();
        if (action == .move and e.target.type == .content_widget and self.link_decorations.ids.len != 0) return;
        if (e.target.type != .content_text) return self.clear();
        if (e.target.detail) |d| {
            if (d == .content_text and d.content_text.injected_text != null) return self.clear();
        }
        const position = e.target.position orelse return self.clear();
        const model = self.editor.getModel() orelse return self.clear();
        const features = self.editor.language_features orelse return self.clear();
        if (!features.definition_provider.has(model)) return self.clear();
        if (action == .move) return self.startFindDefinition(position);
        try self.clear();
        const services = self.editor.contribution_services orelse return;
        e.event.preventDefault();
        try self.editor.setPosition(position);
        try services.invokeFunction(gotoDefinition, .{ self, ClickLinkGesture.sideBySide(e, modifier) });
    }

    fn gotoDefinition(accessor: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, self: *@This(), side: bool) !void {
        const navigation = accessor.get(commands.SymbolNavigationActionHost.service_id) catch return;
        if (navigation.host.active_editor(navigation.host.context) != self.editor) return;
        var action = commands.definition;
        action.mute_message = true;
        action.open_to_side = side;
        action.open_in_peek = !side and self.editor.contribution_options.definition_link_opens_in_peek and !self.editor.in_reference_search_editor;
        _ = try navigation.runEditorCommand(&action);
    }

    pub fn startFindDefinition(self: *@This(), p: Position) !void {
        const features = self.editor.language_features orelse return;
        const model = self.editor.getModel() orelse return;
        var word = model.getWordAtPosition(p) orelse return self.clear();
        defer word.deinit();
        const range = Range.init(p.lineNumber, word.startColumn, p.lineNumber, word.endColumn);
        if (Range.equalsRange(range, self.current_word)) return;
        try self.clear();
        self.current_word = range;
        const a = self.editor.allocator;
        if (self.editor.window_queue) |window| {
            if (window.scheduler != null) {
                const req = try a.create(Request);
                errdefer a.destroy(req);
                req.* = .{ .owner = self, .window = window, .position = p, .arena = .init(a), .source = try Cancellation.init(a), .future = undefined, .task = .{ .queue = window, .context = req, .run = Request.complete, .progress = true } };
                errdefer req.source.deinit();
                req.future = try window.io.concurrent(Request.run, .{req});
                self.pending = req;
                return;
            }
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        try self.decorate(try commands.definition.getLocationLinks(arena.allocator(), features, model, p));
    }

    fn decorate(self: *@This(), links: []Link) !void {
        if (links.len == 0) return;
        var range = links[0].origin_selection_range orelse self.current_word orelse return;
        for (links[1..]) |link| if (link.origin_selection_range) |other| {
            range = range.plusRange(&other);
        };
        try self.link_decorations.set(&.{.{ .range = range, .kind = .definition_link }});
    }

    const Request = struct {
        owner: *GotoDefinitionAtPositionEditorContribution,
        window: *dispatch.Queue,
        position: Position,
        arena: std.heap.ArenaAllocator,
        source: Cancellation,
        future: std.Io.Future(anyerror![]Link),
        task: dispatch.Task,

        fn run(self: *Request) anyerror![]Link {
            defer self.task.post();
            const editor = self.owner.editor;
            const token = try self.source.token();
            try token.throwIfCancellationRequested();
            return commands.definition.getLocationLinksWithToken(self.arena.allocator(), editor.language_features orelse return error.Canceled, editor.model, self.position, token);
        }
        fn complete(ctx: *anyopaque, _: i64, _: bool) bool {
            const self: *Request = @ptrCast(@alignCast(ctx));
            self.owner.pending = null;
            defer self.dispose();
            const links = self.future.await(self.window.io) catch return false;
            self.owner.decorate(links) catch return false;
            return true;
        }
        fn dispose(self: *Request) void {
            self.task.schedule(null);
            self.arena.deinit();
            self.source.deinit();
            self.owner.editor.allocator.destroy(self);
        }
    };

    pub fn dispose(self: *@This()) void {
        self.editor.removeScrollListener(.{ .context = self, .callback = onScroll });
        self.clear() catch {};
        if (self.registry) |sub| sub.dispose();
        for (self.listeners) |listener| if (listener) |sub| sub.dispose();
        self.editor.allocator.destroy(self);
    }
};
