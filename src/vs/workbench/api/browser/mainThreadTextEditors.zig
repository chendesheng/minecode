// Port of the wire subset of
// `src/vs/workbench/api/browser/mainThreadTextEditors.ts`.
//
// Terminal adaptation: there is one mirrored text editor (id `"1"`). The
// adapter applies selections and edits after converting UTF-16 columns to the
// editor's UTF-8 columns. The shared decoration type registry owns tracked
// model ranges and typed background styles; other editor options/visibility
// and browser-only render options remain unported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const Selection = @import("../../../editor/common/core/selection.zig").Selection;
const Range = @import("../../../editor/common/core/range.zig").Range;
const TextModel = @import("../../../editor/common/model/textModel.zig").TextModel;
const position_converter = @import("../common/positionConverter.zig");
const ICodeEditorService = @import("../../../editor/browser/services/codeEditorService.zig").ICodeEditorService;
const EOL = @import("../../../editor/common/core/misc/eolCounter.zig").EOL;

pub const EditSpec = struct {
    start_line: usize,
    start_column: usize,
    end_line: usize,
    end_column: usize,
    text: []const u8,
};

pub const EditOptions = struct {
    undo_stop_before: bool = true,
    undo_stop_after: bool = true,
    set_end_of_line: ?EOL = null,
};

pub const RevealSpec = struct {
    start_line: usize,
    end_line: usize,
};

/// Port of `TextEditorRevealType` from `extHost.protocol.ts`.
pub const TextEditorRevealType = enum(u8) {
    default = 0,
    in_center = 1,
    in_center_if_outside_viewport = 2,
    at_top = 3,

    pub fn fromValue(value: i64) TextEditorRevealType {
        return switch (value) {
            1 => .in_center,
            2 => .in_center_if_outside_viewport,
            3 => .at_top,
            else => .default,
        };
    }
};

pub const Host = struct {
    context: *anyopaque,
    set_selections: *const fn (context: *anyopaque, id: []const u8, selections: []Selection) anyerror!void,
    apply_edits: *const fn (context: *anyopaque, id: []const u8, version: u32, edits: []const EditSpec, options: EditOptions) anyerror!bool,
    show_document: *const fn (context: *anyopaque, uri: std.json.Value, options: std.json.Value) anyerror!?[]const u8,
    reveal: *const fn (context: *anyopaque, id: []const u8, range: RevealSpec, reveal_type: TextEditorRevealType) anyerror!void,
    get_model: *const fn (context: *anyopaque, id: []const u8) ?*TextModel,
    set_options: *const fn (context: *anyopaque, id: []const u8, options: std.json.Value) anyerror!void,
    show_editor: *const fn (context: *anyopaque, id: []const u8, position: std.json.Value) anyerror!void,
    hide_editor: *const fn (context: *anyopaque, id: []const u8) anyerror!void,
    code_editor_service: ICodeEditorService,
};

