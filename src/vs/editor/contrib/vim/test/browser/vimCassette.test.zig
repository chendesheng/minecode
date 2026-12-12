// Replays Vim cassettes recorded from Neovim.
//
// The cassettes live in `test/data/oracle`; see `scripts/oracle/README.md`.
// Every state asserts text, mode, cursor and the recorded viewport scroll.
const std = @import("std");
const oracle = @import("../../../../test/common/oracleCassette.zig");
const cassettes = @import("./vimCassettes.generated.zig");
const Harness = @import("./vimTestHarness.zig").Harness;
const Mode = @import("../../browser/vimEngine.zig").Mode;
const Position = @import("../../../../common/core/position.zig").Position;

test "Vim cassette: reference corpus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    if (cassettes.files.len == 0) {
        std.debug.print("\nno embedded cassettes; regenerate with 'zig run scripts/oracle/generate_cassette_index.zig'\n", .{});
        return error.SkipZigTest;
    }

    var ran: usize = 0;
    var failures: usize = 0;
    for (cassettes.files) |file| {
        const item = oracle.parseCase(arena.allocator(), file.name, file.data) catch |err| {
            std.debug.print("cassette {s}: parse failed: {s}\n", .{ file.name, @errorName(err) });
            return err;
        };
        const case = item.case;
        if (case.kind != .editor) continue;
        if (!std.mem.eql(u8, case.engine, "vim")) {
            std.debug.print("cassette {s}: expected engine \"vim\", found \"{s}\"\n", .{ item.name, case.engine });
            return error.InvalidCassette;
        }
        if (!std.mem.eql(u8, case.reference, "neovim")) {
            std.debug.print("cassette {s}: expected reference \"neovim\", found \"{s}\"\n", .{ item.name, case.reference });
            return error.InvalidCassette;
        }
        if (case.states.len == 0) {
            std.debug.print("CASSETTE_FAILED {s} {s}: no recorded state\n", .{ "Vim", case.case });
            failures += 1;
            continue;
        }
        ran += 1;
        runCase(case) catch |err| {
            std.debug.print("CASSETTE_FAILED {s} {s}: {s}\n", .{ "Vim", case.case, @errorName(err) });
            failures += 1;
            continue;
        };
    }
    if (failures > 0) {
        std.debug.print("\n{d} cassette failures ({s} lane, {d} run)\n", .{ failures, "Vim", ran });
        return error.CassetteFailures;
    }
    if (ran == 0) {
        std.debug.print("\nVim cassette: cassettes have no recorded states.\n", .{});
        return error.SkipZigTest;
    }
}

fn runCase(case: oracle.Case) !void {
    // Reproduce the reference recorder's seed protocol: Neovim starts from its
    // default one-line buffer, writes the seed through the API, and feeds the
    // whole key list as one `:normal!` batch. The seed change therefore stays
    // in the same undo block as the replayed commands, and the batch stops at
    // the first failed motion (`j`/`k` past the buffer edge).
    const seed = case.seed.buffers[case.seed.active];
    const harness = try Harness.initWithSize(std.testing.allocator, "", case.width, case.height);
    defer harness.deinit();

    harness.editor.beginUndoGroup();
    try harness.editor.replaceRange(harness.editor.model.getFullModelRange(), seed.text);
    try harness.editor.setCursorPosition(Position.init(seed.cursor[0], seed.cursor[1]));

    for (case.keys) |token| {
        const event = oracle.keyEvent(token) catch |err| {
            printContext(case, "invalid key token");
            return err;
        };
        harness.sendEvent(event) catch |err| {
            printContext(case, "key handling failed");
            return err;
        };
        if (harness.engine.motion_failed) break;
    }

    const snapshot = case.states[case.states.len - 1];
    const state = snapshot.buffers[snapshot.active];
    const mode_text = state.mode orelse {
        printContext(case, "missing recorded mode");
        return error.UnsupportedCassetteMode;
    };
    const expected_mode = vimMode(mode_text) catch {
        printContext(case, "unsupported recorded mode");
        return error.UnsupportedCassetteMode;
    };
    const expected_cursor = state.cursor orelse {
        printContext(case, "missing recorded cursor");
        return error.MissingCursor;
    };

    const actual_text = try harness.value();
    defer std.testing.allocator.free(actual_text);
    const actual_cursor = harness.cursor();
    const actual_mode = harness.mode();
    const actual_scroll = harness.scroll();
    const expected_scroll = state.scroll orelse {
        std.debug.print("cassette {s}: missing recorded scroll\n", .{case.case});
        return error.MissingScroll;
    };

    if (!std.mem.eql(u8, actual_text, state.text) or
        actual_cursor.lineNumber != expected_cursor[0] or
        actual_cursor.column != expected_cursor[1] or
        actual_mode != expected_mode or
        actual_scroll.top_line != expected_scroll.top_line or
        actual_scroll.left != expected_scroll.left)
    {
        std.debug.print(
            \\
            \\Vim cassette mismatch: {s}
            \\  reference: {s}
            \\  seed: {s}
            \\  expected: text={s} cursor={d}:{d} mode={s} scroll={d}:{d}
            \\  actual:   text={s} cursor={d}:{d} mode={s} scroll={d}:{d}
            \\
        , .{
            case.case,
            case.reference_version,
            seed.text,
            state.text,
            expected_cursor[0],
            expected_cursor[1],
            mode_text,
            expected_scroll.top_line,
            expected_scroll.left,
            actual_text,
            actual_cursor.lineNumber,
            actual_cursor.column,
            @tagName(actual_mode),
            actual_scroll.top_line,
            actual_scroll.left,
        });
        std.debug.print("  keys:", .{});
        for (case.keys) |token| std.debug.print(" {s}", .{token});
        std.debug.print("\n", .{});
        return error.CassetteMismatch;
    }
}

fn vimMode(name: []const u8) !Mode {
    if (std.mem.eql(u8, name, "normal")) return .normal;
    if (std.mem.eql(u8, name, "insert")) return .insert;
    if (std.mem.eql(u8, name, "replace")) return .replace;
    return error.UnsupportedCassetteMode;
}

fn printContext(case: oracle.Case, message: []const u8) void {
    std.debug.print(
        "Vim cassette {s}: {s} (reference {s})\n",
        .{ case.case, message, case.reference_version },
    );
    std.debug.print("  keys:", .{});
    for (case.keys) |token| std.debug.print(" {s}", .{token});
    std.debug.print("\n", .{});
}
