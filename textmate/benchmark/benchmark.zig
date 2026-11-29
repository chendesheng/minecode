// Port of `vscode-textmate/benchmark/benchmark.js` (microsoft/vscode-textmate
// v9.3.2), extended with allocation accounting, `tokenizeLine2` coverage, and
// incremental live-editing benchmarks.
//
// Usage:
//   cd textmate && zig build bench -Doptimize=ReleaseFast
//   cd textmate && zig build bench -Doptimize=ReleaseFast -- --runs 3 --only large.js,inc-js
//   zig build bench-textmate -Doptimize=ReleaseFast
const std = @import("std");
const vscode_textmate = @import("vscode_textmate");
const tm_main = vscode_textmate.main;
const parseRawGrammar = vscode_textmate.parseRawGrammar;
const rawGrammar = vscode_textmate.rawGrammar;
const onigLib = vscode_textmate.onigLib;
const theme_mod = vscode_textmate.theme;
const json = vscode_textmate.json;
const Allocator = std.mem.Allocator;

const CountingAllocator = struct {
    child: Allocator,
    alloc_count: usize = 0,
    resize_count: usize = 0,
    remap_count: usize = 0,
    free_count: usize = 0,
    total_bytes: usize = 0,
    live_bytes: usize = 0,

    pub fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn snapshot(self: *const CountingAllocator) Snapshot {
        return .{
            .alloc_count = self.alloc_count,
            .resize_count = self.resize_count,
            .remap_count = self.remap_count,
            .free_count = self.free_count,
            .total_bytes = self.total_bytes,
            .live_bytes = self.live_bytes,
        };
    }

    pub const Snapshot = struct {
        alloc_count: usize,
        resize_count: usize,
        remap_count: usize,
        free_count: usize,
        total_bytes: usize,
        live_bytes: usize,

        pub fn diff(after: Snapshot, before: Snapshot) Snapshot {
            return .{
                .alloc_count = after.alloc_count - before.alloc_count,
                .resize_count = after.resize_count - before.resize_count,
                .remap_count = after.remap_count - before.remap_count,
                .free_count = after.free_count - before.free_count,
                .total_bytes = after.total_bytes - before.total_bytes,
                .live_bytes = after.live_bytes -| before.live_bytes,
            };
        }
    };

    const vtable = Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.vtable.alloc(self.child.ptr, len, alignment, ret_addr);
        if (ptr != null) {
            self.alloc_count += 1;
            self.total_bytes += len;
            self.live_bytes += len;
        }
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.vtable.resize(self.child.ptr, memory, alignment, new_len, ret_addr);
        if (ok) {
            self.resize_count += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.total_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes = self.live_bytes -| (memory.len - new_len);
            }
        }
        return ok;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.vtable.remap(self.child.ptr, memory, alignment, new_len, ret_addr);
        if (ptr != null) {
            self.remap_count += 1;
            if (new_len > memory.len) {
                const delta = new_len - memory.len;
                self.total_bytes += delta;
                self.live_bytes += delta;
            } else {
                self.live_bytes = self.live_bytes -| (memory.len - new_len);
            }
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.free_count += 1;
        self.live_bytes = self.live_bytes -| memory.len;
        self.child.vtable.free(self.child.ptr, memory, alignment, ret_addr);
    }
};

fn nowNs(io: std.Io) i64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

fn findDir(io: std.Io, allocator: Allocator, candidates: []const []const u8) ![]u8 {
    for (candidates) |candidate| {
        if (std.Io.Dir.cwd().openDir(io, candidate, .{})) |dir| {
            dir.close(io);
            return allocator.dupe(u8, candidate);
        } else |_| {}
    }
    return error.DirectoryNotFound;
}

fn readFile(allocator: Allocator, io: std.Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
}

