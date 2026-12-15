// Port of the workspace-backed `MergeEditorInputModel` state machine in
// `src/vs/workbench/contrib/mergeEditor/browser/mergeEditorInputModel.ts`, with
// the terminal merge pane adaptation described in `docs/design.md`.
//
// The browser contribution owns four editors, a view model, gutter widgets and
// scroll synchronization. The terminal launch uses the ported model directly
// against the result editor that is already open in the workbench: accepting a
// conflict applies the model's edit to the result text model, and the normal
// editor save writes the result resource. Commands are exposed as
// `nextConflict`/`previousConflict`/`accept`/`reset`. The terminal launch's
// direct keys live on the session in `handleKey` because upstream exposes
// these actions through the command palette/toolbars without default
// keybindings. The multi-pane merge view, gutter and conflict-action widgets
// remain unported terminal gaps.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EditorDocument = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const diff_computer = @import("model/diffComputer.zig");
const MergeDiffComputer = diff_computer.MergeDiffComputer;
const merge_model = @import("model/mergeEditorModel.zig");
const MergeEditorModel = merge_model.MergeEditorModel;
const InputData = merge_model.InputData;
const modified = @import("model/modifiedBaseRange.zig");
const InputNumber = modified.InputNumber;
const ModifiedBaseRange = modified.ModifiedBaseRange;
const ModifiedBaseRangeState = modified.ModifiedBaseRangeState;

