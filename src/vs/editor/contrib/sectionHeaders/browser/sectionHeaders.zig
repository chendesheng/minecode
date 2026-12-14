// Port of `src/vs/editor/contrib/sectionHeaders/browser/sectionHeaders.ts`.
// The terminal model carries minimap header metadata even without a raster minimap.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const section = @import("../../../common/services/findSectionHeaders.zig");
const worker = @import("../../../common/services/editorWebWorker.zig");
const model = @import("../../../common/model.zig");
const async_mod = @import("../../../../base/common/async.zig");
const Token = @import("../../../../base/common/cancellation.zig").CancellationToken;
const Request = struct { editor: *Editor, version: u32, options: section.FindSectionHeaderOptions };

pub const SectionHeaderDetector = struct {
    pub const ID = "editor.sectionHeaderDetector";
    const Scheduler = async_mod.RunOnceScheduler(*SectionHeaderDetector);
    editor: *Editor,
    listeners: [6]?Subscription = @splat(null),
    tokens: ?Subscription = null,
    language_listener: ?usize = null,
    scheduler: Scheduler,
    pending: async_mod.CancelablePromise(@This(), Request, []section.SectionHeader) = .{},
    ids: []const u64 = &.{},
    storage: std.heap.ArenaAllocator,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        self.* = .{ .editor = editor, .scheduler = Scheduler.init(self, run, 250), .storage = .init(editor.allocator) };
        errdefer self.dispose();
        self.listeners[0] = try editor.on_will_change_model.listenSignal(self, stop);
        self.listeners[1] = try editor.on_did_change_model.listenSignal(self, bind);
        self.listeners[2] = try editor.on_did_change_model_language.listenSignal(self, bind);
        self.listeners[3] = try editor.on_did_change_configuration.listenDisposable(self, configuration);
        self.listeners[4] = try editor.on_did_change_model_content.listenSignal(self, changed);
        self.listeners[5] = try editor.on_did_change_window.listenSignal(self, bind);
        try self.bind();
        return self;
    }
    fn bind(self: *@This()) !void {
        try self.stop();
        const m = self.editor.getModel() orelse return;
        if (self.editor.window_queue) |q| self.scheduler.attachWindow(q);
        self.tokens = try m.tokenization().listenDidChangeTokens(self, tokensChanged);
        self.language_listener = try m.listenDidChangeLanguageConfiguration(self, languageChanged);
        try self.schedule(0);
    }
    fn configuration(ev: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent, self: *@This()) !void {
        if (ev.hasChanged(.minimap)) try self.bind();
    }
    fn languageChanged(_: @import("../../../common/textModelEvents.zig").ModelLanguageConfigurationChangedEvent, self: *@This()) !void {
        try self.schedule(0);
    }
    fn changed(self: *@This()) !void {
        try self.schedule(250);
    }
    fn tokensChanged(self: *@This()) !void {
        if (!self.scheduler.isScheduled()) try self.schedule(1000);
    }
    fn schedule(self: *@This(), delay: i64) !void {
        self.pending.cancel();
        if (self.editor.window_queue != null) self.scheduler.schedule(async_mod.nowMs(self.editor.clockIo()), delay) else if (delay != 1000) try self.findSectionHeaders();
    }
    fn run(self: *@This()) void {
        self.findSectionHeaders() catch {};
    }
    pub fn findSectionHeaders(self: *@This()) !void {
        const e = self.editor;
        const m = e.getModel() orelse return;
        const mini = e.contribution_options.minimap;
        if (m.isTooLargeForSyncing() or (!mini.show_mark_section_headers and !mini.show_region_section_headers)) return;
        const config = e.language_service.getLanguageConfiguration(m.getLanguageId()) orelse return;
        const comments = @import("../../../common/languages/languageConfigurationRegistry.zig").ResolvedLanguageConfiguration._handleComments(config);
        if (comments == null and (config.folding == null or config.folding.?.markers == null)) return;
        const opts = section.FindSectionHeaderOptions{ .foldingRules = config.folding, .findRegionSectionHeaders = mini.show_region_section_headers, .findMarkSectionHeaders = mini.show_mark_section_headers, .markSectionHeaderRegex = mini.mark_section_header_regex, .blockCommentStartToken = if (comments) |c| c.blockCommentStartToken else null, .blockCommentEndToken = if (comments) |c| c.blockCommentEndToken else null };
        try self.pending.start(e.allocator, e.window_queue, self, .{ .editor = e, .version = m.getVersionId(), .options = opts }, compute, apply);
    }
    fn compute(req: Request, a: std.mem.Allocator, token: Token) ![]section.SectionHeader {
        try token.throwIfCancellationRequested();
        return worker.findSectionHeaders(a, req.editor.model.interface(), req.options);
    }
    fn apply(self: *@This(), req: Request, headers: []section.SectionHeader) !void {
        if (self.editor.model.getVersionId() != req.version) return;
        try self.updateDecorations(headers);
    }
    pub fn updateDecorations(self: *@This(), headers: []const section.SectionHeader) !void {
        const m = self.editor.getModel() orelse return;
        var next = std.heap.ArenaAllocator.init(self.editor.allocator);
        errdefer next.deinit();
        const a = next.allocator();
        var decorations: std.ArrayList(model.ModelDeltaDecoration) = .empty;
        for (headers) |header| {
            if (header.shouldBeInComments) {
                const p = header.range.getStartPosition();
                var tokens = try m.tokenization().getLineTokens(p.lineNumber);
                defer tokens.deinit();
                const index = tokens.findTokenIndexAtOffset(p.column - 1);
                if (tokens.getStandardTokenType(index) != .Comment or !std.mem.eql(u8, tokens.getLanguageId(index), m.getLanguageIdAtPosition(p.lineNumber, p.column))) continue;
            }
            const opts = try a.create(model.ModelDecorationOptions);
            opts.* = model.ModelDecorationOptions.init("section-header", .GrowsOnlyWhenTypingAfter);
            opts.collapseOnReplaceEdit = true;
            opts.minimap = .{ .position = .Inline, .sectionHeaderStyle = if (header.hasSeparatorLine) .Underlined else .Normal, .sectionHeaderText = try a.dupe(u8, header.text) };
            try decorations.append(a, .{ .options = opts, .range = header.range });
        }
        const ids = try m.deltaDecorations(self.ids, decorations.items, @intFromPtr(self.editor));
        m.getAllocator().free(self.ids);
        self.ids = ids;
        self.storage.deinit();
        self.storage = next;
    }
    fn stop(self: *@This()) !void {
        self.scheduler.cancel();
        self.pending.cancel();
        if (self.tokens) |s| s.dispose();
        self.tokens = null;
        if (self.language_listener) |id| self.editor.model.removeDidChangeLanguageConfigurationListener(id);
        self.language_listener = null;
        if (self.ids.len != 0) try self.updateDecorations(&.{});
    }
    pub fn dispose(self: *@This()) void {
        for (self.listeners) |l| if (l) |sub| sub.dispose();
        self.stop() catch {};
        self.storage.deinit();
        self.editor.allocator.destroy(self);
    }
};
