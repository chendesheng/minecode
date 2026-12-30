// Helix picker and buffer-navigation actions implemented on top of the
// generic built-in extension API.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extension_api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const modal_host = @import("../../../vs/editor/contrib/modal/common/modalHost.zig");
const helix_selection = @import("../../../vs/editor/contrib/helix/browser/helixSelection.zig");
const Range = @import("../../../vs/editor/common/core/range.zig").Range;
const Selection = @import("../../../vs/editor/common/core/selection.zig").Selection;
const TextModel = @import("../../../vs/editor/common/model/textModel.zig").TextModel;

const Action = modal_host.WindowAction;

pub const HelixPickers = struct {
    allocator: Allocator,
    context: extension_api.IExtensionContext,
    current: ?*Pick = null,
    directory: ?[]u8 = null,
    filter: []const u8 = "",

    pub fn init(allocator: Allocator, context: extension_api.IExtensionContext) HelixPickers {
        return .{
            .allocator = allocator,
            .context = context,
        };
    }

    pub fn deinit(self: *HelixPickers) void {
        if (self.current != null) self.context.window.hideQuickPick();
        if (self.directory) |path| self.allocator.free(path);
        self.allocator.free(self.filter);
    }

    pub fn runAction(context: *anyopaque, action: Action, repeat: bool) anyerror!?[]const u8 {
        const self: *HelixPickers = @ptrCast(@alignCast(context));
        return self.run(action, repeat);
    }

    pub fn run(self: *HelixPickers, action: Action, repeat: bool) !?[]const u8 {
        const window = self.context.window;
        if (!window.hasActiveGroup()) return "Helix: no active group";
        const has_buffer = window.hasActiveBuffer();
        // Workspace pickers and window actions work in an empty group.
        // Guard buffer-relative actions even when repeating a cached pick.
        if (!has_buffer) switch (action) {
            .file_picker_in_current_buffer_directory, .file_explorer_in_current_buffer_directory, .diagnostics_picker, .goto_last_accessed_file, .goto_last_modified_file => return "Helix: no active buffer",
            else => {},
        };
        switch (action) {
            .transpose_view => {
                _ = window.transposeActiveGroup();
                return null;
            },
            .goto_last_accessed_file => {
                if (try window.gotoLastAccessedBuffer()) return null;
                return "Helix: no last accessed buffer";
            },
            .goto_last_modified_file => {
                if (try window.gotoLastModifiedBuffer()) return null;
                return "Helix: no last modified buffer";
            },
            else => {},
        }
        const root = if (repeat and self.directory != null) self.directory.? else switch (action) {
            .file_picker_in_current_buffer_directory, .file_explorer_in_current_buffer_directory => std.fs.path.dirname(window.activeBufferPath() orelse return "Helix: current buffer has no path") orelse return "Helix: current buffer has no parent directory",
            else => if (window.working_directory_fn) |read| read(window.context) orelse "." else ".",
        };
        try self.show(action, root, repeat);
        return null;
    }

    fn show(self: *HelixPickers, action: Action, root: []const u8, repeat: bool) !void {
        const pick = try self.allocator.create(Pick);
        pick.* = .{ .owner = self, .action = action, .arena = .init(self.allocator) };
        errdefer pick.destroy();
        const a = pick.arena.allocator();
        const dir = try a.dupe(u8, root);
        const title: []const u8 = switch (action) {
            .file_explorer_in_current_directory, .file_explorer_in_current_buffer_directory => blk: {
                try pick.explore(dir);
                break :blk try std.fmt.allocPrint(a, "Explore {s}", .{dir});
            },
            .file_picker_in_current_directory, .file_picker_in_current_buffer_directory => blk: {
                try pick.files(dir);
                break :blk try std.fmt.allocPrint(a, "Files in {s}", .{dir});
            },
            .buffer_picker => blk: {
                for (try self.context.window.listOpenBuffers(a)) |buf| {
                    try pick.add(buf.label, buf.path, .{ .buffer = buf.id });
                }
                break :blk "Buffers";
            },
            .jumplist_picker => blk: {
                for (try self.context.history.listNavigationEntries(a)) |entry| {
                    const label = if (entry.line != null and entry.column != null)
                        try std.fmt.allocPrint(a, "{s}:{d}:{d}", .{ std.fs.path.basename(entry.path), entry.line.?, entry.column.? })
                    else
                        std.fs.path.basename(entry.path);
                    try pick.add(label, entry.path, .{ .jump = entry.id });
                }
                break :blk "Jump list";
            },
            .changed_file_picker => blk: {
                for (try self.context.workspace.changedFiles(a)) |changed| {
                    const label = try std.fmt.allocPrint(a, "{s}  {s}", .{ changed.letter, std.fs.path.basename(changed.path) });
                    try pick.add(label, changed.path, .{ .file = changed.path });
                }
                break :blk "Changed files";
            },
            .diagnostics_picker => blk: {
                if (self.context.editors.activeTextEditor()) |editor| {
                    for (try self.context.window.activeDiagnostics(a)) |diag| {
                        const location = try std.fmt.allocPrint(a, "{d}:{d}", .{ diag.range.startLineNumber, diag.range.startColumn });
                        try pick.add(diag.message, location, .{ .diagnostic = .{ .model = editor.model, .range = diag.range } });
                    }
                }
                break :blk "Document diagnostics";
            },
            else => unreachable,
        };
        const next = try self.allocator.dupe(u8, dir);
        errdefer self.allocator.free(next);
        try self.context.window.showQuickPick(pick.items.items, .{
            .placeholder = title,
            .no_results_label = "No matching items",
            .match_on_description = true,
            .value = if (repeat) self.filter else "",
            .context = pick,
            .on_accept = Pick.accept,
            .on_cleanup = Pick.cleanup,
        });
        if (self.directory) |old| self.allocator.free(old);
        self.directory = next;
        self.current = pick;
    }
};

