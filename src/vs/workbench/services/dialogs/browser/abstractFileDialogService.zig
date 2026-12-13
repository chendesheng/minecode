// Port of the save confirmation and simplified open dialogs in src/vs/workbench/services/dialogs/browser/abstractFileDialogService.ts.
// Dialog labels have no browser mnemonics in the terminal. A completion callback
// replaces the awaited IPromptResult, with its ownership transferred on success.
// Like simpleFileDialog.ts, only the latest directory read updates the picker,
// and an accept received while it is busy runs after that update.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");

pub const SaveConfirmHandler = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, dialogs.ConfirmResult) void,
    dispose: ?*const fn (*anyopaque) void = null,
};

pub fn showSaveConfirm(allocator: std.mem.Allocator, dialog_service: dialogs.IDialogService, file_names: []const []const u8, handler: SaveConfirmHandler) !?dialogs.IDialogHandle {
    var prompt = (try dialogs.saveConfirmPrompt(allocator, file_names)) orelse {
        handler.complete(handler.context, .DONT_SAVE);
        if (handler.dispose) |dispose| dispose(handler.context);
        return null;
    };
    defer prompt.deinit();
    const callback = try allocator.create(Callback);
    errdefer allocator.destroy(callback);
    callback.* = .{ .allocator = allocator, .handler = handler, .dialogs = dialog_service };
    return try dialog_service.prompt(.{
        .message = prompt.message,
        .detail = prompt.detail,
        .buttons = &.{ prompt.save_label, dialogs.dont_save_label, dialogs.cancel_label },
    }, .{ .context = callback, .complete = Callback.complete, .dispose = Callback.dispose });
}

const Callback = struct {
    allocator: std.mem.Allocator,
    handler: SaveConfirmHandler,
    dialogs: dialogs.IDialogService,

    fn complete(context: *anyopaque, selected: ?usize) void {
        const self: *Callback = @ptrCast(@alignCast(context));
        const result: dialogs.ConfirmResult = switch (selected orelse 2) {
            0 => .SAVE,
            1 => .DONT_SAVE,
            else => .CANCEL,
        };
        if (self.dialogs.on_did_confirm_save) |event| event.fire(result) catch {};
        self.handler.complete(self.handler.context, result);
    }

    fn dispose(context: *anyopaque) void {
        const self: *Callback = @ptrCast(@alignCast(context));
        if (self.handler.dispose) |cleanup| cleanup(self.handler.context);
        self.allocator.destroy(self);
    }
};

const quick = @import("../../../../platform/quickinput/common/quickInput.zig");
const files = @import("../../../../platform/files/common/files.zig");
const editor = @import("../../editor/common/editorService.zig");
const host = @import("../../host/browser/host.zig");
const workspace = @import("../../workspaces/common/workspaceContextService.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
pub const OpenKind = enum { file, folder, either, workspace };

pub const OpenServices = struct {
    files: *files.IFileService,
    editors: *editor.IEditorService,
    window: *host.IHostService,
    workspace: *workspace.WorkspaceContextService,

    pub fn init(accessor: Accessor) !OpenServices {
        return .{ .files = try accessor.get(files.file_service_id), .editors = try accessor.get(editor.editor_service_id), .window = try accessor.get(host.host_service_id), .workspace = try accessor.get(workspace.workspace_context_service_id) };
    }

    pub fn open(self: OpenServices, kind: OpenKind, path: []const u8) !void {
        const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = path } };
        const stat = try self.files.stat(uri);
        if (files.FileType.isDirectory(stat.type)) {
            if (kind != .folder and kind != .either) return error.ExpectedFile;
            return self.window.openWindow(.{ .workspace = .{ .folders = &.{path} } });
        }
        if (kind == .folder) return error.ExpectedDirectory;
        if (kind != .workspace) return self.editors.requestOpenEditor(path, .{}, .active);
        if (!std.ascii.endsWithIgnoreCase(path, ".code-workspace")) return error.ExpectedWorkspaceFile;
        var arena = std.heap.ArenaAllocator.init(self.workspace.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const content = try self.files.readFile(a, uri);
        const stripped = try @import("../../../../platform/configuration/common/configurationModels.zig").stripJsoncCow(a, content);
        const Folder = struct { name: ?[]const u8 = null, path: ?[]const u8 = null, uri: ?[]const u8 = null };
        const data = try std.json.parseFromSliceLeaky(struct { folders: []Folder }, a, stripped.slice, .{ .ignore_unknown_fields = true });
        var folders: std.ArrayList([]const u8) = .empty;
        var names: std.ArrayList(?[]const u8) = .empty;
        for (data.folders) |entry| {
            const p = if (entry.path) |p| p else if (entry.uri) |encoded| blk: {
                const resource = try std.Uri.parse(encoded);
                if (!std.mem.eql(u8, resource.scheme, "file")) return error.UnsupportedWorkspaceFolder;
                break :blk try @import("../../../../base/common/stdUri.zig").fsPath(resource, a);
            } else return error.InvalidWorkspaceFolder;
            try names.append(a, entry.name);
            try folders.append(a, try std.fs.path.resolve(a, &.{ std.fs.path.dirname(path) orelse path, p }));
        }
        try self.window.openWindow(.{ .workspace = .{ .folders = folders.items, .names = names.items, .configuration = path } });
    }
};