fn splitLinesWithEol(allocator: Allocator, content: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(allocator);
    var start: usize = 0;
    var index: usize = 0;
    while (index < content.len) {
        if (content[index] == '\n') {
            // Slice includes the trailing `\n` directly in the target buffer.
            try lines.append(allocator, content[start .. index + 1]);
            index += 1;
            start = index;
        } else if (content[index] == '\r') {
            // Strip CR; tokenizeLine will append LF.
            try lines.append(allocator, content[start..index]);
            if (index + 1 < content.len and content[index + 1] == '\n') index += 1;
            index += 1;
            start = index;
        } else {
            index += 1;
        }
    }
    try lines.append(allocator, content[start..]);
    return lines.toOwnedSlice(allocator);
}

const GrammarLoader = struct {
    allocator: Allocator,
    bench_dir: []const u8,
    test_cases_dir: []const u8,
    raw_grammars: std.ArrayList(*rawGrammar.RawGrammar) = .empty,

    fn deinit(self: *GrammarLoader) void {
        for (self.raw_grammars.items) |raw| {
            raw.deinit();
            self.allocator.destroy(raw);
        }
        self.raw_grammars.deinit(self.allocator);
    }

    fn loadGrammar(context: *anyopaque, io: std.Io, scope_name: []const u8) anyerror!?*rawGrammar.RawGrammar {
        const self: *GrammarLoader = @ptrCast(@alignCast(context));
        const grammar_path = if (std.mem.eql(u8, scope_name, "source.js"))
            try std.fs.path.join(self.allocator, &.{ self.bench_dir, "JavaScript.tmLanguage.json" })
        else if (std.mem.eql(u8, scope_name, "source.ts"))
            try std.fs.path.join(self.allocator, &.{ self.test_cases_dir, "themes/syntaxes/TypeScript.tmLanguage.json" })
        else if (std.mem.eql(u8, scope_name, "source.css"))
            try std.fs.path.join(self.allocator, &.{ self.test_cases_dir, "first-mate/fixtures/css.json" })
        else if (std.mem.eql(u8, scope_name, "source.json"))
            try std.fs.path.join(self.allocator, &.{ self.test_cases_dir, "themes/syntaxes/JSON.tmLanguage" })
        else
            return null;
        defer self.allocator.free(grammar_path);

        const content = try readFile(self.allocator, io, grammar_path);
        defer self.allocator.free(content);
        const raw = try self.allocator.create(rawGrammar.RawGrammar);
        errdefer self.allocator.destroy(raw);
        raw.* = try parseRawGrammar.parseRawGrammar(self.allocator, content, grammar_path);
        errdefer raw.deinit();
        try self.raw_grammars.append(self.allocator, raw);
        return raw;
    }
};

const Corpus = struct {
    id: []const u8,
    filename: []const u8,
    scope: []const u8,
    label: []const u8,
    minified: bool = false,
};

// Mirrors upstream `vscode-textmate/benchmark/benchmark.js`, plus a `source.json`
// run for `JavaScript.tmLanguage.json.txt` alongside upstream's `source.ts` run.
const corpora = [_]Corpus{
    .{ .id = "large.js", .filename = "large.js.txt", .scope = "source.js", .label = "jQuery v2.0.3" },
    .{ .id = "bootstrap.css", .filename = "bootstrap.css.txt", .scope = "source.css", .label = "Bootstrap CSS v3.1.1" },
    .{ .id = "vscode.d.ts", .filename = "vscode.d.ts.txt", .scope = "source.ts", .label = "vscode.d.ts" },
    .{ .id = "json-as-ts", .filename = "JavaScript.tmLanguage.json.txt", .scope = "source.ts", .label = "JSON (upstream source.ts)" },
    .{ .id = "json", .filename = "JavaScript.tmLanguage.json.txt", .scope = "source.json", .label = "JSON (source.json)" },
    .{ .id = "bootstrap.min.css", .filename = "bootstrap.min.css.txt", .scope = "source.css", .label = "Bootstrap CSS v3.1.1 minified", .minified = true },
    .{ .id = "large.min.js", .filename = "large.min.js.txt", .scope = "source.js", .label = "jQuery v2.0.3 minified", .minified = true },
    .{ .id = "main.css", .filename = "main.08642f99.css.txt", .scope = "source.css", .label = "Bootstrap with multi-byte minified", .minified = true },
    .{ .id = "minified.js", .filename = "minified.js.txt", .scope = "source.js", .label = "Simple minified file", .minified = true },
};

