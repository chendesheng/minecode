//! Tree-walk AST evaluator for the Minecode E2E DSL.
const std = @import("std");
const ast = @import("ast.zig");
const util = @import("util.zig");
const screen = @import("../screen.zig");
const fixture = @import("../fixture.zig");
const Session = @import("../session.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Str = ast.Str;
const eq = util.eq;

pub const Value = union(enum) {
    void,
    null,
    bool: bool,
    int: i64,
    float: f64,
    duration_ms: u64,
    string: Str,
    key: Str,
    selector: ast.Selector,
    app,
    app_children,
    app_extension_host,
    screen: ast.Locator,
    cursor: ?ast.Locator,
    highlights: ast.Locator,
    file: Str,
    clipboard,
    process: Str,
};

pub const HighlightCache = struct {
    arena: std.heap.ArenaAllocator,
    source_text: ?Str = null,
    parsed: ?screen.HighlightSnapshot = null,

    pub fn init(backing: Allocator) HighlightCache {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    pub fn deinit(self: *HighlightCache) void {
        self.arena.deinit();
    }

    pub fn get(self: *HighlightCache, raw: Str) !*const screen.HighlightSnapshot {
        if (self.source_text) |prev| {
            if (eq(prev, raw)) return &self.parsed.?;
        }
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const duped = try a.dupe(u8, raw);
        self.parsed = try screen.parseHighlightSnapshot(a, duped);
        self.source_text = duped;
        return &self.parsed.?;
    }
};

pub fn evalExpr(r: anytype, a: Allocator, frame: ?screen.Screen, cache: ?*HighlightCache, expr: ast.Expr) anyerror!Value {
    return switch (expr) {
        .literal => |lit| switch (lit.value) {
            .string => |s| .{ .string = s },
            .int => |n| .{ .int = n },
            .float => |f| .{ .float = f },
            .duration_ms => |ms| .{ .duration_ms = ms },
            .bool => |b| .{ .bool = b },
            .null => .null,
            .selector => |sel| .{ .selector = sel },
            .list, .map => error.UnsupportedValue,
        },
        .ident => |id| {
            if (eq(id.name, "app")) return .app;
            if (eq(id.name, "cursor")) return .{ .cursor = null };
            if (eq(id.name, "clipboard")) return .clipboard;
            return error.UnknownIdentifier;
        },
        .member => |m| try evalMember(r, a, frame, cache, m),
        .call => |call| try evalCall(r, a, frame, cache, call),
        .unary => |u| {
            const v = try evalExpr(r, a, frame, cache, u.operand.*);
            return .{ .bool = !v.bool };
        },
        .binary => |b| try evalBinary(r, a, frame, cache, b),
    };
}

fn evalMember(r: anytype, a: Allocator, frame: ?screen.Screen, cache: ?*HighlightCache, m: anytype) anyerror!Value {
    const target = try evalExpr(r, a, frame, cache, m.target.*);
    const name = m.name;
    return switch (target) {
        .app => {
            if (eq(name, "children")) return .app_children;
            if (eq(name, "extensionHost")) return .app_extension_host;
            return error.InvalidAssertion;
        },
        .app_extension_host => {
            if (eq(name, "ready")) {
                const path = try r.f.file(a, "logs/main.log");
                const data = (try fixture.read(a, r.f.io, path)) orelse return .{ .bool = false };
                return .{ .bool = mem.find(u8, data, "startup: extension-host-ready=") != null };
            }
            return error.UnknownProperty;
        },
        .screen => |loc| {
            const fr = frame orelse return error.NoActiveSession;
            if (eq(name, "text")) {
                const txt = try fr.styledText(a, &loc) orelse return .null;
                return .{ .string = txt };
            }
            if (eq(name, "snapshot")) {
                if (!fr.isVisible(&loc)) return .null;
                return .{ .string = try fr.snapshotAnsi(a, &loc) };
            }
            if (eq(name, "highlights")) return .{ .highlights = loc };
            if (eq(name, "visible")) return .{ .bool = fr.isVisible(&loc) };
            if (eq(name, "cursor")) return .{ .cursor = loc };
            return error.UnknownProperty;
        },
        .cursor => |maybe_loc| {
            const fr = frame orelse return error.NoActiveSession;
            const info = fr.cursorInfo(maybe_loc);
            if (eq(name, "visible")) return .{ .bool = info.visible };
            if (eq(name, "style")) return if (info.style) |s| .{ .string = s } else .null;
            if (eq(name, "shape")) return if (info.shape) |s| .{ .string = s } else .null;
            if (eq(name, "blinking")) return if (info.blinking) |b| .{ .bool = b } else .null;
            if (eq(name, "col")) return if (info.col) |n| .{ .int = n } else .null;
            if (eq(name, "row")) return if (info.row) |n| .{ .int = n } else .null;
            return error.UnknownProperty;
        },
        .file => |reference| {
            if (eq(name, "exists")) return .{ .bool = try r.fileExists(a, reference) };
            if (eq(name, "text")) {
                const raw = try r.readFileRef(a, reference) orelse return .null;
                return .{ .string = try util.normalizeLf(a, raw) };
            }
            return error.UnknownProperty;
        },
        .clipboard => {
            if (eq(name, "text")) {
                const txt = if (r.app) |app| app.clipboardText() else null;
                return if (txt) |s| .{ .string = s } else .null;
            }
            return error.UnknownProperty;
        },
        .process => |pattern| {
            if (eq(name, "running")) {
                const app = r.app orelse return .{ .bool = false };
                try app.tree.observe(r.f.io, app.active);
                return .{ .bool = app.tree.running(pattern) };
            }
            return error.UnknownProperty;
        },
        else => error.UnknownProperty,
    };
}

fn evalBinary(r: anytype, a: Allocator, frame: ?screen.Screen, cache: ?*HighlightCache, b: anytype) anyerror!Value {
    switch (b.op) {
        .@"and" => {
            const left = try evalExpr(r, a, frame, cache, b.left.*);
            if (!left.bool) return .{ .bool = false };
            return try evalExpr(r, a, frame, cache, b.right.*);
        },
        .@"or" => {
            const left = try evalExpr(r, a, frame, cache, b.left.*);
            if (left.bool) return .{ .bool = true };
            return try evalExpr(r, a, frame, cache, b.right.*);
        },
        else => {},
    }

    const left = try evalExpr(r, a, frame, cache, b.left.*);
    const right = try evalExpr(r, a, frame, cache, b.right.*);

    switch (b.op) {
        .eq, .ne => {
            const is_eq = try valuesEqual(frame, cache, left, right);
            return .{ .bool = if (b.op == .eq) is_eq else !is_eq };
        },
        .lt, .le, .gt, .ge => {
            const lf = asNumber(left) orelse return .{ .bool = false };
            const rf = asNumber(right) orelse return .{ .bool = false };
            return .{ .bool = switch (b.op) {
                .lt => lf < rf,
                .le => lf <= rf,
                .gt => lf > rf,
                .ge => lf >= rf,
                else => unreachable,
            } };
        },
        .contains, .not_contains => {
            const matched = try evalContains(a, frame, left, right);
            return .{ .bool = if (b.op == .contains) matched else !matched };
        },
        .matches, .not_matches => {
            const matched = try evalMatches(a, frame, left, right);
            return .{ .bool = if (b.op == .matches) matched else !matched };
        },
        else => unreachable,
    }
}

fn asNumber(v: Value) ?f64 {
    return switch (v) {
        .int => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

fn valuesEqual(frame: ?screen.Screen, cache: ?*HighlightCache, left: Value, right: Value) !bool {
    if (left == .highlights or right == .highlights) {
        const loc = if (left == .highlights) left.highlights else right.highlights;
        const other = if (left == .highlights) right else left;
        if (other != .string) return false;
        const fr = frame orelse return error.NoActiveSession;
        const snap = if (cache) |c| try c.get(other.string) else return error.InvalidComparison;
        return fr.matchesHighlightSnapshot(&loc, snap);
    }
    if (left == .null and right == .null) return true;
    if (left == .null or right == .null) return false;
    return switch (left) {
        .string => |ls| right == .string and eq(ls, right.string),
        .bool => |lb| right == .bool and lb == right.bool,
        .int => |li| switch (right) {
            .int => |ri| li == ri,
            .float => |rf| @as(f64, @floatFromInt(li)) == rf,
            else => false,
        },
        .float => |lf| switch (right) {
            .int => |ri| lf == @as(f64, @floatFromInt(ri)),
            .float => |rf| lf == rf,
            else => false,
        },
        else => false,
    };
}

fn evalContains(a: Allocator, frame: ?screen.Screen, left: Value, right: Value) !bool {
    if (right != .string) return false;
    const needle = right.string;
    return switch (left) {
        .null => false,
        .string => |haystack| mem.find(u8, haystack, needle) != null,
        .screen => |loc| blk: {
            const fr = frame orelse return error.NoActiveSession;
            if (mem.findScalar(u8, needle, '\n') != null) {
                const txt = try fr.styledText(a, &loc) orelse break :blk false;
                break :blk mem.find(u8, txt, needle) != null;
            }
            const res = fr.search(loc, needle);
            break :blk res.rows > 0 and res.count > 0;
        },
        else => error.IncompatibleComparisonTypes,
    };
}

fn evalMatches(a: Allocator, frame: ?screen.Screen, left: Value, right: Value) !bool {
    if (right != .string) return false;
    const pattern = right.string;
    return switch (left) {
        .null => false,
        .string => |haystack| try util.matches(pattern, haystack),
        .screen => |loc| blk: {
            const fr = frame orelse return error.NoActiveSession;
            const txt = try fr.styledText(a, &loc) orelse break :blk false;
            break :blk try util.matches(pattern, txt);
        },
        else => error.IncompatibleComparisonTypes,
    };
}

fn evalCall(r: anytype, a: Allocator, frame: ?screen.Screen, cache: ?*HighlightCache, call: ast.CallExpr) anyerror!Value {
    switch (call.callee.*) {
        .ident => |id| {
            if (eq(id.name, "screen")) return .{ .screen = try evalLocator(r, a, frame, cache, call) };
            if (eq(id.name, "file")) {
                const v = try evalExpr(r, a, frame, cache, call.pos_args[0]);
                return .{ .file = v.string };
            }
            if (eq(id.name, "process")) {
                const v = try evalExpr(r, a, frame, cache, call.pos_args[0]);
                return .{ .process = v.string };
            }
            if (eq(id.name, "key")) {
                const v = try evalExpr(r, a, frame, cache, call.pos_args[0]);
                return .{ .key = try util.keyBytes(a, v.string) };
            }
            if (eq(id.name, "env")) {
                const v = try evalExpr(r, a, frame, cache, call.pos_args[0]);
                return if (r.f.env.get(v.string)) |val| .{ .string = val } else .null;
            }
            if (eq(id.name, "sh")) {
                try execSh(r, a, call);
                return .void;
            }
            return error.UnknownFunction;
        },
        .member => |m| {
            const target = try evalExpr(r, a, frame, cache, m.target.*);
            return switch (target) {
                .app => {
                    try execAppMethod(r, a, m.name, call);
                    return .void;
                },
                .file => |path| {
                    if (eq(m.name, "write")) {
                        const content = try evalExpr(r, a, frame, cache, call.pos_args[0]);
                        const text = switch (content) {
                            .string => |s| s,
                            .null => "",
                            else => return error.InvalidArgumentType,
                        };
                        try fixture.write(r.f.io, try r.f.file(a, path), text);
                        return .void;
                    }
                    return error.UnknownMethod;
                },
                .screen => |loc| try evalScreenMethod(r, a, frame, cache, loc, m.name, call),
                else => error.UnknownMethod,
            };
        },
        else => return error.NotCallable,
    }
}

pub fn evalLocator(r: anytype, a: Allocator, frame: ?screen.Screen, cache: ?*HighlightCache, call: ast.CallExpr) anyerror!ast.Locator {
    var loc: ast.Locator = .{};
    if (call.pos_args.len == 1) {
        const sel = call.pos_args[0].literal.value.selector;
        loc.test_id = sel.test_id;
        loc.row_number = sel.row_number;
    }
    for (call.kw_args) |kw| {
        const val = try evalExpr(r, a, frame, cache, kw.value);
        if (eq(kw.name, "onRow")) {
            if (val == .string) loc.on_row = val.string;
        } else if (eq(kw.name, "excludeRow")) {
            if (val == .string) loc.exclude_row = val.string;
        } else if (eq(kw.name, "text")) {
            loc.text = val.string;
        } else if (eq(kw.name, "fg")) {
            loc.fg = try util.parseHexColor(val.string);
        } else if (eq(kw.name, "bg")) {
            loc.bg = try util.parseHexColor(val.string);
        } else if (eq(kw.name, "col")) {
            const n: usize = @intCast(val.int);
            loc.left = n;
            loc.right = n;
        } else if (eq(kw.name, "row")) {
            const n: usize = @intCast(val.int);
            loc.top = n;
            loc.bottom = n;
        } else if (eq(kw.name, "left")) {
            loc.left = @intCast(val.int);
        } else if (eq(kw.name, "right")) {
            loc.right = @intCast(val.int);
        } else if (eq(kw.name, "top")) {
            loc.top = @intCast(val.int);
        } else if (eq(kw.name, "bottom")) {
            loc.bottom = @intCast(val.int);
        }
    }
    return loc;
}

fn evalScreenMethod(r: anytype, a: Allocator, frame: ?screen.Screen, cache: ?*HighlightCache, base_loc: ast.Locator, name: Str, call: ast.CallExpr) anyerror!Value {
    if (eq(name, "count")) {
        const fr = frame orelse return error.NoActiveSession;
        const needle = (try evalExpr(r, a, frame, cache, call.pos_args[0])).string;
        const res = fr.search(base_loc, needle);
        return .{ .int = @intCast(res.count) };
    }
    if (eq(name, "col") or eq(name, "row")) {
        const fr = frame orelse return error.NoActiveSession;
        const needle = (try evalExpr(r, a, frame, cache, call.pos_args[0])).string;
        const hit = fr.search(base_loc, needle).first orelse return .null;
        return .{ .int = @intCast(if (eq(name, "col")) hit.x + 1 else hit.y + 1) };
    }
    // Mouse actions: click, hover, drag, scroll
    var loc = base_loc;
    var action: screen.MouseAction = .{
        .kind = if (eq(name, "click"))
            .click
        else if (eq(name, "hover"))
            .hover
        else if (eq(name, "drag"))
            .drag
        else if (eq(name, "scroll"))
            .scroll
        else
            return error.UnknownMethod,
    };
    var timeout_ms: u64 = 20_000;
    var idx: usize = 0;
    if (loc.text == null and idx < call.pos_args.len) {
        loc.text = (try evalExpr(r, a, frame, cache, call.pos_args[idx])).string;
        idx += 1;
    }
    if (action.kind == .scroll) {
        if (idx < call.pos_args.len) {
            action.direction = (try evalExpr(r, a, frame, cache, call.pos_args[idx])).string;
            idx += 1;
        }
        if (idx < call.pos_args.len) {
            action.count = @intCast((try evalExpr(r, a, frame, cache, call.pos_args[idx])).int);
            idx += 1;
        }
    }
    for (call.kw_args) |kw| {
        const v = try evalExpr(r, a, frame, cache, kw.value);
        if (eq(kw.name, "button")) {
            action.right_button = eq(v.string, "right");
        } else if (eq(kw.name, "count")) {
            action.count = @intCast(v.int);
        } else if (eq(kw.name, "direction")) {
            action.direction = v.string;
        } else if (eq(kw.name, "timeout")) {
            timeout_ms = v.duration_ms;
        }
    }
    try r.execMouse(loc, action, timeout_ms);
    return .void;
}

fn execSh(r: anytype, a: Allocator, call: ast.CallExpr) !void {
    const script_val = try evalExpr(r, a, null, null, call.pos_args[0]);
    const script_text = switch (script_val) {
        .string => |s| s,
        .null => "",
        else => return error.InvalidArgumentType,
    };
    var timeout_s: f64 = 30;
    for (call.kw_args) |kw| {
        if (eq(kw.name, "timeout")) timeout_s = @as(f64, @floatFromInt(kw.value.literal.value.duration_ms)) / 1000.0;
    }
    const timeout = @min(timeout_s, r.remainingSeconds());
    if (timeout <= 0) return error.CaseTimeout;
    _ = try r.f.command(a, &.{ r.f.shell, "-c", script_text }, timeout);
}

fn execAppMethod(r: anytype, a: Allocator, name: Str, call: ast.CallExpr) !void {
    if (eq(name, "setSettings")) {
        const json_val = try util.exprToJson(a, call.pos_args[0]);
        const raw = try std.json.Stringify.valueAlloc(a, json_val, .{});
        try r.f.settings(raw);
        return;
    }
    if (eq(name, "installExtension")) {
        const spec = (try evalExpr(r, a, null, null, call.pos_args[0])).string;
        var proposed = false;
        var timeout_s: ?f64 = null;
        for (call.kw_args) |kw| {
            if (eq(kw.name, "proposedApi")) proposed = kw.value.literal.value.bool;
            if (eq(kw.name, "timeout")) timeout_s = @as(f64, @floatFromInt(kw.value.literal.value.duration_ms)) / 1000.0;
        }
        const remaining = r.remainingSeconds();
        if (remaining <= 0) return error.CaseTimeout;
        try r.f.install(spec, proposed, timeout_s, remaining);
        return;
    }
    if (eq(name, "packageFixture")) {
        const fixture_name = (try evalExpr(r, a, null, null, call.pos_args[0])).string;
        const timeout = @min(@as(f64, 60), r.remainingSeconds());
        if (timeout <= 0) return error.CaseTimeout;
        const target = try r.f.file(a, try std.fmt.allocPrint(a, "fixtures/{s}.vsix", .{fixture_name}));
        try r.f.package(fixture_name, target, timeout);
        return;
    }
    if (eq(name, "launch")) {
        var opts: Session.LaunchOptions = .{};
        if (call.pos_args.len > 0) {
            const files = try a.alloc(Str, call.pos_args.len);
            for (call.pos_args, files) |arg, *slot| {
                slot.* = (try evalExpr(r, a, null, null, arg)).string;
            }
            opts.files = files;
        }
        for (call.kw_args) |kw| {
            if (eq(kw.name, "cols")) {
                opts.cols = @intCast(kw.value.literal.value.int);
            } else if (eq(kw.name, "rows")) {
                opts.rows = @intCast(kw.value.literal.value.int);
            } else if (eq(kw.name, "session")) {
                opts.session = kw.value.literal.value.bool;
            } else if (eq(kw.name, "noWorkspace")) {
                opts.no_workspace = kw.value.literal.value.bool;
            } else if (eq(kw.name, "shell")) {
                opts.shell = kw.value.literal.value.bool;
            } else if (eq(kw.name, "gitPager")) {
                if (kw.value.literal.value == .string) {
                    const m = kw.value.literal.value.string;
                    opts.git_pager = if (eq(m, "diff")) .diff else .show;
                }
            }
        }
        try r.execLaunch(opts);
        return;
    }
    if (eq(name, "type")) {
        var out: std.ArrayList(u8) = .empty;
        for (call.pos_args) |arg| {
            const v = try evalExpr(r, a, null, null, arg);
            switch (v) {
                .string => |s| try out.appendSlice(a, s),
                .key => |k| try out.appendSlice(a, k),
                .null => return error.MissingEnvironmentVariable,
                else => return error.InvalidArgumentType,
            }
        }
        try r.app.?.send(out.items);
        return;
    }
    if (eq(name, "press")) {
        var out: std.ArrayList(u8) = .empty;
        for (call.pos_args) |arg| {
            const v = try evalExpr(r, a, null, null, arg);
            try out.appendSlice(a, try util.keyBytes(a, v.string));
        }
        try r.app.?.send(out.items);
        return;
    }
    if (eq(name, "resize")) {
        var cols: u16 = 0;
        var rows: u16 = 0;
        if (call.pos_args.len == 2) {
            cols = @intCast(call.pos_args[0].literal.value.int);
            rows = @intCast(call.pos_args[1].literal.value.int);
        } else {
            for (call.kw_args) |kw| {
                if (eq(kw.name, "cols")) cols = @intCast(kw.value.literal.value.int);
                if (eq(kw.name, "rows")) rows = @intCast(kw.value.literal.value.int);
            }
        }
        try r.execResize(cols, rows);
        return;
    }
    if (eq(name, "crash")) {
        try r.execCrash();
        return;
    }
    return error.UnknownMethod;
}