pub fn pickAndOpen(accessor: Accessor, kind: OpenKind) !void {
    const services = try OpenServices.init(accessor);
    const a = services.workspace.allocator;
    const dialog = try a.create(PathDialog);
    errdefer a.destroy(dialog);
    const folders = services.workspace.getWorkspace().folders.items;
    const env = try accessor.get(@import("../../environment/common/environmentService.zig").workbench_environment_service_id);
    dialog.* = .{ .arena = .init(a), .entries = .init(a), .services = services, .input = try accessor.get(quick.quick_input_service_id), .kind = kind, .base = if (folders.len != 0) folders[0].resource else env.cwd };
    errdefer dialog.arena.deinit();
    errdefer dialog.entries.deinit();
    dialog.base = try dialog.arena.allocator().dupe(u8, dialog.base);
    const title = switch (kind) {
        .file => "Open File",
        .folder => "Open Folder",
        .either => "Open",
        .workspace => "Open Workspace from File",
    };
    try dialog.input.showSession(.{ .title = title, .placeholder = "Enter a path or choose an entry", .free_input = true, .items = try dialog.list(dialog.entries.allocator(), "") }, .{ .context = dialog, .on_hide = PathDialog.hidden, .on_value = PathDialog.changed, .on_accept = PathDialog.accept });
}