const Mode = enum { line, line2, both };

const Config = struct {
    runs: usize = 1,
    only: ?[]const u8 = null,
    mode: Mode = .both,
    skip_minified: bool = false,
    skip_incremental: bool = false,
    with_theme: bool = true,
    emit_fonts: bool = true,
};

fn containsCsv(csv: []const u8, target: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, csv, ',');
    while (it.next()) |item| {
        if (std.mem.eql(u8, item, target)) return true;
    }
    return false;
}

fn parseArgs(args: []const []const u8) !Config {
    var config = Config{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--runs") and i + 1 < args.len) {
            i += 1;
            config.runs = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--only") and i + 1 < args.len) {
            i += 1;
            config.only = args[i];
        } else if (std.mem.eql(u8, arg, "--mode") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "line")) {
                config.mode = .line;
            } else if (std.mem.eql(u8, args[i], "line2")) {
                config.mode = .line2;
            } else if (std.mem.eql(u8, args[i], "both")) {
                config.mode = .both;
            } else {
                return error.InvalidMode;
            }
        } else if (std.mem.eql(u8, arg, "--skip-minified")) {
            config.skip_minified = true;
        } else if (std.mem.eql(u8, arg, "--skip-incremental")) {
            config.skip_incremental = true;
        } else if (std.mem.eql(u8, arg, "--no-theme")) {
            config.with_theme = false;
        } else if (std.mem.eql(u8, arg, "--no-fonts")) {
            config.emit_fonts = false;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.HelpRequested;
        } else {
            return error.UnknownArg;
        }
    }
    return config;
}

const RunResult = struct {
    elapsed_ns: i64,
    tokens: usize,
    checksum: u64,
    alloc_diff: CountingAllocator.Snapshot,
    state_alloc_diff: CountingAllocator.Snapshot,
};

fn tokenizeFullFile(
    io: std.Io,
    grammar: *tm_main.IGrammar,
    lines: []const []const u8,
    binary: bool,
    counting: *CountingAllocator,
    state_counting: *CountingAllocator,
    state_allocator: Allocator,
) !RunResult {
    const before = counting.snapshot();
    const state_before = state_counting.snapshot();
    const start = nowNs(io);

    var rule_stack: ?*tm_main.StateStack = null;
    var token_count: usize = 0;
    var checksum: u64 = 0;

    for (lines) |line| {
        const has_eol = line.len > 0 and line[line.len - 1] == '\n';
        if (binary) {
            const r = if (has_eol)
                try grammar.tokenizeLine2WithEol(io, line, rule_stack, null, 0, state_allocator)
            else
                try grammar.tokenizeLine2WithStateAllocator(io, line, rule_stack, 0, state_allocator);
            rule_stack = r.rule_stack;
            token_count += r.tokens.len / 2;
            for (r.tokens) |val| checksum = checksum *% 31 +% val;
        } else {
            const r = if (has_eol)
                try grammar.tokenizeLineWithEol(io, line, rule_stack, null, 0, state_allocator)
            else
                try grammar.tokenizeLineWithStateAllocator(io, line, rule_stack, 0, state_allocator);
            rule_stack = r.rule_stack;
            token_count += r.tokens.len;
            for (r.tokens) |tok| {
                checksum = checksum *% 31 +% tok.start_index +% (tok.end_index << 16) +% tok.scopes.len;
            }
        }
    }

    const elapsed_ns = nowNs(io) - start;
    const after = counting.snapshot();
    const state_after = state_counting.snapshot();
    return .{
        .elapsed_ns = elapsed_ns,
        .tokens = token_count,
        .checksum = checksum,
        .alloc_diff = after.diff(before),
        .state_alloc_diff = state_after.diff(state_before),
    };
}

