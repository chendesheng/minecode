// Port of LinkDetector and OpenLinkAction from `src/vs/editor/contrib/links/browser/links.ts`.
// The editor owns the detector and pending provider work. The terminal host
// opens resolved URLs. The current command queries providers on demand;
// continuous link decoration and ClickLinkGesture remain unported.
const std = @import("std");
const Allocator = std.mem.Allocator;

const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const languages = @import("../../../common/languages.zig");
const LanguageFeaturesService = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

pub const OpenUrlHost = struct {
    context: *anyopaque,
    open_url: *const fn (context: *anyopaque, url: []const u8) anyerror!void,
};

pub fn openLinkAction(host: *OpenUrlHost) @import("../../../../platform/actions/common/actions.zig").Action2 {
    return .{
        .command = .{ .id = "editor.action.openLink", .title = "Open Link" },
        .f1 = true,
        .context = host,
        .run_fn = struct {
            fn run(context: *anyopaque, accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
                const editors = try accessor.get(@import("../../../browser/services/codeEditorService.zig").code_editor_service_id);
                const editor = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor() orelse return;
                const detector = editor.getContribution(LinkDetector) orelse return;
                const opener: *OpenUrlHost = @ptrCast(@alignCast(context));
                try detector.openLinks(opener.*);
            }
        }.run,
    };
}

