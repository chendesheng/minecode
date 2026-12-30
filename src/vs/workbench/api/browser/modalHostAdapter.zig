// Workbench adapters from the built-in extension host interfaces to the
// narrow editor-owned modal host contracts.
const extension_api = @import("../common/extensionApi.zig");
const modal_host = @import("../../../editor/contrib/modal/common/modalHost.zig");

pub fn window(service: extension_api.IWindowService) modal_host.IWindowService {
    return .{
        .context = service.context,
        .set_message_fn = service.set_message_fn,
        .close_active_group_fn = service.close_active_group_fn,
        .force_close_active_group_fn = service.force_close_active_group_fn,
        .open_path_fn = service.open_path_fn,
        .switch_tab_fn = service.switch_tab_fn,
        .io = service.io,
        .working_directory_fn = service.working_directory_fn,
        .modal_action_fn = service.modal_action_fn,
    };
}

pub fn commands(service: extension_api.ICommandService) modal_host.ICommandService {
    return .{
        .context = service.context,
        .execute_fn = service.execute_fn,
        .execute_with_argument_fn = service.execute_with_argument_fn,
        .execute_with_completion_fn = service.execute_with_completion_fn,
    };
}

pub fn history(service: extension_api.IHistoryService) modal_host.IHistoryService {
    return .{
        .context = service.context,
        .record_navigation_fn = service.record_navigation_fn,
        .go_back_fn = service.go_back_fn,
        .go_forward_fn = service.go_forward_fn,
    };
}

/// Extracts printable text from a `"type"` command invocation (typed
/// `TypeCommandArgs` or JSON `{ "text": "..." }`).
pub fn typeTextFromArgument(argument: extension_api.CommandArgument) ?[]const u8 {
    if (argument.as(extension_api.TypeCommandArgs)) |typed| return typed.text;
    if (argument.jsonArguments()) |values| {
        if (values.len > 0 and values[0] == .object) {
            if (values[0].object.get("text")) |text| {
                if (text == .string) return text.string;
            }
        }
    }
    if (argument.as(std.json.Value)) |value| {
        if (value.* == .object) {
            if (value.object.get("text")) |text| {
                if (text == .string) return text.string;
            }
        }
    }
    return null;
}

/// Extracts the key descriptor string from a modal keybinding command's `args`.
pub fn keyNameFromArgument(argument: extension_api.CommandArgument) ?[]const u8 {
    if (argument.jsonArguments()) |values| {
        if (values.len > 0 and values[0] == .string) return values[0].string;
    }
    if (argument.as(std.json.Value)) |value| {
        if (value.* == .string) return value.string;
    }
    return null;
}

/// Converts an explicit modal keybinding arg (e.g. `"escape"`, `"ctrl+w"`,
/// `"alt+shift+down"`, `"alt+:"`) into a `KeyInputEvent` for Vim/Helix engines.
pub fn keyInputEventFromName(name: []const u8) ?extension_api.KeyInputEvent {
    var rest = name;
    var mods: @import("ui").input.Modifiers = .{};
    while (true) {
        if (std.mem.startsWith(u8, rest, "ctrl+")) {
            mods.ctrl = true;
            rest = rest["ctrl+".len..];
        } else if (std.mem.startsWith(u8, rest, "alt+")) {
            mods.alt = true;
            rest = rest["alt+".len..];
        } else if (std.mem.startsWith(u8, rest, "shift+")) {
            mods.shift = true;
            rest = rest["shift+".len..];
        } else break;
    }
    if (std.mem.eql(u8, rest, "escape")) return .{ .key = .escape, .mods = mods };
    if (std.mem.eql(u8, rest, "enter")) return .{ .key = .enter, .mods = mods };
    if (std.mem.eql(u8, rest, "tab")) {
        if (mods.shift and !mods.ctrl and !mods.alt) return .{ .key = .backtab, .mods = .{} };
        return .{ .key = .tab, .mods = mods };
    }
    if (std.mem.eql(u8, rest, "backtab")) return .{ .key = .backtab, .mods = mods };
    if (std.mem.eql(u8, rest, "backspace")) return .{ .key = .backspace, .mods = mods };
    if (std.mem.eql(u8, rest, "delete")) return .{ .key = .delete, .mods = mods };
    if (std.mem.eql(u8, rest, "left")) return .{ .key = .left, .mods = mods };
    if (std.mem.eql(u8, rest, "right")) return .{ .key = .right, .mods = mods };
    if (std.mem.eql(u8, rest, "up")) return .{ .key = .up, .mods = mods };
    if (std.mem.eql(u8, rest, "down")) return .{ .key = .down, .mods = mods };
    if (std.mem.eql(u8, rest, "home")) return .{ .key = .home, .mods = mods };
    if (std.mem.eql(u8, rest, "end")) return .{ .key = .end, .mods = mods };
    if (std.mem.eql(u8, rest, "pageup")) return .{ .key = .page_up, .mods = mods };
    if (std.mem.eql(u8, rest, "pagedown")) return .{ .key = .page_down, .mods = mods };
    if (std.mem.eql(u8, rest, "space")) return .{ .key = .{ .char = ' ' }, .mods = mods };
    if (rest.len == 1) {
        return .{ .key = .{ .char = rest[0] }, .mods = mods };
    }
    return null;
}