const IncrementalResult = struct {
    elapsed_ns: i64,
    edits: usize,
    lines_retokenized: usize,
    alloc_diff: CountingAllocator.Snapshot,
    state_alloc_diff: CountingAllocator.Snapshot,
    checksum: u64,
};

fn findLineContaining(lines: []const []const u8, needle: []const u8, start_at: usize) usize {
    var i = start_at;
    while (i < lines.len) : (i += 1) {
        if (std.mem.indexOf(u8, lines[i], needle) != null) return i;
    }
    return @min(start_at, lines.len -| 1);
}

/// Simulates live single-line typing edits across a pre-tokenized document:
/// alternates editing an interior statement line (same end state as prev_state)
/// and a block-opening line (pushes a state frame onto prev_state, converging
/// with the line's previous end state).
fn benchIncrementalSingleLine(
    io: std.Io,
    allocator: Allocator,
    grammar: *tm_main.IGrammar,
    lines: []const []const u8,
    counting: *CountingAllocator,
    edits_count: usize,
    needle_body: []const u8,
    needle_open: []const u8,
) !IncrementalResult {
    var state_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer state_arena.deinit();
    var state_counting = CountingAllocator{ .child = state_arena.allocator() };
    const state_alloc = state_counting.allocator();

    // Initial full tokenization of the document (not timed).
    const line_states = try allocator.alloc(*tm_main.StateStack, lines.len);
    defer allocator.free(line_states);
    var cur_state: ?*tm_main.StateStack = null;
    for (lines, 0..) |line, idx| {
        const has_eol = line.len > 0 and line[line.len - 1] == '\n';
        const r = if (has_eol)
            try grammar.tokenizeLineWithEol(io, line, cur_state, null, 500, state_alloc)
        else
            try grammar.tokenizeLineWithStateAllocator(io, line, cur_state, 500, state_alloc);
        line_states[idx] = r.rule_stack;
        cur_state = r.rule_stack;
    }

    const body_idx = findLineContaining(lines, needle_body, lines.len / 3);
    const open_idx = findLineContaining(lines, needle_open, lines.len / 2);
    const targets = [_]usize{ body_idx, open_idx };

    var scratch_buf = std.ArrayList(u8).empty;
    defer scratch_buf.deinit(allocator);

    const before = counting.snapshot();
    const state_before = state_counting.snapshot();
    const start = nowNs(io);

    var lines_retokenized: usize = 0;
    var checksum: u64 = 0;
    var edit: usize = 0;
    while (edit < edits_count) : (edit += 1) {
        const line_idx = targets[edit % targets.len];
        const orig_raw = lines[line_idx];
        const orig_line = if (orig_raw.len > 0 and orig_raw[orig_raw.len - 1] == '\n') orig_raw[0 .. orig_raw.len - 1] else orig_raw;
        scratch_buf.clearRetainingCapacity();
        // Append a simulated keystroke comment / identifier edit without changing block structure.
        try scratch_buf.appendSlice(allocator, orig_line);
        try scratch_buf.appendSlice(allocator, " /*k*/");
        if ((edit & 1) == 1) try scratch_buf.append(allocator, ' ');
        try scratch_buf.append(allocator, '\n');

        var idx = line_idx;
        var prev_state: ?*tm_main.StateStack = if (idx == 0) null else line_states[idx - 1];
        while (idx < lines.len) : (idx += 1) {
            const text = if (idx == line_idx) scratch_buf.items else lines[idx];
            const has_eol = text.len > 0 and text[text.len - 1] == '\n';
            const r = if (has_eol)
                try grammar.tokenizeLineWithEol(io, text, prev_state, line_states[idx], 500, state_alloc)
            else
                try grammar.tokenizeLineIncremental(io, text, prev_state, line_states[idx], 500, state_alloc);
            lines_retokenized += 1;
            checksum = checksum *% 31 +% r.tokens.len;
            const converged = r.rule_stack.equals(line_states[idx]);
            if (!converged) line_states[idx] = r.rule_stack;
            prev_state = line_states[idx];
            if (converged) break;
        }
    }

    const elapsed_ns = nowNs(io) - start;
    const after = counting.snapshot();
    const state_after = state_counting.snapshot();
    return .{
        .elapsed_ns = elapsed_ns,
        .edits = edits_count,
        .lines_retokenized = lines_retokenized,
        .alloc_diff = after.diff(before),
        .state_alloc_diff = state_after.diff(state_before),
        .checksum = checksum,
    };
}