const PathDialog = struct {
    refs: usize = 1,
    pending_listing: ?*std.heap.ArenaAllocator = null,
    accept_pending: bool = false,
    arena: std.heap.ArenaAllocator,
    entries: std.heap.ArenaAllocator,
    services: OpenServices,
    input: *quick.IQuickInputService,
    kind: OpenKind,
    base: []const u8,

    fn list(self: *PathDialog, a: std.mem.Allocator, value: []const u8) ![]const quick.QuickPickItem {
        const dir = if (value.len > 0 and std.fs.path.isSep(value[value.len - 1])) value else std.fs.path.dirname(value) orelse "";
        const filter = if (dir.len == value.len) "" else std.fs.path.basename(value);
        const path = try std.fs.path.resolve(a, &.{ self.base, dir });
        var items: std.ArrayList(quick.QuickPickItem) = .empty;
        if (self.kind == .folder or self.kind == .either) try items.append(a, .{ .item = .{ .id = "open-current-folder", .label = "Open this folder", .description = path, .always_show = true } });
        const parent = std.fs.path.dirname(path) orelse path;
        try items.append(a, .{ .item = .{ .id = try withSlash(a, parent), .label = "..", .always_show = true } });
        const entries = self.services.files.readDirectory(a, .{ .scheme = "file", .path = .{ .raw = path } }) catch return items.items;
        support_sort.stable(files.DirectoryEntry, entries, {}, struct {
            fn less(_: void, left: files.DirectoryEntry, right: files.DirectoryEntry) bool {
                const l = files.FileType.isDirectory(left.type);
                const r = files.FileType.isDirectory(right.type);
                return if (l != r) l else std.mem.lessThan(u8, left.name, right.name);
            }
        }.less);
        for (entries) |entry| {
            const is_dir = files.FileType.isDirectory(entry.type);
            if (!is_dir and (self.kind == .folder or (self.kind == .workspace and !std.ascii.endsWithIgnoreCase(entry.name, ".code-workspace")))) continue;
            if (!std.ascii.startsWithIgnoreCase(entry.name, filter)) continue;
            const full = try std.fs.path.join(a, &.{ path, entry.name });
            try items.append(a, .{ .item = .{ .label = if (is_dir) try withSlash(a, entry.name) else entry.name, .id = if (is_dir) try withSlash(a, full) else full, .always_show = true } });
        }
        return items.items;
    }

    fn withSlash(a: std.mem.Allocator, p: []const u8) ![]const u8 {
        if (p.len > 0 and std.fs.path.isSep(p[p.len - 1])) return p;
        return std.mem.concat(a, u8, &.{ p, std.fs.path.sep_str });
    }
    fn changed(ctx: *anyopaque, value: []const u8) void {
        const self: *PathDialog = @ptrCast(@alignCast(ctx));
        self.refs += 1;
        defer self.release();
        // Each suspended read owns its query and result storage. A newer edit
        // or closing the picker supersedes this request before it can publish.
        var listing = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer listing.deinit();
        self.pending_listing = &listing;
        defer if (self.pending_listing == &listing) {
            self.pending_listing = null;
            self.accept_pending = false;
        };
        const query = listing.allocator().dupe(u8, value) catch return;
        const items = self.list(listing.allocator(), query) catch return;
        if (self.pending_listing != &listing) return;
        self.pending_listing = null;
        const accept_requested = self.accept_pending;
        self.accept_pending = false;

        // The picker borrows its rows until updateSession replaces them.
        std.mem.swap(std.heap.ArenaAllocator, &self.entries, &listing);
        const visible = self.input.updateSession(self, .{ .items = items, .active_id = "", .validation_message = "" }) catch {
            self.input.hideSession(self);
            return;
        };
        if (visible and accept_requested) accept(self, query, &.{});
    }
    fn accept(ctx: *anyopaque, value: []const u8, selection: []const []const u8) void {
        const self: *PathDialog = @ptrCast(@alignCast(ctx));
        self.refs += 1;
        defer self.release();
        if (self.pending_listing != null) {
            self.accept_pending = true;
            return;
        }
        var temp = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer temp.deinit();
        const open_here = selection.len != 0 and std.mem.eql(u8, selection[0], "open-current-folder");
        const raw = if (open_here) (if (value.len > 0 and std.fs.path.isSep(value[value.len - 1])) value else std.fs.path.dirname(value) orelse ".") else if (selection.len != 0) selection[0] else value;
        if (raw.len == 0) return;
        const path = std.fs.path.resolve(temp.allocator(), &.{ self.base, raw }) catch return;
        if (!open_here and selection.len != 0 and std.fs.path.isSep(raw[raw.len - 1])) {
            const owned = withSlash(temp.allocator(), path) catch return;
            _ = self.input.updateSession(self, .{ .value = owned }) catch return;
            changed(self, owned);
            return;
        }
        self.services.open(self.kind, path) catch |err| {
            _ = self.input.updateSession(self, .{ .validation_message = @errorName(err) }) catch {};
            return;
        };
        self.input.hideSession(self);
    }
    fn hidden(ctx: *anyopaque) void {
        const self: *PathDialog = @ptrCast(@alignCast(ctx));
        self.pending_listing = null;
        self.accept_pending = false;
        self.release();
    }
    fn release(self: *PathDialog) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        const a = self.arena.child_allocator;
        self.entries.deinit();
        self.arena.deinit();
        a.destroy(self);
    }
};
