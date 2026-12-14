// Port of `src/vs/editor/contrib/links/browser/links.ts` (cursor link
// opening and `#L<line>,<col>` URL fragment parsing).
//
// Queries registered `LinkProvider`s synchronously or asynchronously for the
// active editor cursor position, resolves lazy link targets, and delegates
// URL opening to the host callback.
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

pub const OpenLinkController = struct {
    pending: ?*PendingOpenLink = null,

    pub fn deinit(self: *OpenLinkController) void {
        if (self.pending) |pending| pending.deinit();
    }

    pub fn openLinkAtCursor(
        self: *OpenLinkController,
        allocator: Allocator,
        editor: *Editor,
        features: *LanguageFeaturesService,
        host: OpenUrlHost,
    ) !void {
        if (self.pending) |pending| pending.deinit();

        const pending = try allocator.create(PendingOpenLink);
        pending.* = .{
            .controller = self,
            .allocator = allocator,
            .host = host,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .editor = editor,
            .position = editor.modelCursorPosition(),
        };
        self.pending = pending;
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

    const PendingOpenLink = struct {
        controller: *OpenLinkController,
        allocator: Allocator,
        host: OpenUrlHost,
        arena: std.heap.ArenaAllocator,
        editor: *Editor,
        position: Position,
        providers: []const languages.LinkProvider = &.{},
        next_index: usize = 0,
        active_provider: ?languages.LinkProvider = null,
        request: ?IDisposable = null,
        finished: bool = false,

        fn ready(context: *anyopaque, result: anyerror!?languages.LinksList) void {
            const self: *PendingOpenLink = @ptrCast(@alignCast(context));
            if (self.finished) return;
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
                    self.request = request(
                        provider.context,
                        self.arena.allocator(),
                        self.editor.model.interface(),
                        .{ .context = self, .complete = ready },
                    ) catch continue;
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
            self.finish("No link at cursor");
        }

        fn open(self: *PendingOpenLink, list: languages.LinksList) bool {
            var cursor = self.position;
            var selected: ?*const languages.ILink = null;
            for (list.links) |*link| {
                if (link.range.containsPosition(&cursor)) {
                    selected = link;
                    break;
                }
            }
            if (selected) |link| {
                var resolved = link.*;
                if (resolved.url == null) {
                    if (self.active_provider.?.resolve_link) |resolve| {
                        if (resolve(self.active_provider.?.context, self.arena.allocator(), resolved, .None) catch null) |value| {
                            resolved = value;
                        }
                    }
                }
                if (resolved.url) |url| {
                    self.host.open_url(self.host.context, url) catch |err| self.editor.setMessage("Cannot open link: {s}", .{@errorName(err)});
                    if (list.disposable) |disposable| disposable.dispose();
                    self.finish(null);
                    return true;
                }
            }
            if (list.disposable) |disposable| disposable.dispose();
            return false;
        }

        fn finish(self: *PendingOpenLink, message: ?[]const u8) void {
            if (message) |text| self.editor.setMessage("{s}", .{text});
            self.deinit();
        }

        fn deinit(self: *PendingOpenLink) void {
            if (self.finished) return;
            self.finished = true;
            if (self.request) |request| request.dispose();
            if (self.controller.pending == self) self.controller.pending = null;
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