pub const MergeEditorSession = struct {
    allocator: Allocator,
    io: Io,
    model: *MergeEditorModel,
    base_document: *EditorDocument,
    input1_document: *EditorDocument,
    input2_document: *EditorDocument,
    /// Owned by the open result editor tab, not by this session.
    result_document: *EditorDocument,
    result_path: []u8,
    diff_computer: *MergeDiffComputer,
    active_conflict: usize = 0,

    /// Builds the merge model from the four file operands. The result document
    /// is the workbench's open result editor so accepted edits and the visible
    /// text model stay identical. `resetResult` matches upstream's workspace
    /// mode: only a result containing conflict markers is recomputed.
    pub fn create(
        allocator: Allocator,
        io: Io,
        base_path: []const u8,
        input1_path: []const u8,
        input2_path: []const u8,
        result_path: []const u8,
        result_document: *EditorDocument,
        configuration: ?*@import("../../../services/configuration/browser/configurationService.zig").ConfigurationService,
    ) !*MergeEditorSession {
        const self = try allocator.create(MergeEditorSession);
        errdefer allocator.destroy(self);

        const base_text = std.Io.Dir.cwd().readFileAlloc(io, base_path, allocator, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => try allocator.dupe(u8, ""),
            else => return err,
        };
        defer allocator.free(base_text);
        const input1_text = try std.Io.Dir.cwd().readFileAlloc(io, input1_path, allocator, .limited(256 * 1024 * 1024));
        defer allocator.free(input1_text);
        const input2_text = try std.Io.Dir.cwd().readFileAlloc(io, input2_path, allocator, .limited(256 * 1024 * 1024));
        defer allocator.free(input2_text);

        const base_document = try EditorDocument.createFromText(allocator, io, base_path, base_text, fileUri(base_path));
        errdefer base_document.release();
        const input1_document = try EditorDocument.createFromText(allocator, io, input1_path, input1_text, fileUri(input1_path));
        errdefer input1_document.release();
        const input2_document = try EditorDocument.createFromText(allocator, io, input2_path, input2_text, fileUri(input2_path));
        errdefer input2_document.release();
        const result_path_copy = try allocator.dupe(u8, result_path);
        errdefer allocator.free(result_path_copy);

        var result_value = try result_document.model.getValue(null, false);
        defer result_value.deinit();
        const reset_result = containsConflictMarkers(result_value.items);

        const computer = try allocator.create(MergeDiffComputer);
        errdefer allocator.destroy(computer);
        computer.* = if (configuration) |service|
            try MergeDiffComputer.initWithConfiguration(allocator, io, service.interface())
        else
            try MergeDiffComputer.forAlgorithm(.advanced, io);
        errdefer computer.deinit();
        const model = try MergeEditorModel.init(
            allocator,
            base_document.model,
            .{ .text_model = input1_document.model, .title = std.fs.path.basename(input1_path), .description = input1_path },
            .{ .text_model = input2_document.model, .title = std.fs.path.basename(input2_path), .description = input2_path },
            result_document.model,
            computer.interface(),
            .{ .reset_result = reset_result },
            .{},
            null,
            null,
        );
        errdefer model.deinit();

        self.* = .{
            .allocator = allocator,
            .io = io,
            .model = model,
            .base_document = base_document,
            .input1_document = input1_document,
            .input2_document = input2_document,
            .result_document = result_document,
            .result_path = result_path_copy,
            .diff_computer = computer,
        };
        return self;
    }

    pub fn deinit(self: *MergeEditorSession) void {
        self.model.deinit();
        self.diff_computer.deinit();
        self.allocator.destroy(self.diff_computer);
        self.base_document.release();
        self.input1_document.release();
        self.input2_document.release();
        self.allocator.free(self.result_path);
        self.allocator.destroy(self);
    }

    fn mutableRanges(self: *MergeEditorSession) []ModifiedBaseRange {
        return self.model.modifiedBaseRangesMutable();
    }

    pub const Conflict = struct {
        index: usize,
        range: *ModifiedBaseRange,
    };

    fn conflictAt(self: *MergeEditorSession, index: usize) ?Conflict {
        var seen: usize = 0;
        for (self.mutableRanges()) |*range| {
            if (!range.isConflicting()) continue;
            if (seen == index) return .{ .index = index, .range = range };
            seen += 1;
        }
        return null;
    }

    pub fn conflictCount(self: *MergeEditorSession) usize {
        var count: usize = 0;
        for (self.mutableRanges()) |*range| if (range.isConflicting()) {
            count += 1;
        };
        return count;
    }

    pub fn unhandledConflictCount(self: *MergeEditorSession) usize {
        var count: usize = 0;
        for (self.mutableRanges()) |*range| {
            if (!range.isConflicting()) continue;
            if (!(self.model.isHandled(range) catch false)) count += 1;
        }
        return count;
    }

    /// Moves to the next unhandled conflict, wrapping at the end. Returns the
    /// zero-based conflict index, or null when no conflict is unhandled.
    pub fn nextConflict(self: *MergeEditorSession) ?usize {
        const total = self.conflictCount();
        if (total == 0) return null;
        var offset: usize = 1;
        while (offset <= total) : (offset += 1) {
            const candidate = (self.active_conflict + offset) % total;
            if (self.conflictAt(candidate)) |conflict| {
                if (!(self.model.isHandled(conflict.range) catch true)) {
                    self.active_conflict = candidate;
                    return candidate;
                }
            }
        }
        return null;
    }

    pub fn previousConflict(self: *MergeEditorSession) ?usize {
        const total = self.conflictCount();
        if (total == 0) return null;
        var offset: usize = 1;
        while (offset <= total) : (offset += 1) {
            const candidate = (self.active_conflict + total - offset) % total;
            if (self.conflictAt(candidate)) |conflict| {
                if (!(self.model.isHandled(conflict.range) catch true)) {
                    self.active_conflict = candidate;
                    return candidate;
                }
            }
        }
        return null;
    }

    /// Upstream `viewModel.toggleActiveConflict(input)`: accepting the same
    /// input again reverts that conflict to the base text.
    pub fn toggleConflict(self: *MergeEditorSession, index: usize, input: InputNumber) !void {
        const conflict = self.conflictAt(index) orelse return;
        const state = try self.model.getState(conflict.range);
        const target = if (state.includesInput(input)) ModifiedBaseRangeState.base else ModifiedBaseRangeState{ .kind = switch (input) {
            .input1 => .input1,
            .input2 => .input2,
        } };
        try self.model.setState(conflict.range, target, true, false, null);
    }

    pub fn acceptConflict(self: *MergeEditorSession, index: usize, input: InputNumber) !void {
        const conflict = self.conflictAt(index) orelse return;
        try self.model.setState(conflict.range, .{ .kind = switch (input) {
            .input1 => .input1,
            .input2 => .input2,
        } }, true, false, null);
    }

    /// Upstream `merge.acceptAllInput1`/`acceptAllInput2`.
    pub fn acceptAll(self: *MergeEditorSession, input: InputNumber) !void {
        for (self.mutableRanges()) |*range| {
            if (!range.isConflicting()) continue;
            try self.model.setState(range, .{ .kind = switch (input) {
                .input1 => .input1,
                .input2 => .input2,
            } }, true, false, null);
        }
    }

    /// Upstream `mergeEditor.resetResultToBaseAndAutoMerge`.
    pub fn reset(self: *MergeEditorSession) !void {
        try self.model.reset();
        self.active_conflict = 0;
    }

    /// Writes the current result text to the result operand. The normal editor
    /// save path also writes this resource; this entry point is used by tests
    /// and headless callers that resolve conflicts without a mounted editor.
    pub fn save(self: *MergeEditorSession) !void {
        var value = try self.result_document.model.getValue(null, false);
        defer value.deinit();
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.result_path, .data = value.items });
    }

    pub fn stateText(self: *MergeEditorSession, buffer: []u8) []const u8 {
        const total = self.conflictCount();
        const unhandled = self.unhandledConflictCount();
        if (total == 0) return std.fmt.bufPrint(buffer, "Merge: no conflicts", .{}) catch "Merge";
        return std.fmt.bufPrint(buffer, "Merge: conflict {d}/{d}, {d} unhandled", .{ self.active_conflict + 1, total, unhandled }) catch "Merge";
    }
    /// TUI keybindings for the merge session. Upstream exposes these actions
    /// through the command palette/toolbars without default keybindings; the
    /// terminal launch needs direct keys until command registration is wired.
    pub fn handleKey(self: *MergeEditorSession, event: @import("ui").input.KeyEvent) bool {
        var changed = false;
        if (event.mods.ctrl and !event.mods.alt) {
            switch (event.key) {
                .char => |ch| if (ch == 's' or ch == 'S') {
                    // The merge result is an ordinary file editor, but no default
                    // Ctrl+S keybinding is ported yet. Save the model directly so
                    // the `--merge` result operand can always be written.
                    self.save() catch {};
                    changed = true;
                },
                else => {},
            }
        } else if (event.mods.alt and !event.mods.ctrl) {
            switch (event.key) {
                .char => |ch| switch (ch) {
                    '1' => {
                        self.toggleConflict(self.active_conflict, InputNumber.input1) catch {};
                        changed = true;
                    },
                    '2' => {
                        self.toggleConflict(self.active_conflict, InputNumber.input2) catch {};
                        changed = true;
                    },
                    else => {},
                },
                else => {},
            }
        } else if (!event.mods.alt and !event.mods.ctrl) {
            switch (event.key) {
                .f8 => {
                    _ = self.nextConflict();
                    changed = true;
                },
                .f7 => {
                    _ = self.previousConflict();
                    changed = true;
                },
                else => {},
            }
        }
        return changed;
    }
};

fn fileUri(path: []const u8) std.Uri {
    return .{ .scheme = "file", .path = .{ .raw = path } };
}

const conflict_marker_start = "<<<<<<<";

fn containsConflictMarkers(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, conflict_marker_start)) return true;
    }
    return false;
}

test "mergeEditorSession: containsConflictMarkers follows the upstream prefix check" {
    try std.testing.expect(containsConflictMarkers("a\n<<<<<<< HEAD\nb\n"));
    try std.testing.expect(!containsConflictMarkers("a\n=======\nb\n"));
    try std.testing.expect(!containsConflictMarkers("<<<<<< not a marker"));
}