/// Simulates toggling an unclosed `/*` multiline comment open and closed inside
/// a pre-tokenized document, forcing a multi-line re-tokenization cascade until
/// the next `*/` or convergence point, plus state stack diff/apply (worker path).
fn benchIncrementalCascade(
    io: std.Io,
    allocator: Allocator,
    grammar: *tm_main.IGrammar,
    lines: []const []const u8,
    counting: *CountingAllocator,
    cycles: usize,
    with_worker_diff: bool,
) !IncrementalResult {
    var state_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer state_arena.deinit();
    var state_counting = CountingAllocator{ .child = state_arena.allocator() };
    const state_alloc = state_counting.allocator();

    const line_states = try allocator.alloc(*tm_main.StateStack, lines.len);
    defer allocator.free(line_states);
    var cur_state: ?*tm_main.StateStack = null;
    for (lines, 0..) |line, idx| {
        const has_eol = line.len > 0 and line[line.len - 1] == '\n';
        const r = if (has_eol)
            try grammar.tokenizeLineWithEol(io, line, cur_state, null, 500, state_alloc)
        else
            try grammar.tokenizeLineWithStateAllocator(io, line, cur_state, 500, state_alloc);
        line_states[idx] = r.rule_stack;
        cur_state = r.rule_stack;
    }

    // Pick an edit span [edit_idx, close_idx] (~40 lines) with matching entry
    // and exit states (balanced nesting, outside comments) so toggling `/*` at
    // edit_idx and a matching `*/` at close_idx deterministically cascades ~40
    // lines and converges cleanly.
    var edit_idx: usize = lines.len / 4;
    var close_idx: usize = @min(edit_idx + 40, lines.len - 1);
    search: while (edit_idx + 50 < lines.len) : (edit_idx += 1) {
        if (edit_idx == 0) continue;
        const line = std.mem.trim(u8, lines[edit_idx], " \t\r\n");
        if (line.len == 0 or std.mem.startsWith(u8, line, "/") or std.mem.startsWith(u8, line, "*")) continue;
        var in_comment = false;
        var node: ?*const vscode_textmate.theme.ScopeStack = &line_states[edit_idx - 1].content_name_scopes_list.?.scope_path;
        while (node) |cur| : (node = cur.parent) {
            if (std.mem.indexOf(u8, cur.scope_name, "comment") != null) {
                in_comment = true;
                break;
            }
        }
        if (in_comment) continue;
        var cand = edit_idx + 25;
        const limit = @min(edit_idx + 60, lines.len - 1);
        while (cand <= limit) : (cand += 1) {
            if (line_states[edit_idx - 1].equals(line_states[cand])) {
                close_idx = cand;
                break :search;
            }
        }
    }

    const edit_body = std.mem.trimEnd(u8, lines[edit_idx], "\n");
    var opened_line = std.ArrayList(u8).empty;
    defer opened_line.deinit(allocator);
    try opened_line.appendSlice(allocator, "/* ");
    try opened_line.appendSlice(allocator, edit_body);
    try opened_line.append(allocator, '\n');

    const close_body = std.mem.trimEnd(u8, lines[close_idx], "\n");
    var closed_line = std.ArrayList(u8).empty;
    defer closed_line.deinit(allocator);
    try closed_line.appendSlice(allocator, close_body);
    try closed_line.appendSlice(allocator, " /* */\n");

    const doc_lines = try allocator.dupe([]const u8, lines);
    defer allocator.free(doc_lines);
    doc_lines[close_idx] = closed_line.items;
    {
        const prev_state = line_states[close_idx - 1];
        const r = try grammar.tokenizeLineWithEol(io, doc_lines[close_idx], prev_state, null, 500, state_alloc);
        line_states[close_idx] = r.rule_stack;
    }

    var worker_diff_arena = std.heap.ArenaAllocator.init(state_counting.allocator());
    defer worker_diff_arena.deinit();

    const before = counting.snapshot();
    const state_before = state_counting.snapshot();
    const start = nowNs(io);

    var lines_retokenized: usize = 0;
    var checksum: u64 = 0;
    var cycle: usize = 0;
    while (cycle < cycles * 2) : (cycle += 1) {
        const opening = (cycle & 1) == 0;
        var idx = edit_idx;
        var prev_state: ?*tm_main.StateStack = if (idx == 0) null else line_states[idx - 1];
        while (idx < doc_lines.len) : (idx += 1) {
            const text = if (idx == edit_idx and opening) opened_line.items else doc_lines[idx];
            const start_stack = prev_state orelse tm_main.INITIAL;
            const has_eol = text.len > 0 and text[text.len - 1] == '\n';
            const r = if (has_eol)
                try grammar.tokenizeLineWithEol(io, text, prev_state, line_states[idx], 500, state_alloc)
            else
                try grammar.tokenizeLineIncremental(io, text, prev_state, line_states[idx], 500, state_alloc);
            lines_retokenized += 1;
            checksum = checksum *% 31 +% r.tokens.len;
            const converged = r.rule_stack.equals(line_states[idx]);
            if (!converged) {
                line_states[idx] = r.rule_stack;
                if (with_worker_diff) {
                    var delta = try tm_main.diffStateStacksRefEq(counting.allocator(), start_stack, r.rule_stack);
                    defer delta.deinit(counting.allocator());
                    const applied = try tm_main.applyStateStackDiff(worker_diff_arena.allocator(), start_stack, delta);
                    if (applied) |st| checksum ^= st.depth;
                }
            }
            prev_state = line_states[idx];
            if (converged) break;
        }
    }

    const elapsed_ns = nowNs(io) - start;
    const after = counting.snapshot();
    const state_after = state_counting.snapshot();
    return .{
        .elapsed_ns = elapsed_ns,
        .edits = cycles * 2,
        .lines_retokenized = lines_retokenized,
        .alloc_diff = after.diff(before),
        .state_alloc_diff = state_after.diff(state_before),
        .checksum = checksum,
    };
}

