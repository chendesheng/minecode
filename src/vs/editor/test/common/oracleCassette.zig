// Reference cassette format for the native Vim and Helix engines.
//
// A cassette is one JSON file describing one or more seed buffers, a key
// sequence and the states recorded from a reference implementation. A
// single-document case is a one-item `buffers` array. Editor cases replay in
// `src/vs/editor/contrib/{vim,helix}/test/browser`; workbench cases replay
// through the terminal workbench.
//
// This is a test helper, not a port of an upstream file.

const std = @import("std");
const ui = @import("ui");

pub const schema_version: u32 = 2;

pub const Cursor = [2]usize; // [1-based line, 1-based UTF-8 byte column]

/// The replay target. Editor cases use the single-editor oracle harness;
/// workbench cases use the real terminal workbench so tabs and splits exist.
pub const Kind = enum { editor, workbench };

pub const BufferSeed = struct {
    name: ?[]const u8 = null,
    text: []const u8,
    /// Primary/only cursor. Multi-cursor seeds additionally list all cursor
    /// positions in `cursors`.
    cursor: Cursor,
    cursors: ?[]Cursor = null,
};

pub const Seed = struct {
    active: usize = 0,
    buffers: []BufferSeed,
};

pub const RecordedSelection = struct {
    anchor: Cursor,
    head: Cursor,
};

/// Reference viewport position. The corpus uses short lines, so the top line
/// is the first visible model line and `left` is the horizontal cell offset.
pub const RecordedScroll = struct {
    top_line: usize,
    left: usize = 0,
};

pub const BufferState = struct {
    name: ?[]const u8 = null,
    text: []const u8,
    /// Final cursor. Editor states require it; inactive workbench buffers
    /// record only their text.
    cursor: ?Cursor = null,
    mode: ?[]const u8 = null,
    /// The prompt excludes the leading colon. Both oracles report a
    /// one-based UTF-8 byte column, independent of the document cursor.
    command_line: ?struct { text: []const u8, cursor: usize } = null,
    /// Vim's inclusive Visual origin, independent of the editor's ranges.
    visual_anchor: ?Cursor = null,
    selection_count: ?usize = null,
    /// All selection/cursor positions, when the reference recorder emits them.
    cursors: ?[]Cursor = null,
    /// Raw anchor/head ranges, when the reference recorder emits them.
    selections: ?[]RecordedSelection = null,
    /// Viewport top-left position, when the reference recorder emits it.
    scroll: ?RecordedScroll = null,
};

pub const Split = enum { none, vertical, horizontal, mixed };

pub const LayoutGroup = struct {
    /// Tab names in left-to-right order for this group.
    tabs: []const []const u8,
    active_tab: usize = 0,
};

pub const Layout = struct {
    split: Split,
    /// Groups in spatial order (top-to-bottom, then left-to-right).
    groups: []LayoutGroup,
    active_group: usize = 0,
};

pub const State = struct {
    active: usize = 0,
    buffers: []BufferState,
    /// Workbench layout recorded for split/tab cases.
    layout: ?Layout = null,
};

pub const Case = struct {
    schema: u32,
    kind: Kind = .editor,
    engine: []const u8,
    reference: []const u8,
    reference_version: []const u8,
    case: []const u8,
    width: usize = 60,
    wrap: bool = false,
    typed: bool = false,
    shiftwidth: ?usize = null,
    /// Visible text rows. The reference recorder maps this to its inner area.
    height: usize = 12,
    seed: Seed,
    keys: []const []const u8,
    states: []const State,
};

pub const Loaded = struct {
    name: []const u8,
    case: Case,
};

pub const LoadError = error{
    EmptyCassetteDirectory,
    UnsupportedSchema,
    InvalidCassette,
    UseHelixMinusKeyName,
};

/// Loads every `*.json` cassette in `dir_path`, sorted by filename.
///
/// All returned memory is allocated from `allocator`; callers normally pass an
/// arena allocator and release it after the test.
pub fn load(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]Loaded {
    const dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        try names.ensureUnusedCapacity(allocator, 1);
        names.appendAssumeCapacity(try allocator.dupe(u8, entry.name));
    }
    if (names.items.len == 0) return LoadError.EmptyCassetteDirectory;
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    var result: std.ArrayList(Loaded) = .empty;
    errdefer result.deinit(allocator);
    for (names.items) |name| {
        const bytes = try dir.readFileAlloc(io, name, allocator, .limited(1 << 22));
        defer allocator.free(bytes);
        try result.append(allocator, try parseCase(allocator, name, bytes));
    }
    return result.toOwnedSlice(allocator);
}

