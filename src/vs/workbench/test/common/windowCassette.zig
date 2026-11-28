// Multi-buffer and split reference cassettes for the native modal editors.
//
// Unlike the editor-level cassettes, these cases seed several named buffers,
// replay keys through the real terminal workbench and assert the active
// document plus the resulting tab/group layout. The format is intentionally
// separate from `oracleCassette.zig`: a window case has no single editor state.

const std = @import("std");

pub const Cursor = [2]usize;

pub const SeedBuffer = struct {
    name: []const u8,
    text: []const u8,
    cursor: Cursor = .{ 1, 1 },
};

pub const Seed = struct {
    buffers: []SeedBuffer,
    active: usize = 0,
};

pub const BufferState = struct {
    name: []const u8,
    text: []const u8,
};

pub const State = struct {
    active_file: []const u8,
    active_text: []const u8,
    active_cursor: Cursor,
    buffers: []BufferState,
    windows: usize,
    active_window: usize,
};

pub const Case = struct {
    schema: u32 = 1,
    engine: []const u8,
    reference: []const u8,
    reference_version: []const u8 = "",
    case: []const u8,
    width: usize = 80,
    height: usize = 24,
    seed: Seed,
    keys: []const []const u8,
    states: []const State,
};

pub const LoadError = error{
    InvalidCassette,
    UnsupportedSchema,
};

pub fn parseCase(allocator: std.mem.Allocator, name: []const u8, bytes: []const u8) !Case {
    _ = name;
    const case = std.json.parseFromSliceLeaky(Case, allocator, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return LoadError.InvalidCassette;
    if (case.schema != 1) return LoadError.UnsupportedSchema;
    if (case.keys.len == 0 or case.seed.buffers.len == 0) return LoadError.InvalidCassette;
    return case;
}