const Pick = struct {
    const Target = union(enum) {
        file: []const u8,
        folder: []const u8,
        buffer: usize,
        jump: usize,
        diagnostic: struct { model: *TextModel, range: Range },
    };

    owner: *HelixPickers,
    arena: std.heap.ArenaAllocator,
    action: Action,
    items: std.ArrayList(extension_api.QuickPickItem) = .empty,
    targets: std.ArrayList(Target) = .empty,

    fn destroy(self: *Pick) void {
        self.arena.deinit();
        self.owner.allocator.destroy(self);
    }

    fn saveFilter(self: *Pick, value: []const u8) void {
        const owner = self.owner;
        if (owner.current != self) return;
        owner.current = null;
        const saved = owner.allocator.dupe(u8, value) catch return;
        owner.allocator.free(owner.filter);
        owner.filter = saved;
    }

    fn cleanup(ctx: *anyopaque, value: []const u8) void {
        const self: *Pick = @ptrCast(@alignCast(ctx));
        self.saveFilter(value);
        self.destroy();
    }

    fn add(self: *Pick, label: []const u8, description: []const u8, target: Target) !void {
        const a = self.arena.allocator();
        const id = try std.fmt.allocPrint(a, "{d}", .{self.targets.items.len});
        try self.items.append(a, .{ .id = id, .label = try a.dupe(u8, label), .description = try a.dupe(u8, description) });
        try self.targets.append(a, target);
    }

    fn accept(ctx: *anyopaque, item_id: []const u8, value: []const u8) !void {
        const self: *Pick = @ptrCast(@alignCast(ctx));
        const owner = self.owner;
        self.saveFilter(value);
        const index = std.fmt.parseInt(usize, item_id, 10) catch return;
        if (index >= self.targets.items.len) return;
        switch (self.targets.items[index]) {
            .file => |path| try owner.context.window.openPath(path),
            .folder => |path| try owner.show(self.action, path, false),
            .buffer => |id| try owner.context.window.activateOpenBuffer(id),
            .jump => |id| owner.context.history.restoreNavigationEntry(id),
            .diagnostic => |hit| {
                const editor = owner.context.editors.activeTextEditor() orelse return;
                if (editor.model != hit.model) return;
                const r = editor.model.validateRange(hit.range);
                const end = if (r.isEmpty()) r.endPosition() else try helix_selection.prevGraphemePosition(editor.model, r.endPosition());
                try editor.setSelections(&.{Selection.init(r.startLineNumber, r.startColumn, end.lineNumber, end.column)});
                editor.ensureCursorVisible();
            },
        }
    }

    fn explore(self: *Pick, root: []const u8) !void {
        const a = self.arena.allocator();
        const io = self.owner.context.window.io orelse return error.Unsupported;
        const path = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
        var dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
        defer dir.close(io);
        if (std.fs.path.dirname(path)) |parent| try self.add("..", parent, .{ .folder = parent });
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (std.mem.eql(u8, entry.name, ".git")) continue;
            const absolute = try std.fs.path.join(a, &.{ path, entry.name });
            if (entry.kind == .directory) {
                try self.add(try std.fmt.allocPrint(a, "{s}/", .{entry.name}), "", .{ .folder = absolute });
            } else if (entry.kind == .file or entry.kind == .sym_link) {
                try self.add(entry.name, "", .{ .file = absolute });
            }
        }
    }

    fn files(self: *Pick, root: []const u8) !void {
        const a = self.arena.allocator();
        for (try self.owner.context.workspace.listFiles(a, root)) |match| {
            const absolute = try std.fs.path.join(a, &.{ match.base, match.relative_path });
            try self.add(std.fs.path.basename(match.relative_path), std.fs.path.dirname(match.relative_path) orelse "", .{ .file = absolute });
        }
    }
};