/// Parses one cassette by name. The returned memory is owned by `allocator`.
pub fn parseCase(allocator: std.mem.Allocator, name: []const u8, bytes: []const u8) !Loaded {
    const case = std.json.parseFromSliceLeaky(Case, allocator, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return LoadError.InvalidCassette;
    if (case.schema != schema_version) return LoadError.UnsupportedSchema;
    if (case.keys.len == 0) return LoadError.InvalidCassette;
    // helix-view/src/input.rs splits modifiers on '-'. A modified hyphen
    // must be named "minus" even though the shared replay decoder accepts '-'.
    if (std.mem.eql(u8, case.engine, "helix")) {
        for (case.keys) |token| {
            if (std.mem.eql(u8, token, "<A-->") or std.mem.eql(u8, token, "<C-->"))
                return LoadError.UseHelixMinusKeyName;
        }
    }
    return .{
        .name = try allocator.dupe(u8, name),
        .case = case,
    };
}

/// Converts one cassette key token into a UI key event.
///
/// A token is a single UTF-8 scalar or one of the bracketed names documented
/// in `scripts/oracle/README.md` (`<Esc>`, `<CR>`, `<C-x>`, `<A-x>`, ...).
pub fn keyEvent(token: []const u8) !ui.KeyEvent {
    if (token.len == 0) return error.EmptyKeyToken;
    if (token.len >= 3 and token[0] == '<' and token[token.len - 1] == '>') {
        const inner = token[1 .. token.len - 1];
        if (std.mem.eql(u8, inner, "Esc") or std.mem.eql(u8, inner, "Escape")) return .{ .key = .escape };
        if (std.mem.eql(u8, inner, "CR") or std.mem.eql(u8, inner, "Enter")) return .{ .key = .enter };
        if (std.mem.eql(u8, inner, "Tab")) return .{ .key = .tab };
        if (std.mem.eql(u8, inner, "BS") or std.mem.eql(u8, inner, "Backspace")) return .{ .key = .backspace };
        if (std.mem.eql(u8, inner, "Del") or std.mem.eql(u8, inner, "Delete")) return .{ .key = .delete };
        if (std.mem.eql(u8, inner, "Space")) return .{ .key = .{ .char = ' ' } };
        if (std.mem.eql(u8, inner, "Up")) return .{ .key = .up };
        if (std.mem.eql(u8, inner, "Down")) return .{ .key = .down };
        if (std.mem.eql(u8, inner, "Left")) return .{ .key = .left };
        if (std.mem.eql(u8, inner, "Right")) return .{ .key = .right };
        if (std.mem.eql(u8, inner, "Home")) return .{ .key = .home };
        if (std.mem.eql(u8, inner, "End")) return .{ .key = .end };
        if (std.mem.eql(u8, inner, "PageUp")) return .{ .key = .page_up };
        if (std.mem.eql(u8, inner, "PageDown")) return .{ .key = .page_down };
        if (std.mem.eql(u8, inner, "lt")) return .{ .key = .{ .char = '<' } };

        if (inner.len >= 3 and (inner[0] == 'C' or inner[0] == 'A') and inner[1] == '-') {
            // Helix names a modified hyphen "minus" in macro notation.
            const code = inner[2..];
            if (code.len != 1 and !std.mem.eql(u8, code, "minus")) return error.UnknownKeyToken;
            return .{
                .key = .{ .char = if (code.len == 1) try singleScalar(code) else '-' },
                .mods = .{
                    .ctrl = inner[0] == 'C',
                    .alt = inner[0] == 'A',
                },
            };
        }
        return error.UnknownKeyToken;
    }
    return .{ .key = .{ .char = try singleScalar(token) } };
}

fn singleScalar(token: []const u8) !u21 {
    const len = try std.unicode.utf8ByteSequenceLength(token[0]);
    if (len != token.len) return error.MultiCharacterKeyToken;
    return std.unicode.utf8Decode(token);
}

test "oracle cassette key tokens" {
    const expect = std.testing.expect;
    const event = try keyEvent("d");
    try expect(event.key == .char and event.key.char == 'd');
    try expect(!event.mods.ctrl and !event.mods.alt);

    const escape = try keyEvent("<Esc>");
    try expect(escape.key == .escape);

    const ctrl = try keyEvent("<C-r>");
    try expect(ctrl.key == .char and ctrl.key.char == 'r' and ctrl.mods.ctrl);

    const alt = try keyEvent("<A-x>");
    try expect(alt.key == .char and alt.key.char == 'x' and alt.mods.alt);

    const minus = try keyEvent("<A-minus>");
    try expect(minus.key == .char and minus.key.char == '-' and minus.mods.alt);

    const space = try keyEvent("<Space>");
    try expect(space.key == .char and space.key.char == ' ');

    const lt = try keyEvent("<lt>");
    try expect(lt.key == .char and lt.key.char == '<');

    try std.testing.expectError(error.UnknownKeyToken, keyEvent("<Nope>"));
    try std.testing.expectError(error.MultiCharacterKeyToken, keyEvent("ab"));
    try std.testing.expectError(error.EmptyKeyToken, keyEvent(""));
}

test "Helix cassettes require the named minus key with modifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefix =
        \\{"schema":2,"engine":"helix","reference":"helix","reference_version":"test",
        \\"case":"minus","seed":{"buffers":[]},"states":[],"keys":[
    ;
    inline for (.{ "<A-->", "<C-->" }) |token| {
        try std.testing.expectError(LoadError.UseHelixMinusKeyName, parseCase(arena.allocator(), "minus.json", prefix ++ "\"" ++ token ++ "\"]}"));
    }
    _ = try parseCase(arena.allocator(), "minus.json", prefix ++ "\"-\",\"<A-minus>\",\"<C-minus>\"]}");
}

test "oracle cassette parses a case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const loaded = try parseCase(arena.allocator(), "normal_dw.json",
        \\{
        \\  "schema": 2,
        \\  "kind": "editor",
        \\  "engine": "vim",
        \\  "reference": "neovim",
        \\  "reference_version": "test",
        \\  "case": "normal_dw",
        \\  "seed": { "active": 0, "buffers": [{ "text": "one two\n", "cursor": [1, 1] }] },
        \\  "keys": ["d", "w"],
        \\  "states": [{
        \\    "active": 0,
        \\    "buffers": [{ "text": "two\n", "cursor": [1, 1], "mode": "normal" }]
        \\  }]
        \\}
    );
    try std.testing.expectEqualStrings("normal_dw.json", loaded.name);
    try std.testing.expectEqualStrings("vim", loaded.case.engine);
    try std.testing.expectEqualStrings("dw", try std.mem.concat(arena.allocator(), u8, loaded.case.keys));
    try std.testing.expectEqual(@as(usize, 1), loaded.case.states.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.case.states[0].buffers[0].cursor.?[0]);
}