// Native modal bindings for VS Code's QuickInputService.pick, editor groups,
// HistoryService and SCM. Each pick owns its labels until accept or dismissal.
// Unlike a workspace Quick Open, a directory pick has a specific search root.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Action = modal_host.WindowAction;
const history_mod = @import("../../services/history/browser/historyService.zig");
const QuickInput = @import("../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const QuickPick = @import("../../../platform/quickinput/browser/quickInput.zig").QuickPick;
const Item = @import("../../../platform/quickinput/common/quickInput.zig").QuickPickItem;
const Tab = @import("../../browser/parts/editor/editorPane.zig").Tab;
const Range = @import("../../../editor/common/core/range.zig").Range;
const markers = @import("../../../platform/markers/common/markers.zig");
const dispatch = @import("../../../base/common/windowDispatch.zig");
const search = @import("../../services/search/common/search.zig");
const FileWalker = @import("../../services/search/node/fileSearch.zig").FileWalker;
const scm = @import("../../contrib/scm/common/scm.zig");

pub const ModalActions = struct {
    allocator: Allocator,
    io: std.Io,
    quick_input: *QuickInput,
    actions: *@import("../../browser/parts/editor/editorActions.zig").GroupActions,
    opening: *@import("../../services/editor/browser/editorService.zig").EditorOpening,
    history: *history_mod.HistoryService,
    scm_service: ?*const ?*scm.ISCMService,
    current: ?*Pick = null,
    directory: ?[]u8 = null,
    filter: []const u8 = "",

    pub fn deinit(self: *ModalActions) void {
        if (self.current != null) self.quick_input.hide();
        if (self.directory) |path| self.allocator.free(path);
        self.allocator.free(self.filter);
    }

    // A dynamic Markdown panel follows the current source. Registered image
    // panes have an input resource but no text control.
    fn bufferPath(tab: *Tab) ?[]const u8 {
        if (tab.markdown_panel) |panel| return panel.source.document.path;
        if (tab.imagePath()) |path| return path;
        if (tab.hasCustomControl() or tab.terminal_control != null) return null;
        return tab.editor.path;
    }

    pub fn run(self: *ModalActions, action: Action, repeat: bool) !?[]const u8 {
        const pane = self.actions.part.activeView() orelse return "Helix: no active group";
        const tab = pane.activeTab();
        // Workspace pickers and window actions work in an empty group.
        // Guard buffer-relative actions even when repeating a cached pick.
        if (tab == null) switch (action) {
            .file_picker_in_current_buffer_directory, .file_explorer_in_current_buffer_directory, .diagnostics_picker, .goto_last_accessed_file, .goto_last_modified_file => return "Helix: no active buffer",
            else => {},
        };
        switch (action) {
            .transpose_view => {
                self.actions.part.transposeGroup(pane);
                return null;
            },
            .goto_last_accessed_file => {
                const inputs = try pane.group.model.getEditors(self.allocator, .MOST_RECENTLY_ACTIVE, false);
                defer self.allocator.free(inputs);
                for (inputs) |input| {
                    const previous = pane.tabForInput(input) orelse continue;
                    if (previous == tab or bufferPath(previous) == null) continue;
                    try pane.activateTab(previous);
                    return null;
                }
                return "Helix: no last accessed buffer";
            },
            .goto_last_modified_file => {
                const entries = self.history.navigationEntries(.EDITS);
                var i = entries.len;
                while (i > 0) {
                    i -= 1;
                    const entry = entries[i];
                    for (pane.tabs.items) |candidate| {
                        if (candidate == tab) continue;
                        if (!std.mem.eql(u8, bufferPath(candidate) orelse continue, entry.path)) continue;
                        try pane.activateTab(candidate);
                        return null;
                    }
                }
                return "Helix: no last modified buffer";
            },
            else => {},
        }
        const root = if (repeat and self.directory != null) self.directory.? else switch (action) {
            .file_picker_in_current_buffer_directory, .file_explorer_in_current_buffer_directory => std.fs.path.dirname(bufferPath(tab.?) orelse return "Helix: current buffer has no path") orelse return "Helix: current buffer has no parent directory",
            else => self.history.getLastActiveWorkspaceRoot(null, null) orelse ".",
        };
        try self.show(action, root, repeat);
        return null;
    }

    fn show(self: *ModalActions, action: Action, root: []const u8, repeat: bool) !void {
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
                for (self.actions.part.group_views.items) |pane| {
                    for (pane.tabs.items) |tab| {
                        const path = bufferPath(tab) orelse continue;
                        try pick.add(tab.editorInput().getName(), path, .{ .buffer = tab });
                    }
                }
                break :blk "Buffers";
            },
            .jumplist_picker => blk: {
                const entries = self.history.navigationEntries(.NONE);
                var i = entries.len;
                while (i > 0) {
                    i -= 1;
                    const entry = entries[i];
                    const sel = if (entry.selection) |s| s.restore(.{}).selection else null;
                    const label = if (sel) |s| try std.fmt.allocPrint(a, "{s}:{d}:{d}", .{ std.fs.path.basename(entry.path), s.positionLineNumber, s.positionColumn }) else std.fs.path.basename(entry.path);
                    try pick.add(label, entry.path, .{ .jump = entry });
                }
                break :blk "Jump list";
            },
            .changed_file_picker => blk: {
                try pick.changes();
                break :blk "Changed files";
            },
            .diagnostics_picker => blk: {
                try pick.diagnostics();
                break :blk "Document diagnostics";
            },
            else => unreachable,
        };
        const next = try self.allocator.dupe(u8, dir);
        errdefer self.allocator.free(next);
        try self.quick_input.showPick(pick.items.items, .{
            .placeholder = title,
            .no_results_label = "No matching items",
            .session = .{ .match_on_description = true, .value = if (repeat) self.filter else "" },
            .cleanup = Pick.cleanup,
            .cleanup_context = pick,
        }, Pick.accept, pick);
        if (self.directory) |old| self.allocator.free(old);
        self.directory = next;
        self.current = pick;
    }
};

