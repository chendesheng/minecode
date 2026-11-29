//! Terminal byte-stream decoder: typing + CSI navigation bursts and dense
//! SGR mode-1006 mouse motion streams.

const std = @import("std");
const ui = @import("ui");
const harness = @import("../harness.zig");

const State = struct {
    allocator: std.mem.Allocator,
    key_stream: []u8,
    mouse_stream: []u8,

    fn init(allocator: std.mem.Allocator) !State {
        var keys: std.ArrayList(u8) = .empty;
        errdefer keys.deinit(allocator);
        for (0..16) |_| {
            try keys.appendSlice(allocator, "const value = compute(a + b);");
            try keys.appendSlice(allocator, "\x1b[1;5D\x1b[1;2C\x7f\x1b[A\x1b[B\x1b[F\x1b[H\r");
            try keys.appendSlice(allocator, "\x1b[200~pasted line with text\nsecond line\x1b[201~");
            try keys.appendSlice(allocator, "\x01\x03\x16\x1bOP\x1b[15~\x1b[Z");
        }

        var mouse: std.ArrayList(u8) = .empty;
        errdefer mouse.deinit(allocator);
        var buf: [32]u8 = undefined;
        for (0..120) |i| {
            const x = 1 + (i * 7) % 140;
            const y = 1 + (i * 3) % 44;
            const seq = if (i % 15 == 0)
                std.fmt.bufPrint(&buf, "\x1b[<65;{d};{d}M", .{ x, y }) catch unreachable
            else if (i % 10 == 0)
                std.fmt.bufPrint(&buf, "\x1b[<0;{d};{d}m", .{ x, y }) catch unreachable
            else
                std.fmt.bufPrint(&buf, "\x1b[<35;{d};{d}M", .{ x, y }) catch unreachable;
            try mouse.appendSlice(allocator, seq);
        }

        return .{
            .allocator = allocator,
            .key_stream = try keys.toOwnedSlice(allocator),
            .mouse_stream = try mouse.toOwnedSlice(allocator),
        };
    }

    fn deinit(self: *State) void {
        self.allocator.free(self.key_stream);
        self.allocator.free(self.mouse_stream);
    }
};

fn keyStreamStep(state: *State, _: usize) !void {
    var result = try ui.input.decodeWithRemainder(state.allocator, state.key_stream);
    defer result.items.deinit(state.allocator);
    if (result.consumed != state.key_stream.len or result.items.items.len == 0) return error.DecodeFailed;
}

fn mouseStreamStep(state: *State, _: usize) !void {
    var result = try ui.input.decodeWithRemainder(state.allocator, state.mouse_stream);
    defer result.items.deinit(state.allocator);
    if (result.consumed != state.mouse_stream.len or result.items.items.len != 120) return error.MouseDecodeFailed;
}

pub const scenario = harness.Scenario{
    .name = "input",
    .description = "Decode terminal key/escape bursts and SGR mouse motion streams",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    var state = try State.init(ctx.allocator);
    defer state.deinit();
    try ctx.measure("input: typing and escape burst", &state, keyStreamStep);
    try ctx.measure("input: sgr mouse motion stream", &state, mouseStreamStep);
}