test "oracle cassette parses recorded selections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const loaded = try parseCase(arena.allocator(), "insert_i.json",
        \\{
        \\  "schema": 2,
        \\  "engine": "helix",
        \\  "reference": "helix",
        \\  "reference_version": "test",
        \\  "case": "insert_i",
        \\  "seed": { "buffers": [{ "text": "abc\n", "cursor": [1, 1] }] },
        \\  "keys": ["i", "X", "<Esc>"],
        \\  "states": [{
        \\    "buffers": [{ "text": "Xabc\n",
        \\    "cursor": [1, 2],
        \\    "mode": "normal",
        \\    "selection_count": 1,
        \\    "selections": [{ "anchor": [1, 3], "head": [1, 2] }] }]
        \\  }]
        \\}
    );
    const state = loaded.case.states[0].buffers[0];
    const selections = state.selections orelse return error.MissingSelections;
    try std.testing.expectEqual(@as(usize, 1), selections.len);
    try std.testing.expectEqual(@as(usize, 1), selections[0].anchor[0]);
    try std.testing.expectEqual(@as(usize, 3), selections[0].anchor[1]);
    try std.testing.expectEqual(@as(usize, 2), selections[0].head[1]);
}

test "oracle cassette loads JSON filenames in sorted order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    try std.testing.expectError(LoadError.EmptyCassetteDirectory, load(allocator, io, dir_path));
    const json = @embedFile("../../contrib/helix/test/data/oracle/append_a.json");
    try tmp.dir.writeFile(io, .{ .sub_path = "b.json", .data = json });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.json", .data = json });
    try tmp.dir.writeFile(io, .{ .sub_path = "log.txt", .data = "" });
    const cases = try load(allocator, io, dir_path);
    try std.testing.expectEqual(2, cases.len);
    try std.testing.expectEqualStrings("a.json", cases[0].name);
    try std.testing.expectEqualStrings("b.json", cases[1].name);
}

pub fn checkCommandLine(state: BufferState, input: ?*const ui.InputBox) !void {
    try std.testing.expectEqual(std.mem.eql(u8, state.mode orelse "", "command_line"), state.command_line != null);
    try std.testing.expectEqual(state.command_line != null, input != null);
    if (state.command_line) |expected| {
        try std.testing.expectEqualStrings(expected.text, input.?.getValue());
        try std.testing.expectEqual(expected.cursor, input.?.cursor + 1);
    }
}