const Pick = struct {
    const Target = union(enum) {
        file: []const u8,
        folder: []const u8,
        buffer: *Tab,
        jump: *history_mod.EditorNavigationStackEntry,
        diagnostic: struct { tab: *Tab, range: Range },
    };
    owner: *ModalActions,
    arena: std.heap.ArenaAllocator,
    action: Action,
    items: std.ArrayList(Item) = .empty,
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
    fn cleanup(ctx: *anyopaque) void {
        const self: *Pick = @ptrCast(@alignCast(ctx));
        self.saveFilter(self.owner.quick_input.pickerRef().value.items);
        self.destroy();
    }
    fn add(self: *Pick, label: []const u8, description: []const u8, target: Target) !void {
        const a = self.arena.allocator();
        const id = try std.fmt.allocPrint(a, "{d}", .{self.targets.items.len});
        try self.items.append(a, .{ .item = .{ .id = id, .label = try a.dupe(u8, label), .description = try a.dupe(u8, description) } });
        try self.targets.append(a, target);
    }

    fn accept(ctx: *anyopaque, picker: *QuickPick) !void {
        const self: *Pick = @ptrCast(@alignCast(ctx));
        const owner = self.owner;
        self.saveFilter(picker.value.items);
        const item = picker.selectedItem() orelse picker.activeItem() orelse return;
        const index = std.fmt.parseInt(usize, item.id, 10) catch return;
        if (index >= self.targets.items.len) return;
        switch (self.targets.items[index]) {
            .file => |path| try owner.opening.openPathWithOptions(path, .{}),
            .folder => |path| try owner.show(self.action, path, false),
            .buffer => |tab| {
                for (owner.actions.part.group_views.items) |pane| {
                    if (std.mem.indexOfScalar(*Tab, pane.tabs.items, tab) == null) continue;
                    owner.actions.part.service.activateGroup(pane.group);
                    try pane.activateTab(tab);
                    return;
                }
            },
            .jump => |entry| owner.history.restoreEntry(entry),
            .diagnostic => |hit| {
                const pane = owner.actions.part.activeView() orelse return;
                if (pane.activeTab() != hit.tab) return;
                const model = hit.tab.editor.model;
                const r = model.validateRange(hit.range);
                const end = if (r.isEmpty()) r.endPosition() else try @import("../../../editor/contrib/helix/browser/helixSelection.zig").prevGraphemePosition(model, r.endPosition());
                try hit.tab.editor.setSelection(Range.fromPositions(r.startPosition(), end));
            },
        }
    }

    fn diagnostics(self: *Pick) !void {
        const pane = self.owner.actions.part.activeView() orelse return;
        const tab = pane.activeTab() orelse return;
        const service = tab.editor.marker_service orelse return;
        const a = self.arena.allocator();
        var resource = try markers.Resource.fromUri(a, tab.editor.model.uri());
        defer resource.deinit(a);
        const all = try service.read(a, .{ .resource = resource });
        for (all) |marker| {
            const r = Range.init(marker.start_line_number, marker.start_column, marker.end_line_number, marker.end_column);
            const location = try std.fmt.allocPrint(a, "{d}:{d}", .{ r.startLineNumber, r.startColumn });
            try self.add(marker.message, location, .{ .diagnostic = .{ .tab = tab, .range = r } });
        }
    }

    fn changes(self: *Pick) !void {
        const service = (self.owner.scm_service orelse return).* orelse return;
        const a = self.arena.allocator();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (service.repositories()) |repo| {
            for (repo.provider.groups()) |group| {
                for (group.resources()) |resource| {
                    const path = resource.source_path;
                    if ((try seen.getOrPut(a, path)).found_existing) continue;
                    const label = try std.fmt.allocPrint(a, "{s}  {s}", .{ resource.decorations.letter orelse "", std.fs.path.basename(path) });
                    try self.add(label, path, .{ .file = try a.dupe(u8, path) });
                }
            }
        }
    }

    fn explore(self: *Pick, root: []const u8) !void {
        const a = self.arena.allocator();
        const io = self.owner.io;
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

    fn scan(io: std.Io, root: []const u8) !@import("../../services/search/node/fileSearch.zig").WalkOutcome {
        const a = std.heap.smp_allocator;
        var query = try search.FileQuery.init(a, &.{.{ .resource = root, .name = std.fs.path.basename(root) }}, .{ .ignore_symlinks = true });
        defer query.deinit();
        var walker = try FileWalker.init(a, io, &query, @import("../../services/search/node/ripgrepFileSearch.zig").rg_executable);
        defer walker.deinit();
        return walker.walk();
    }

    fn files(self: *Pick, root: []const u8) !void {
        const io = self.owner.io;
        const a = self.arena.allocator();
        const path = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
        var result = try dispatch.workerCall(io, scan, .{ dispatch.backingIo(io), path });
        defer result.deinit();
        for (result.matches) |match| {
            const absolute = try std.fs.path.join(a, &.{ match.base, match.relative_path });
            try self.add(std.fs.path.basename(match.relative_path), std.fs.path.dirname(match.relative_path) orelse "", .{ .file = absolute });
        }
    }
};