pub const MainThreadTextEditors = struct {
    allocator: Allocator,
    host: Host,
    registered: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(allocator: Allocator, host: Host) MainThreadTextEditors {
        return .{ .allocator = allocator, .host = host };
    }

    pub fn deinit(self: *MainThreadTextEditors) void {
        self.clearEditor();
        var keys = self.registered.keyIterator();
        while (keys.next()) |key| {
            self.host.code_editor_service.removeDecorationType(key.*) catch {};
            self.allocator.free(key.*);
        }
        self.registered.deinit(self.allocator);
    }

    pub fn clearEditor(self: *MainThreadTextEditors) void {
        self.host.code_editor_service.clearEditorDecorations();
    }

    pub fn invoke(self: *MainThreadTextEditors, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$registerTextEditorDecorationType")) {
            const key = stringArg(args, 1) orelse return .empty;
            if (!self.registered.contains(key)) {
                const owned = try self.allocator.dupe(u8, key);
                errdefer self.allocator.free(owned);
                try self.registered.ensureUnusedCapacity(self.allocator, 1);
                try self.host.code_editor_service.registerDecorationType(key, valueArg(args, 2) orelse .null);
                self.registered.putAssumeCapacityNoClobber(owned, {});
            }
            return .empty;
        }
        if (std.mem.eql(u8, method, "$removeTextEditorDecorationType")) {
            const key = stringArg(args, 0) orelse return .empty;
            try self.host.code_editor_service.removeDecorationType(key);
            if (self.registered.fetchRemove(key)) |registration| self.allocator.free(registration.key);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$trySetDecorations") or std.mem.eql(u8, method, "$trySetDecorationsFast")) {
            const editor_id = stringArg(args, 0) orelse return .empty;
            const key = stringArg(args, 1) orelse return .empty;
            const list = valueArg(args, 2) orelse return .empty;
            if (list != .array) return .empty;
            const model = self.host.get_model(self.host.context, editor_id) orelse return error.UnknownEditor;
            var ranges: std.ArrayList(Range) = .empty;
            if (std.mem.eql(u8, method, "$trySetDecorationsFast")) {
                var offset: usize = 0;
                while (offset + 4 <= list.array.items.len) : (offset += 4) {
                    const values = list.array.items[offset..][0..4];
                    var positions: [4]usize = undefined;
                    var valid = true;
                    for (values, &positions) |value, *position| {
                        if (value != .integer or value.integer < 1) {
                            valid = false;
                            break;
                        }
                        position.* = @intCast(value.integer);
                    }
                    if (valid) try ranges.append(arena, modelRange(model, positions));
                }
            } else {
                for (list.array.items) |item| {
                    if (item != .object) continue;
                    const range = item.object.get("range") orelse continue;
                    if (range != .object) continue;
                    const start_line = intField(range.object, "startLineNumber") orelse continue;
                    const start_column = intField(range.object, "startColumn") orelse continue;
                    const end_line = intField(range.object, "endLineNumber") orelse continue;
                    const end_column = intField(range.object, "endColumn") orelse continue;
                    try ranges.append(arena, modelRange(model, .{ start_line, start_column, end_line, end_column }));
                }
            }
            try self.host.code_editor_service.setDecorationsByType(model, key, ranges.items);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$trySetSelections")) {
            const editor_id = stringArg(args, 0) orelse return error.InvalidArguments;
            const list = valueArg(args, 1) orelse return .empty;
            if (list != .array) return .empty;
            var selections = try self.allocator.alloc(Selection, list.array.items.len);
            defer self.allocator.free(selections);
            for (list.array.items, 0..) |value, index| {
                selections[index] = selectionFromJson(value) orelse Selection.init(1, 1, 1, 1);
            }
            try self.host.set_selections(self.host.context, editor_id, selections);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$tryApplyEdits")) {
            const editor_id = stringArg(args, 0) orelse return error.InvalidArguments;
            const version: u32 = if (args.len > 1 and args[1] == .json and args[1].json == .integer) @intCast(args[1].json.integer) else 0;
            const list = valueArg(args, 2) orelse return .{ .json = .{ .bool = true } };
            if (list != .array) return .{ .json = .{ .bool = true } };
            var edits: std.ArrayList(EditSpec) = .empty;
            for (list.array.items) |value| {
                const edit = editSpecFromJson(value) orelse continue;
                try edits.append(arena, edit);
            }
            const options = editOptionsFromJson(valueArg(args, 3));
            return .{ .json = .{ .bool = try self.host.apply_edits(self.host.context, editor_id, version, edits.items, options) } };
        }
        if (std.mem.eql(u8, method, "$tryShowTextDocument")) {
            const uri = valueArg(args, 0) orelse return .empty;
            const options = valueArg(args, 1) orelse std.json.Value.null;
            if (try self.host.show_document(self.host.context, uri, options)) |id| {
                return .{ .json = .{ .string = try arena.dupe(u8, id) } };
            }
            return .empty;
        }
        if (std.mem.eql(u8, method, "$tryRevealRange")) {
            const editor_id = stringArg(args, 0) orelse return error.InvalidArguments;
            const range = valueArg(args, 1) orelse return .empty;
            const spec = revealSpecFromJson(range) orelse return .empty;
            const reveal_type: TextEditorRevealType = if (args.len > 2 and args[2] == .json and args[2].json == .integer)
                TextEditorRevealType.fromValue(args[2].json.integer)
            else
                .default;
            try self.host.reveal(self.host.context, editor_id, spec, reveal_type);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$trySetOptions")) {
            const editor_id = stringArg(args, 0) orelse return error.InvalidArguments;
            try self.host.set_options(self.host.context, editor_id, valueArg(args, 1) orelse return error.InvalidArguments);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$tryShowEditor")) {
            const editor_id = stringArg(args, 0) orelse return error.InvalidArguments;
            try self.host.show_editor(self.host.context, editor_id, valueArg(args, 1) orelse .null);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$tryHideEditor")) {
            const editor_id = stringArg(args, 0) orelse return error.InvalidArguments;
            try self.host.hide_editor(self.host.context, editor_id);
            return .empty;
        }
        if (methodKind(method) == .request) {
            return .{ .err = .{ .name = "Unsupported", .message = method } };
        }
        return .empty;
    }
};

fn modelRange(model: *TextModel, wire: [4]usize) Range {
    const start_line = std.math.clamp(wire[0], 1, model.getLineCount());
    const end_line = std.math.clamp(wire[2], 1, model.getLineCount());
    if (!model.mightContainNonBasicASCII()) {
        return Range.init(
            start_line,
            @min(@max(wire[1], 1), model.getLineMaxColumn(start_line)),
            end_line,
            @min(@max(wire[3], 1), model.getLineMaxColumn(end_line)),
        );
    }
    const start_text = model.getLineContent(start_line) catch @import("../../../base/common/strings.zig").String.Empty;
    defer start_text.deinit();
    const end_text = model.getLineContent(end_line) catch @import("../../../base/common/strings.zig").String.Empty;
    defer end_text.deinit();
    return Range.init(start_line, position_converter.columnForUtf16Offset(start_text.items, wire[1]), end_line, position_converter.columnForUtf16Offset(end_text.items, wire[3]));
}