pub const LinkDetector = struct {
    pub const ID = "editor.linkDetector";
    editor: *Editor,
    pending: ?*PendingOpenLink = null,
    model_listener: ?usize = null,
    features_listener: ?usize = null,

    pub fn create(editor: *Editor) !*LinkDetector {
        const self = try editor.allocator.create(LinkDetector);
        self.* = .{ .editor = editor };
        errdefer self.dispose();
        self.model_listener = try editor.on_will_change_model.listen(self, onModelChanged);
        self.features_listener = try editor.on_did_change_language_features.listen(self, onFeaturesChanged);
        return self;
    }

    fn onModelChanged(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *LinkDetector) !void {
        self.stop();
    }

    fn onFeaturesChanged(_: ?*LanguageFeaturesService, self: *LinkDetector) !void {
        self.stop();
    }

    fn stop(self: *LinkDetector) void {
        if (self.pending) |pending| pending.deinit();
    }

    pub fn dispose(self: *LinkDetector) void {
        self.stop();
        if (self.model_listener) |id| self.editor.on_will_change_model.unlisten(id);
        if (self.features_listener) |id| self.editor.on_did_change_language_features.unlisten(id);
        self.editor.allocator.destroy(self);
    }

    pub fn openLinks(self: *LinkDetector, host: OpenUrlHost) !void {
        self.stop();
        const editor = self.editor;
        const features = editor.language_features orelse return;
        if (!editor.hasModel()) return;
        const allocator = editor.allocator;
        const selections = try editor.getSelections();
        defer allocator.free(selections);
        if (selections.len == 0) return;
        const pending = try allocator.create(PendingOpenLink);
        pending.* = .{
            .controller = self,
            .allocator = allocator,
            .host = host,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .editor = editor,
            .features = features,
        };
        self.pending = pending;
        errdefer pending.deinit();
        pending.targets = try pending.arena.allocator().alloc(Target, selections.len);
        for (selections, pending.targets) |selection, *target| target.* = .{ .position = selection.getEndPosition() };
        pending.registry_listener = try features.link_provider.on_did_change.listen(pending, PendingOpenLink.onProvidersChanged);
        pending.language_listener = try editor.model.listenDidChangeLanguage(pending, PendingOpenLink.onLanguageChanged);
        pending.providers = features.link_provider.ordered(
            pending.arena.allocator(),
            editor.model,
            false,
        ) catch {
            pending.deinit();
            return;
        };
        if (pending.providers.len == 0) {
            pending.deinit();
            editor.setMessage("No link provider for this document", .{});
            return;
        }
        pending.requestNext();
    }

    const Target = struct { position: Position, url: ?[]const u8 = null };

    const PendingOpenLink = struct {
        controller: *LinkDetector,
        allocator: Allocator,
        host: OpenUrlHost,
        arena: std.heap.ArenaAllocator,
        editor: *Editor,
        targets: []Target = &.{},
        features: *LanguageFeaturesService,
        registry_listener: ?usize = null,
        language_listener: ?usize = null,
        requesting: bool = false,
        synchronous_result: ?anyerror!?languages.LinksList = null,
        providers: []const languages.LinkProvider = &.{},
        next_index: usize = 0,
        active_provider: ?languages.LinkProvider = null,
        request: ?IDisposable = null,
        finished: bool = false,

        fn onProvidersChanged(_: usize, self: *PendingOpenLink) !void {
            self.deinit();
        }

        fn onLanguageChanged(_: @import("../../../common/textModelEvents.zig").ModelLanguageChangedEvent, self: *PendingOpenLink) !void {
            self.deinit();
        }

        fn ready(context: *anyopaque, result: anyerror!?languages.LinksList) void {
            const self: *PendingOpenLink = @ptrCast(@alignCast(context));
            if (self.finished) return;
            if (self.requesting) {
                self.synchronous_result = result;
                return;
            }
            self.request = null;
            const list = result catch {
                self.requestNext();
                return;
            };
            if (list) |links| {
                if (self.open(links)) return;
            }
            self.requestNext();
        }

        fn requestNext(self: *PendingOpenLink) void {
            while (self.next_index < self.providers.len) {
                const provider = self.providers[self.next_index];
                self.next_index += 1;
                self.active_provider = provider;
                if (provider.request_links) |request| {
                    self.requesting = true;
                    self.request = request(
                        provider.context,
                        self.arena.allocator(),
                        self.editor.model.interface(),
                        .{ .context = self, .complete = ready },
                    ) catch null;
                    self.requesting = false;
                    if (self.synchronous_result) |completion| {
                        self.request = null;
                        self.synchronous_result = null;
                        if (completion catch null) |links| if (self.open(links)) return;
                        continue;
                    }
                    if (self.request == null) continue;
                    return;
                }
                const result = provider.provide_links(
                    provider.context,
                    self.arena.allocator(),
                    self.editor.model.interface(),
                    .None,
                ) catch continue;
                if (result) |links| {
                    if (self.open(links)) return;
                }
            }
            self.finish();
        }

        fn open(self: *PendingOpenLink, list: languages.LinksList) bool {
            const arena = self.arena.allocator();
            var complete = true;
            for (self.targets) |*target| {
                if (target.url != null) continue;
                for (list.links) |link| {
                    if (!link.range.containsPosition(&target.position)) continue;
                    var resolved = link;
                    if (resolved.url == null) {
                        const resolve = self.active_provider.?.resolve_link orelse continue;
                        resolved = (resolve(self.active_provider.?.context, arena, link, .None) catch null) orelse continue;
                    }
                    target.url = arena.dupe(u8, resolved.url orelse continue) catch null;
                    break;
                }
                if (target.url == null) complete = false;
            }
            if (list.disposable) |disposable| disposable.dispose();
            if (complete) self.finish();
            return complete;
        }

        fn finish(self: *PendingOpenLink) void {
            // An opener can replace the model or dispose the source editor.
            self.detach();
            defer self.destroy();
            var found = false;
            for (self.targets) |target| {
                const url = target.url orelse continue;
                found = true;
                self.host.open_url(self.host.context, url) catch |err| std.log.scoped(.links).warn("Cannot open link: {s}", .{@errorName(err)});
            }
            if (!found) self.editor.setMessage("No link at cursor", .{});
        }

        fn detach(self: *PendingOpenLink) void {
            self.finished = true;
            self.controller.pending = null;
            if (self.registry_listener) |id| self.features.link_provider.on_did_change.unlisten(id);
            if (self.language_listener) |id| self.editor.model.removeDidChangeLanguageListener(id);
            if (self.request) |request| request.dispose();
        }

        fn deinit(self: *PendingOpenLink) void {
            self.detach();
            self.destroy();
        }

        fn destroy(self: *PendingOpenLink) void {
            const allocator = self.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }
    };
};

pub fn parseLinkUrlRange(url: []const u8) ?Range {
    const hash = std.mem.indexOfScalar(u8, url, '#') orelse return null;
    var fragment = url[hash + 1 ..];
    if (fragment.len == 0 or (fragment[0] != 'L' and fragment[0] != 'l')) return null;
    fragment = fragment[1..];
    const comma = std.mem.indexOfScalar(u8, fragment, ',');
    const line_text = if (comma) |index| fragment[0..index] else fragment;
    if (line_text.len == 0) return null;
    const line = std.fmt.parseInt(usize, line_text, 10) catch return null;
    var column: usize = 1;
    if (comma) |index| {
        const rest = fragment[index + 1 ..];
        const dash = std.mem.indexOfScalar(u8, rest, '-');
        const col_text = if (dash) |end| rest[0..end] else rest;
        if (col_text.len > 0) column = std.fmt.parseInt(usize, col_text, 10) catch 1;
    }
    return Range.init(line, column, line, column);
}
