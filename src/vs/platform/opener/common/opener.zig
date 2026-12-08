// Terminal external-open boundary for `src/vs/platform/opener/common/opener.ts`.
// There is no browser navigation window. External web links go to the system
// browser using an argv call; file and command links are handled by registered
// workbench openers.
const std = @import("std");
const builtin = @import("builtin");
const components = @import("../../../base/common/stdUri.zig").Components;
const dispatch = @import("../../../base/common/windowDispatch.zig");
const ITextEditorSelection = @import("../../editor/common/editor.zig").ITextEditorSelection;

pub const opener_service_id = @import("../../instantiation/common/instantiation.zig").ServiceIdentifier(IOpenerService, "openerService");

/// URI and editor options subset of the upstream IOpenerService. The host
/// owns URI resolution, dispatch and the external-browser boundary. Selection
/// coordinates are those of the target URI (one-based UTF-16).
pub const IOpenerService = struct {
    context: *anyopaque,
    open_resource: *const fn (*anyopaque, components, ?ITextEditorSelection) void,
    pub fn open(self: IOpenerService, resource: components, selection: ?ITextEditorSelection) void {
        self.open_resource(self.context, resource, selection);
    }
};
/// Port of upstream extractSelection: line and optional column/range
/// fragments (#L73,84-L83,52) are consumed before opening a text resource.
pub fn extractSelection(resource: components) struct { resource: components, selection: ?ITextEditorSelection } {
    var fragment = resource.fragment;
    if (fragment.len > 0 and fragment[0] == 'L') fragment = fragment[1..];
    const line = consumeNumber(&fragment) orelse return .{ .resource = resource, .selection = null };
    var selection = ITextEditorSelection.point(line, consumeColumn(&fragment));
    if (fragment.len > 0 and fragment[0] == '-') {
        fragment = fragment[1..];
        if (fragment.len > 0 and fragment[0] == 'L') fragment = fragment[1..];
        if (consumeNumber(&fragment)) |end| {
            selection.end_line_number = end;
            selection.end_column = consumeColumn(&fragment);
        }
    }
    var target = resource;
    target.fragment = "";
    return .{ .resource = target, .selection = selection };
}

fn consumeNumber(fragment: *[]const u8) ?usize {
    var length: usize = 0;
    while (length < fragment.*.len and std.ascii.isDigit(fragment.*[length])) : (length += 1) {}
    if (length == 0) return null;
    const number = std.fmt.parseInt(usize, fragment.*[0..length], 10) catch return null;
    fragment.* = fragment.*[length..];
    return number;
}

fn consumeColumn(fragment: *[]const u8) usize {
    if (fragment.*.len == 0 or fragment.*[0] != ',') return 1;
    var rest = fragment.*[1..];
    const number = consumeNumber(&rest) orelse return 1;
    fragment.* = rest;
    return number;
}

pub fn openExternal(allocator: std.mem.Allocator, io: std.Io, url: []const u8) !bool {
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return false;
    const opener = switch (builtin.os.tag) {
        .macos => "/usr/bin/open",
        .linux => try @import("../../terminal/node/terminalProfiles.zig").findTerminalExecutable(allocator, io, "xdg-open") orelse return false,
        else => return false,
    };
    defer if (builtin.os.tag == .linux) allocator.free(opener);
    const result = try std.process.run(allocator, io, .{ .argv = &.{ opener, url }, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096), .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// Native counterpart of OpenerService's asynchronous external opener. The
/// request owns the URL and only the subprocess work runs on the worker.
pub const ExternalOpener = struct {
    allocator: std.mem.Allocator,
    window: *dispatch.Queue,
    io: std.Io,
    jobs: std.Io.Group = .init,

    pub fn open(self: *ExternalOpener, url: []const u8) !bool {
        return dispatch.workerCall(self.window.io, openExternal, .{ self.allocator, self.io, url });
    }

    pub fn requestOpen(self: *ExternalOpener, url: []const u8) !void {
        const owned = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(owned);
        try self.jobs.concurrent(self.window.io, run, .{ self, owned });
    }

    fn run(self: *ExternalOpener, url: []u8) void {
        defer self.allocator.free(url);
        _ = self.open(url) catch false;
    }

    pub fn cancel(self: *ExternalOpener) void {
        self.jobs.cancel(self.window.io);
    }
};