fn loadDarkPlusTheme(allocator: Allocator, io: std.Io, test_cases_dir: []const u8) !theme_mod.RawTheme {
    const path = try std.fs.path.join(allocator, &.{ test_cases_dir, "themes/dark_vs.json" });
    defer allocator.free(path);
    const content = try readFile(allocator, io, path);
    const parsed = try json.parseJSON(allocator, content, path, false);
    return try theme_mod.rawThemeFromValue(allocator, parsed);
}

fn formatMs(ns: i64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn formatKiB(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / 1024.0;
}

fn medianI64(allocator: Allocator, values: []const i64) !i64 {
    const copy = try allocator.dupe(i64, values);
    defer allocator.free(copy);
    std.mem.sort(i64, copy, {}, std.sort.asc(i64));
    return copy[copy.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = init.gpa;

    var out_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);
    const config = parseArgs(args) catch |err| {
        if (err != error.HelpRequested) {
            try out.print("error: {s}\n", .{@errorName(err)});
        }
        try out.print(
            \\usage: textmate-bench [options]
            \\  --runs <N>           Number of timed runs per benchmark (default 1)
            \\  --only <csv>         Filter benchmark IDs (e.g. large.js,vscode.d.ts,inc-single-js)
            \\  --mode <line|line2|both>  Tokenize mode for full-file suite (default both)
            \\  --skip-minified      Skip minified file benchmarks
            \\  --skip-incremental   Skip incremental live-editing benchmarks
            \\  --no-theme           Run with empty default theme instead of dark_vs.json
            \\  --no-fonts           Disable FontAttribute / LineFonts tracking (terminal mode)
            \\
        , .{});
        return;
    };

    const bench_dir = try findDir(io, arena, &.{ "benchmark", "textmate/benchmark", "vscode-textmate/benchmark" });
    const test_cases_dir = try findDir(io, arena, &.{ "test-cases", "textmate/test-cases", "vscode-textmate/test-cases" });

    // Use a CountingAllocator over smp_allocator for the tokenizer & OnigLib so
    // we measure exact allocator calls and requested bytes during tokenization.
    var counting = CountingAllocator{ .child = std.heap.smp_allocator };
    const tm_alloc = counting.allocator();

    var loader = GrammarLoader{
        .allocator = gpa,
        .bench_dir = bench_dir,
        .test_cases_dir = test_cases_dir,
    };
    defer loader.deinit();

    var raw_theme: ?theme_mod.RawTheme = null;
    if (config.with_theme) {
        raw_theme = try loadDarkPlusTheme(arena, io, test_cases_dir);
    }

    var onig_lib = onigLib.OnigLib.init(tm_alloc);
    const registry = try tm_main.Registry.init(tm_alloc, .{
        .onig_lib = onig_lib.interface(),
        .theme = if (raw_theme) |*t| t else null,
        .emit_fonts = config.emit_fonts,
        .context = &loader,
        .load_grammar = GrammarLoader.loadGrammar,
    });
    defer registry.dispose();

    // Preload grammars so compilation happens once outside timing, matching upstream.
    const scopes = [_][]const u8{ "source.js", "source.css", "source.ts", "source.json" };
    for (scopes) |scope| {
        _ = try registry.loadGrammar(io, scope);
    }

    try out.print("# TextMate Benchmark (runs={d}, theme={s}, fonts={})\n\n", .{
        config.runs,
        if (config.with_theme) "dark_vs" else "default",
        config.emit_fonts,
    });

    // 1. Full-file upstream benchmark suite
    try out.print("## Full-File Tokenization\n", .{});
    try out.print("| Benchmark | Mode | Lines | Time (ms) | Tokens | Allocs | Alloc KiB | State Allocs | State KiB | Checksum |\n", .{});
    try out.print("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n", .{});

    for (corpora) |corpus| {
        if (corpus.minified and config.skip_minified) continue;
        if (config.only) |only| {
            if (!containsCsv(only, corpus.id)) continue;
        }

        const file_path = try std.fs.path.join(arena, &.{ bench_dir, corpus.filename });
        const content = try readFile(arena, io, file_path);
        const lines = try splitLinesWithEol(arena, content);
        const grammar = (try registry.loadGrammar(io, corpus.scope)) orelse continue;

        const modes = switch (config.mode) {
            .line => &[_]bool{false},
            .line2 => &[_]bool{true},
            .both => &[_]bool{ false, true },
        };

        for (modes) |binary| {
            var times = std.ArrayList(i64).empty;
            defer times.deinit(arena);
            var last_res: RunResult = undefined;

            for (0..config.runs) |_| {
                var state_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer state_arena.deinit();
                var state_counting = CountingAllocator{ .child = state_arena.allocator() };

                last_res = try tokenizeFullFile(
                    io,
                    grammar,
                    lines,
                    binary,
                    &counting,
                    &state_counting,
                    state_counting.allocator(),
                );
                try times.append(arena, last_res.elapsed_ns);
            }

            const med_ns = try medianI64(arena, times.items);
            try out.print(
                "| {s} ({s}) | {s} | {d} | {d:.2} | {d} | {d} | {d:.1} | {d} | {d:.1} | 0x{x:0>8} |\n",
                .{
                    corpus.id,
                    corpus.label,
                    if (binary) "line2" else "line",
                    lines.len,
                    formatMs(med_ns),
                    last_res.tokens,
                    last_res.alloc_diff.alloc_count,
                    formatKiB(last_res.alloc_diff.total_bytes),
                    last_res.state_alloc_diff.alloc_count,
                    formatKiB(last_res.state_alloc_diff.total_bytes),
                    @as(u32, @truncate(last_res.checksum)),
                },
            );
            try out.flush();
        }
    }

    if (config.skip_incremental) return;

    // 2. Incremental / live-editing benchmark suite
    try out.print("\n## Incremental Live-Editing Tokenization\n", .{});
    try out.print("| Scenario | Edits | Lines | Time (ms) | us/edit | Allocs | Alloc KiB | State Allocs | State KiB | Checksum |\n", .{});
    try out.print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n", .{});

    const IncSpec = struct {
        id: []const u8,
        filename: []const u8,
        scope: []const u8,
        kind: enum { single_line, cascade, cascade_worker },
        count: usize,
        needle_body: []const u8 = "",
        needle_open: []const u8 = "",
    };

    const inc_specs = [_]IncSpec{
        .{
            .id = "inc-single-js",
            .filename = "large.js.txt",
            .scope = "source.js",
            .kind = .single_line,
            .count = 500,
            .needle_body = "return ",
            .needle_open = "function(",
        },
        .{
            .id = "inc-single-ts",
            .filename = "vscode.d.ts.txt",
            .scope = "source.ts",
            .kind = .single_line,
            .count = 500,
            .needle_body = "readonly ",
            .needle_open = "interface ",
        },
        .{
            .id = "inc-cascade-js",
            .filename = "large.js.txt",
            .scope = "source.js",
            .kind = .cascade,
            .count = 20,
        },
        .{
            .id = "inc-cascade-ts",
            .filename = "vscode.d.ts.txt",
            .scope = "source.ts",
            .kind = .cascade,
            .count = 20,
        },
        .{
            .id = "inc-worker-js",
            .filename = "large.js.txt",
            .scope = "source.js",
            .kind = .cascade_worker,
            .count = 20,
        },
    };

    for (inc_specs) |spec| {
        if (config.only) |only| {
            if (!containsCsv(only, spec.id)) continue;
        }
        const file_path = try std.fs.path.join(arena, &.{ bench_dir, spec.filename });
        const content = try readFile(arena, io, file_path);
        const lines = try splitLinesWithEol(arena, content);
        const grammar = (try registry.loadGrammar(io, spec.scope)) orelse continue;

        var times = std.ArrayList(i64).empty;
        defer times.deinit(arena);
        var last_res: IncrementalResult = undefined;

        for (0..config.runs) |_| {
            last_res = switch (spec.kind) {
                .single_line => try benchIncrementalSingleLine(
                    io,
                    gpa,
                    grammar,
                    lines,
                    &counting,
                    spec.count,
                    spec.needle_body,
                    spec.needle_open,
                ),
                .cascade => try benchIncrementalCascade(io, gpa, grammar, lines, &counting, spec.count, false),
                .cascade_worker => try benchIncrementalCascade(io, gpa, grammar, lines, &counting, spec.count, true),
            };
            try times.append(arena, last_res.elapsed_ns);
        }

        const med_ns = try medianI64(arena, times.items);
        const us_per_edit = @as(f64, @floatFromInt(med_ns)) / (@as(f64, @floatFromInt(last_res.edits)) * 1000.0);
        try out.print(
            "| {s} | {d} | {d} | {d:.2} | {d:.1} | {d} | {d:.1} | {d} | {d:.1} | 0x{x:0>8} |\n",
            .{
                spec.id,
                last_res.edits,
                last_res.lines_retokenized,
                formatMs(med_ns),
                us_per_edit,
                last_res.alloc_diff.alloc_count,
                formatKiB(last_res.alloc_diff.total_bytes),
                last_res.state_alloc_diff.alloc_count,
                formatKiB(last_res.state_alloc_diff.total_bytes),
                @as(u32, @truncate(last_res.checksum)),
            },
        );
        try out.flush();
    }
}
