// Port of src/vs/editor/browser/services/openerService.ts.
// The terminal dispatches external URLs through the native async opener.
// Widget resource opens retain deferred delivery to avoid disposing a DOM
// target during its event. URL commands require explicit caller opt-in.
const std = @import("std");
const opener = @import("../../../platform/opener/common/opener.zig");
const uri = @import("../../../base/common/stdUri.zig");
const commands_mod = @import("../../common/languages.zig");
const editors_mod = @import("codeEditorService.zig");
const Range = @import("../../common/core/range.zig").Range;

pub const OpenerService = struct {
    allocator: std.mem.Allocator,
    editors: *const editors_mod.ICodeEditorService,
    commands: commands_mod.CommandHost,
    external: ?*opener.ExternalOpener = null,
    resources: opener.IOpenerService,

    pub fn interface(self: *OpenerService) opener.IOpenerService {
        return .{ .context = self, .open_url = open, .open_resource = openResource };
    }

    fn openResource(context: *anyopaque, resource: uri.Components, selection: ?@import("../../../platform/editor/common/editor.zig").ITextEditorSelection) void {
        const self: *OpenerService = @ptrCast(@alignCast(context));
        self.resources.open(resource, selection);
    }

    fn open(context: *anyopaque, url: []const u8, options: opener.OpenOptions) !void {
        const self: *OpenerService = @ptrCast(@alignCast(context));
        const target = try std.Uri.parse(url);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        if (std.ascii.eqlIgnoreCase(target.scheme, "command")) {
            if (options.allow_commands) try CommandOpener.open(self.commands, arena, target);
            return;
        }
        if (opener.isExternalLink(url)) {
            const external = self.external orelse return error.OpenerUnavailable;
            return external.requestOpen(url);
        }
        try EditorOpener.open(self.editors.*, arena, target, options);
    }
};

const CommandOpener = struct {
    fn open(commands: commands_mod.CommandHost, arena: std.mem.Allocator, target: std.Uri) !void {
        const id = try uri.path(target, arena);
        const query = try uri.query(target, arena);
        const decoded = try (std.Uri.Component{ .percent_encoded = query }).toRawMaybeAlloc(arena);
        const args = std.json.parseFromSliceLeaky(std.json.Value, arena, decoded, .{}) catch
            std.json.parseFromSliceLeaky(std.json.Value, arena, query, .{}) catch
            return commands.execute(commands.context, .{ .id = id });
        var array = std.json.Array.init(arena);
        if (args == .array) array = args.array else try array.append(args);
        try commands.execute(commands.context, .{ .id = id, .arguments = if (array.items.len == 0) null else .{ .array = array } });
    }
};

const EditorOpener = struct {
    fn open(editors: editors_mod.ICodeEditorService, arena: std.mem.Allocator, target: std.Uri, options: opener.OpenOptions) !void {
        const extracted = opener.extractSelection(.{ .scheme = target.scheme, .fragment = try uri.fragment(target, arena) });
        var resource = target;
        if (extracted.selection != null) resource.fragment = null;
        try editors.openCodeEditor(.{
            .resource = resource,
            .selection_utf16 = if (extracted.selection) |s| Range.init(s.start_line_number, s.start_column, s.end_line_number orelse s.start_line_number, s.end_column orelse s.start_column) else null,
            .side_by_side = options.open_to_side,
            .preserve_focus = options.editor_options.preserve_focus,
        });
    }
};