fn stringArg(args: []const rpc.Arg, index: usize) ?[]const u8 {
    const value = valueArg(args, index) orelse return null;
    return if (value == .string) value.string else null;
}

fn selectionFromJson(value: std.json.Value) ?Selection {
    if (value != .object) return null;
    const object = value.object;
    const start_line = intField(object, "selectionStartLineNumber") orelse return null;
    const start_column = intField(object, "selectionStartColumn") orelse return null;
    const end_line = intField(object, "positionLineNumber") orelse return null;
    const end_column = intField(object, "positionColumn") orelse return null;
    return Selection.init(start_line, start_column, end_line, end_column);
}

fn revealSpecFromJson(value: std.json.Value) ?RevealSpec {
    if (value != .object) return null;
    const start_line = intField(value.object, "startLineNumber") orelse return null;
    const end_line = intField(value.object, "endLineNumber") orelse return null;
    if (start_line < 1 or end_line < 1) return null;
    return .{ .start_line = start_line, .end_line = end_line };
}

fn editSpecFromJson(value: std.json.Value) ?EditSpec {
    if (value != .object) return null;
    const object = value.object;
    const range = object.get("range") orelse return null;
    if (range != .object) return null;
    const text = object.get("text") orelse return null;
    return .{
        .start_line = intField(range.object, "startLineNumber") orelse return null,
        .start_column = intField(range.object, "startColumn") orelse return null,
        .end_line = intField(range.object, "endLineNumber") orelse return null,
        .end_column = intField(range.object, "endColumn") orelse return null,
        .text = if (text == .string) text.string else "",
    };
}

fn editOptionsFromJson(value: ?std.json.Value) EditOptions {
    const raw = value orelse return .{};
    if (raw != .object) return .{};
    const fields = raw.object;
    var result: EditOptions = .{};
    if (fields.get("undoStopBefore")) |setting| if (setting == .bool) {
        result.undo_stop_before = setting.bool;
    };
    if (fields.get("undoStopAfter")) |setting| if (setting == .bool) {
        result.undo_stop_after = setting.bool;
    };
    if (fields.get("setEndOfLine")) |setting| if (setting == .integer) {
        result.set_end_of_line = switch (setting.integer) {
            0 => .LF,
            1 => .CRLF,
            else => null,
        };
    };
    return result;
}

fn intField(object: std.json.ObjectMap, name: []const u8) ?usize {
    const value = object.get(name) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return @intCast(value.integer);
}

fn methodKind(method: []const u8) protocol.MethodKind {
    for (protocol.MainThreadTextEditors.methods) |candidate| {
        if (std.mem.eql(u8, candidate.name, method)) return candidate.kind;
    }
    return .notification;
}

fn valueArg(args: []const rpc.Arg, index: usize) ?std.json.Value {
    if (index >= args.len or args[index] != .json) return null;
    return args[index].json;
}

test "MainThreadTextEditors: reveal type and range parsing" {
    try std.testing.expectEqual(TextEditorRevealType.default, TextEditorRevealType.fromValue(0));
    try std.testing.expectEqual(TextEditorRevealType.in_center, TextEditorRevealType.fromValue(1));
    try std.testing.expectEqual(TextEditorRevealType.in_center_if_outside_viewport, TextEditorRevealType.fromValue(2));
    try std.testing.expectEqual(TextEditorRevealType.at_top, TextEditorRevealType.fromValue(3));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        "{\"startLineNumber\":2,\"startColumn\":1,\"endLineNumber\":4,\"endColumn\":3}",
        .{},
    );
    const spec = revealSpecFromJson(value).?;
    try std.testing.expectEqual(@as(usize, 2), spec.start_line);
    try std.testing.expectEqual(@as(usize, 4), spec.end_line);
}

test "MainThreadTextEditors: apply-edit options preserve undo boundaries and EOL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        "{\"undoStopBefore\":false,\"undoStopAfter\":false,\"setEndOfLine\":1}",
        .{},
    );
    const options = editOptionsFromJson(value);
    try std.testing.expect(!options.undo_stop_before);
    try std.testing.expect(!options.undo_stop_after);
    try std.testing.expectEqual(EOL.CRLF, options.set_end_of_line.?);
    const defaults = editOptionsFromJson(null);
    try std.testing.expect(defaults.undo_stop_before and defaults.undo_stop_after);
    try std.testing.expect(defaults.set_end_of_line == null);
}
