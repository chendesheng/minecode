//! Static type checker, object/method schema validator, and session lifecycle FSM.
//! Runs completely before launching Minecode (powering `--check`).
const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;
const Str = ast.Str;
const eq = util.eq;

pub const Type = enum {
    void,
    bool,
    int,
    float,
    duration,
    string,
    opt_string,
    opt_int,
    opt_bool,
    null_lit,
    key,
    selector,
    list,
    map,
    app,
    app_children,
    app_extension_host,
    screen,
    cursor,
    highlights,
    file,
    process,
    clipboard,

    pub fn isStringLike(t: Type) bool {
        return t == .string or t == .opt_string;
    }

    pub fn isIntLike(t: Type) bool {
        return t == .int or t == .opt_int;
    }

    pub fn isNumericLike(t: Type) bool {
        return t == .int or t == .opt_int or t == .float;
    }

    pub fn isBoolLike(t: Type) bool {
        return t == .bool or t == .opt_bool;
    }
};

const Checker = struct {
    a: Allocator,
    source: Str,
    at: *lexer.Location,
    launched: bool = false,
    active: bool = false,
    watching: bool = false,
    track_processes: bool = false,
    needs_composer_phar: bool = false,

    const ExprMeta = struct {
        ty: Type,
        uses_app_lifecycle: bool = false,
        uses_children: bool = false,
        uses_extension_host: bool = false,
        uses_process: bool = false,
        app_state_target: ?ast.AppState = null,
        process_only_running: bool = false,
        process_only_negated: bool = false,
    };

    fn setAt(self: *Checker, span: ast.Span) void {
        self.at.* = .{
            .line = span.line,
            .col = span.col,
            .source = ast.lineSlice(self.source, span.line),
        };
    }

    fn checkStmts(self: *Checker, stmts: []ast.Stmt) anyerror!void {
        for (stmts) |*stmt| {
            self.setAt(stmt.span());
            switch (stmt.*) {
                .call => |call| {
                    const meta = try self.checkCall(call, false);
                    if (meta.ty != .void) {
                        self.setAt(call.span);
                        return error.ExpectedActionStatement;
                    }
                },
                .expect => |*exp| try self.checkExpect(exp),
                .fswatch => |*watch| {
                    if (self.watching) {
                        self.setAt(watch.span);
                        return error.NestedWatch;
                    }
                    const dir_t = (try self.checkExpr(watch.dir, false)).ty;
                    const log_t = (try self.checkExpr(watch.log, false)).ty;
                    if (dir_t != .string or log_t != .string) return error.InvalidArgumentType;
                    if (literalString(watch.dir)) |s| try util.pathName(s) else return error.ExpectedStringLiteral;
                    if (literalString(watch.log)) |s| try util.pathName(s) else return error.ExpectedStringLiteral;
                    self.watching = true;
                    try self.checkStmts(@constCast(watch.body));
                    self.watching = false;
                },
            }
        }
    }

    fn checkExpect(self: *Checker, exp: *ast.ExpectStmt) !void {
        var seen_timeout = false;
        var seen_for = false;
        for (exp.opts) |opt| {
            self.setAt(opt.span);
            if (eq(opt.name, "timeout")) {
                if (seen_timeout) return error.DuplicateOption;
                seen_timeout = true;
                exp.timeout_ms = try self.checkDuration(opt.value, true);
            } else if (eq(opt.name, "for")) {
                if (seen_for) return error.DuplicateOption;
                seen_for = true;
                exp.hold_ms = try self.checkDuration(opt.value, false);
            } else return error.UnknownOption;
        }
        if (seen_timeout and seen_for) {
            self.setAt(exp.span);
            return error.ConflictingExpectOptions;
        }

        const is_block = exp.is_block;
        for (exp.exprs) |expr| {
            const meta = try self.checkExpr(expr, true);
            if (meta.ty != .bool) {
                self.setAt(expr.span());
                return error.ExpectedBooleanExpression;
            }
            if (meta.uses_extension_host) exp.extension_host_ready = true;
            if (is_block and (meta.uses_app_lifecycle or meta.uses_children)) {
                self.setAt(expr.span());
                return error.LifecycleCheckNotAllowedInBlock;
            }
            if (!is_block) {
                if (meta.app_state_target) |target| {
                    if (exp.hold_ms != null) {
                        self.setAt(exp.span);
                        return error.InvalidAppStateHold;
                    }
                    exp.app_wait_state = target;
                    if (target == .stopped) self.active = false;
                }
                if (meta.uses_children) {
                    exp.children_stopped = true;
                }
                if (meta.process_only_running) {
                    exp.process_only = .{ .negated = false };
                } else if (meta.process_only_negated) {
                    exp.process_only = .{ .negated = true };
                }
            }
        }
    }

    fn checkDuration(self: *Checker, expr: ast.Expr, allow_zero: bool) !u64 {
        self.setAt(expr.span());
        return switch (expr) {
            .literal => |lit| switch (lit.value) {
                .duration_ms => |ms| {
                    if (!allow_zero and ms == 0) return error.InvalidDuration;
                    return ms;
                },
                else => error.ExpectedDuration,
            },
            else => error.ExpectedDuration,
        };
    }

    fn checkPositiveInt(self: *Checker, expr: ast.Expr) !usize {
        self.setAt(expr.span());
        return switch (expr) {
            .literal => |lit| switch (lit.value) {
                .int => |n| {
                    if (n <= 0) return error.ExpectedPositiveInteger;
                    return std.math.cast(usize, n) orelse error.InvalidInteger;
                },
                else => error.ExpectedInteger,
            },
            else => error.ExpectedInteger,
        };
    }

    fn checkU16Size(self: *Checker, expr: ast.Expr) !u16 {
        const n = try self.checkPositiveInt(expr);
        return std.math.cast(u16, n) orelse error.InvalidSize;
    }

    fn checkBoolLit(self: *Checker, expr: ast.Expr) !bool {
        self.setAt(expr.span());
        return switch (expr) {
            .literal => |lit| switch (lit.value) {
                .bool => |b| b,
                else => error.ExpectedBoolean,
            },
            else => error.ExpectedBoolean,
        };
    }

    fn checkStringLit(self: *Checker, expr: ast.Expr) !Str {
        self.setAt(expr.span());
        return literalString(expr) orelse error.ExpectedStringLiteral;
    }

    fn checkExpr(self: *Checker, expr: ast.Expr, in_expect: bool) anyerror!ExprMeta {
        self.setAt(expr.span());
        return switch (expr) {
            .literal => |lit| .{ .ty = switch (lit.value) {
                .string => .string,
                .int => .int,
                .float => .float,
                .duration_ms => .duration,
                .bool => .bool,
                .null => .null_lit,
                .selector => .selector,
                .list => |items| blk: {
                    for (items) |item| _ = try self.checkExpr(item, in_expect);
                    break :blk .list;
                },
                .map => |entries| blk: {
                    for (entries) |entry| _ = try self.checkExpr(entry.value, in_expect);
                    break :blk .map;
                },
            } },
            .ident => |id| {
                if (eq(id.name, "app")) return .{ .ty = .app };
                if (eq(id.name, "cursor")) {
                    if (!self.active) return error.NoActiveSession;
                    return .{ .ty = .cursor };
                }
                if (eq(id.name, "clipboard")) {
                    if (!self.active) return error.NoActiveSession;
                    return .{ .ty = .clipboard };
                }
                return error.UnknownIdentifier;
            },
            .member => |m| try self.checkMember(m, in_expect),
            .call => |call| try self.checkCall(call, in_expect),
            .unary => |u| {
                // `not process("x").running` is valid after `app.stopped` (waits for exit).
                if (u.op == .not and isProcessRunningExpr(u.operand.*)) {
                    const inner = try self.checkProcessRunning(u.operand.*, true);
                    return .{
                        .ty = .bool,
                        .uses_process = true,
                        .process_only_negated = true,
                        .uses_app_lifecycle = inner.uses_app_lifecycle,
                    };
                }
                const operand = try self.checkExpr(u.operand.*, in_expect);
                if (operand.ty != .bool) return error.ExpectedBooleanExpression;
                if (operand.uses_app_lifecycle) return error.CannotNegateAppState;
                return .{
                    .ty = .bool,
                    .uses_children = operand.uses_children,
                    .uses_extension_host = operand.uses_extension_host,
                    .uses_process = operand.uses_process,
                };
            },
            .binary => |b| try self.checkBinary(b, in_expect),
        };
    }

    fn isProcessRunningExpr(expr: ast.Expr) bool {
        if (expr != .member) return false;
        if (!eq(expr.member.name, "running")) return false;
        const target = expr.member.target.*;
        if (target != .call) return false;
        const callee = target.call.callee.*;
        return callee == .ident and eq(callee.ident.name, "process");
    }

    fn checkProcessRunning(self: *Checker, expr: ast.Expr, negated: bool) !ExprMeta {
        const call = expr.member.target.call;
        if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
        const pat = try self.checkStringLit(call.pos_args[0]);
        if (pat.len == 0) return error.InvalidProcess;
        if (!self.active and (!self.launched or !negated)) return error.NoActiveSession;
        self.track_processes = true;
        return .{ .ty = .bool, .uses_process = true, .process_only_running = !negated, .process_only_negated = negated };
    }

    fn checkMember(self: *Checker, m: anytype, in_expect: bool) !ExprMeta {
        const target = try self.checkExpr(m.target.*, in_expect);
        const name = m.name;
        self.setAt(m.span);
        return switch (target.ty) {
            .app => {
                if (eq(name, "state")) {
                    if (!self.active) return error.NoActiveSession;
                    return .{ .ty = .string, .uses_app_lifecycle = true };
                }
                if (eq(name, "stopped")) {
                    if (!self.active) return error.NoActiveSession;
                    return .{ .ty = .bool, .uses_app_lifecycle = true, .app_state_target = .stopped };
                }
                if (eq(name, "suspended")) {
                    if (!self.active) return error.NoActiveSession;
                    return .{ .ty = .bool, .uses_app_lifecycle = true, .app_state_target = .suspended };
                }
                if (eq(name, "running")) {
                    if (!self.active) return error.NoActiveSession;
                    return .{ .ty = .bool, .uses_app_lifecycle = true, .app_state_target = .running };
                }
                if (eq(name, "children")) return .{ .ty = .app_children };
                if (eq(name, "extensionHost")) return .{ .ty = .app_extension_host };
                return error.UnknownProperty;
            },
            .app_children => {
                if (eq(name, "stopped")) {
                    if (self.active or !self.launched) return error.RequiresAppExit;
                    self.track_processes = true;
                    return .{ .ty = .bool, .uses_children = true };
                }
                return error.UnknownProperty;
            },
            .app_extension_host => {
                if (eq(name, "ready")) {
                    if (!self.active) return error.NoActiveSession;
                    return .{ .ty = .bool, .uses_extension_host = true };
                }
                return error.UnknownProperty;
            },
            .screen => {
                if (eq(name, "text")) return .{ .ty = .opt_string };
                if (eq(name, "snapshot")) return .{ .ty = .opt_string };
                if (eq(name, "highlights")) return .{ .ty = .highlights };
                if (eq(name, "visible")) return .{ .ty = .bool };
                if (eq(name, "cursor")) return .{ .ty = .cursor };
                return error.UnknownProperty;
            },
            .cursor => {
                if (eq(name, "visible")) return .{ .ty = .bool };
                if (eq(name, "style")) return .{ .ty = .opt_string };
                if (eq(name, "shape")) return .{ .ty = .opt_string };
                if (eq(name, "blinking")) return .{ .ty = .opt_bool };
                if (eq(name, "col")) return .{ .ty = .opt_int };
                if (eq(name, "row")) return .{ .ty = .opt_int };
                return error.UnknownProperty;
            },
            .file => {
                if (eq(name, "text")) return .{ .ty = .opt_string };
                if (eq(name, "exists")) return .{ .ty = .bool };
                return error.UnknownProperty;
            },
            .clipboard => {
                if (eq(name, "text")) return .{ .ty = .opt_string };
                return error.UnknownProperty;
            },
            .process => {
                if (eq(name, "running")) {
                    if (!self.active) return error.NoActiveSession;
                    self.track_processes = true;
                    return .{ .ty = .bool, .uses_process = true, .process_only_running = true };
                }
                return error.UnknownProperty;
            },
            else => error.UnknownProperty,
        };
    }

    fn checkBinary(self: *Checker, b: anytype, in_expect: bool) !ExprMeta {
        const left = try self.checkExpr(b.left.*, in_expect);
        const right = try self.checkExpr(b.right.*, in_expect);
        self.setAt(b.span);

        switch (b.op) {
            .@"and", .@"or" => {
                if (left.ty != .bool or right.ty != .bool) return error.ExpectedBooleanExpression;
                if (left.uses_app_lifecycle or right.uses_app_lifecycle or left.uses_children or right.uses_children) {
                    return error.LifecycleCheckNotAllowedInCompound;
                }
                return .{
                    .ty = .bool,
                    .uses_extension_host = left.uses_extension_host or right.uses_extension_host,
                    .uses_process = left.uses_process or right.uses_process,
                };
            },
            .eq, .ne => {
                // Special case: `app.state == "stopped" | "suspended" | "running"`
                if (left.uses_app_lifecycle or right.uses_app_lifecycle) {
                    if (b.op != .eq) return error.CannotNegateAppState;
                    const str_expr = if (left.uses_app_lifecycle) b.right.* else b.left.*;
                    const val = try self.checkStringLit(str_expr);
                    const target: ast.AppState = if (eq(val, "stopped"))
                        .stopped
                    else if (eq(val, "suspended"))
                        .suspended
                    else if (eq(val, "running"))
                        .running
                    else
                        return error.InvalidAppState;
                    return .{ .ty = .bool, .uses_app_lifecycle = true, .app_state_target = target };
                }
                // Highlights comparison (only `==` with String / opt_string)
                if (left.ty == .highlights or right.ty == .highlights) {
                    if (b.op != .eq) return error.InvalidSnapshotComparison;
                    const other = if (left.ty == .highlights) right.ty else left.ty;
                    if (!other.isStringLike()) return error.InvalidSnapshotComparison;
                    return .{ .ty = .bool };
                }
                const compat = (left.ty.isStringLike() and right.ty.isStringLike()) or
                    (left.ty.isNumericLike() and right.ty.isNumericLike()) or
                    (left.ty.isBoolLike() and right.ty.isBoolLike()) or
                    (left.ty == .null_lit and (right.ty.isStringLike() or right.ty.isNumericLike() or right.ty.isBoolLike() or right.ty == .null_lit)) or
                    (right.ty == .null_lit and (left.ty.isStringLike() or left.ty.isNumericLike() or left.ty.isBoolLike()));
                if (!compat) return error.IncompatibleComparisonTypes;
                return .{ .ty = .bool };
            },
            .lt, .le, .gt, .ge => {
                if (!left.ty.isNumericLike() or !right.ty.isNumericLike()) return error.IncompatibleComparisonTypes;
                return .{ .ty = .bool };
            },
            .contains, .not_contains => {
                if (!(left.ty.isStringLike() or left.ty == .screen)) return error.IncompatibleComparisonTypes;
                if (!right.ty.isStringLike()) return error.IncompatibleComparisonTypes;
                if (left.ty == .screen) {
                    if (literalString(b.right.*)) |s| if (s.len == 0) return error.EmptyScreenText;
                }
                return .{ .ty = .bool };
            },
            .matches, .not_matches => {
                if (!(left.ty.isStringLike() or left.ty == .screen)) return error.IncompatibleComparisonTypes;
                if (!right.ty.isStringLike()) return error.IncompatibleComparisonTypes;
                if (literalString(b.right.*)) |pat| {
                    _ = try util.matches(pat, "");
                }
                return .{ .ty = .bool };
            },
        }
    }

    fn checkCall(self: *Checker, call: ast.CallExpr, in_expect: bool) !ExprMeta {
        self.setAt(call.span);
        switch (call.callee.*) {
            .ident => |id| {
                if (eq(id.name, "screen")) return try self.checkScreenCall(call);
                if (eq(id.name, "file")) return try self.checkFileCall(call);
                if (eq(id.name, "process")) return try self.checkProcessCall(call);
                if (eq(id.name, "sh")) return try self.checkShCall(call);
                if (eq(id.name, "key")) return try self.checkKeyCall(call);
                if (eq(id.name, "env")) return try self.checkEnvCall(call);
                return error.UnknownFunction;
            },
            .member => |m| {
                const target = try self.checkExpr(m.target.*, in_expect);
                return switch (target.ty) {
                    .app => try self.checkAppMethod(m.name, call),
                    .screen => try self.checkScreenMethod(m.target.*, m.name, call),
                    .file => try self.checkFileMethod(m.target.*, m.name, call),
                    else => error.UnknownMethod,
                };
            },
            else => return error.NotCallable,
        }
    }

    fn checkNoDuplicateKw(self: *Checker, kw_args: []const ast.KwArg) !void {
        for (kw_args, 0..) |kw, i| {
            for (kw_args[0..i]) |prev| {
                if (eq(kw.name, prev.name)) {
                    self.setAt(kw.span);
                    return error.DuplicateOption;
                }
            }
        }
    }

    fn checkScreenCall(self: *Checker, call: ast.CallExpr) !ExprMeta {
        if (!self.active) return error.NoActiveSession;
        if (call.pos_args.len > 1) return error.WrongNumberOfArguments;
        var has_sel_row = false;
        if (call.pos_args.len == 1) {
            const arg = call.pos_args[0];
            if (arg != .literal or arg.literal.value != .selector) {
                self.setAt(arg.span());
                return error.ExpectedSelector;
            }
            has_sel_row = arg.literal.value.selector.row_number != null;
        }
        try self.checkNoDuplicateKw(call.kw_args);
        var has_col = false;
        var has_row = false;
        var left: ?usize = null;
        var right: ?usize = null;
        var top: ?usize = null;
        var bottom: ?usize = null;
        for (call.kw_args) |kw| {
            self.setAt(kw.span);
            if (eq(kw.name, "onRow") or eq(kw.name, "excludeRow")) {
                const t = (try self.checkExpr(kw.value, false)).ty;
                if (!t.isStringLike()) return error.InvalidArgumentType;
            } else if (eq(kw.name, "text")) {
                const s = try self.checkStringLit(kw.value);
                if (s.len == 0) return error.EmptyScreenText;
            } else if (eq(kw.name, "fg") or eq(kw.name, "bg")) {
                const s = try self.checkStringLit(kw.value);
                _ = try util.parseHexColor(s);
            } else if (eq(kw.name, "col")) {
                const n = try self.checkPositiveInt(kw.value);
                has_col = true;
                left = n;
                right = n;
            } else if (eq(kw.name, "row")) {
                const n = try self.checkPositiveInt(kw.value);
                has_row = true;
                top = n;
                bottom = n;
            } else if (eq(kw.name, "left")) {
                left = try self.checkPositiveInt(kw.value);
            } else if (eq(kw.name, "right")) {
                right = try self.checkPositiveInt(kw.value);
            } else if (eq(kw.name, "top")) {
                top = try self.checkPositiveInt(kw.value);
            } else if (eq(kw.name, "bottom")) {
                bottom = try self.checkPositiveInt(kw.value);
            } else return error.UnknownOption;
        }
        if (has_col) {
            for (call.kw_args) |kw| {
                if (eq(kw.name, "left") or eq(kw.name, "right")) return error.ConflictingBounds;
            }
        }
        if (has_row) {
            if (has_sel_row) return error.ConflictingRow;
            for (call.kw_args) |kw| {
                if (eq(kw.name, "top") or eq(kw.name, "bottom")) return error.ConflictingBounds;
            }
        }
        if (has_sel_row and (top != null or bottom != null)) return error.ConflictingRow;
        if (left != null and right != null and left.? > right.?) return error.InvalidBounds;
        if (top != null and bottom != null and top.? > bottom.?) return error.InvalidBounds;
        return .{ .ty = .screen };
    }

    fn checkFileCall(self: *Checker, call: ast.CallExpr) !ExprMeta {
        if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
        const path = try self.checkStringLit(call.pos_args[0]);
        try util.fileReference(path);
        return .{ .ty = .file };
    }

    fn checkProcessCall(self: *Checker, call: ast.CallExpr) !ExprMeta {
        if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
        const pat = try self.checkStringLit(call.pos_args[0]);
        if (pat.len == 0) return error.InvalidProcess;
        self.track_processes = true;
        return .{ .ty = .process };
    }

    fn checkShCall(self: *Checker, call: ast.CallExpr) !ExprMeta {
        if (call.pos_args.len != 1) return error.WrongNumberOfArguments;
        const t = (try self.checkExpr(call.pos_args[0], false)).ty;
        if (!t.isStringLike()) return error.InvalidArgumentType;
        try self.checkNoDuplicateKw(call.kw_args);
        for (call.kw_args) |kw| {
            if (eq(kw.name, "timeout")) {
                _ = try self.checkDuration(kw.value, false);
            } else return error.UnknownOption;
        }
        return .{ .ty = .void };
    }

    fn checkKeyCall(self: *Checker, call: ast.CallExpr) !ExprMeta {
        if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
        const name = try self.checkStringLit(call.pos_args[0]);
        _ = try util.keyBytes(self.a, name);
        return .{ .ty = .key };
    }

    fn checkEnvCall(self: *Checker, call: ast.CallExpr) !ExprMeta {
        if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
        const name = try self.checkStringLit(call.pos_args[0]);
        if (name.len == 0) return error.InvalidEnvironmentVariable;
        return .{ .ty = .opt_string };
    }

    fn checkAppMethod(self: *Checker, name: Str, call: ast.CallExpr) !ExprMeta {
        try self.checkNoDuplicateKw(call.kw_args);
        if (eq(name, "setSettings")) {
            if (self.active) return error.ActiveSession;
            if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
            const arg = call.pos_args[0];
            if (arg != .literal or arg.literal.value != .map) return error.ExpectedSettingsObject;
            _ = try util.exprToJson(self.a, arg);
            return .{ .ty = .void };
        }
        if (eq(name, "installExtension")) {
            if (self.active) return error.ActiveSession;
            if (call.pos_args.len != 1) return error.WrongNumberOfArguments;
            const spec = try self.checkStringLit(call.pos_args[0]);
            if (std.mem.endsWith(u8, spec, ".vsix")) {
                try util.pathName(spec);
            } else if (!try util.matches("^[A-Za-z0-9][A-Za-z0-9-]*\\.[A-Za-z0-9][A-Za-z0-9-]*(?:@(?:[0-9]+\\.[0-9]+\\.[0-9]+(?:-[A-Za-z0-9.-]+)?|prerelease))?$", spec)) {
                return error.InvalidExtension;
            }
            if (util.starts(spec, "devsense.composer-php-vscode")) self.needs_composer_phar = true;
            for (call.kw_args) |kw| {
                self.setAt(kw.span);
                if (eq(kw.name, "proposedApi")) {
                    _ = try self.checkBoolLit(kw.value);
                } else if (eq(kw.name, "timeout")) {
                    _ = try self.checkDuration(kw.value, false);
                } else return error.UnknownOption;
            }
            return .{ .ty = .void };
        }
        if (eq(name, "packageFixture")) {
            if (self.active) return error.ActiveSession;
            if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
            const fixture_name = try self.checkStringLit(call.pos_args[0]);
            if (!try util.matches("^[a-z0-9-]+$", fixture_name)) return error.InvalidFixture;
            return .{ .ty = .void };
        }
        if (eq(name, "launch")) {
            if (self.active) return error.ActiveSession;
            for (call.pos_args) |arg| {
                const path = try self.checkStringLit(arg);
                try util.pathName(path);
            }
            var session = false;
            var no_workspace = false;
            var shell = false;
            var has_git_pager = false;
            for (call.kw_args) |kw| {
                self.setAt(kw.span);
                if (eq(kw.name, "cols") or eq(kw.name, "rows")) {
                    _ = try self.checkU16Size(kw.value);
                } else if (eq(kw.name, "session")) {
                    session = try self.checkBoolLit(kw.value);
                } else if (eq(kw.name, "noWorkspace")) {
                    no_workspace = try self.checkBoolLit(kw.value);
                } else if (eq(kw.name, "shell")) {
                    shell = try self.checkBoolLit(kw.value);
                } else if (eq(kw.name, "gitPager")) {
                    if (kw.value == .literal and kw.value.literal.value == .null) continue;
                    const mode = try self.checkStringLit(kw.value);
                    if (!eq(mode, "diff") and !eq(mode, "show")) return error.InvalidGitPager;
                    has_git_pager = true;
                } else return error.UnknownOption;
            }
            if (has_git_pager and (shell or session or no_workspace or call.pos_args.len != 0)) {
                return error.InvalidGitPager;
            }
            self.active = true;
            self.launched = true;
            return .{ .ty = .void };
        }
        if (eq(name, "type")) {
            if (!self.active) return error.NoActiveSession;
            if (call.pos_args.len == 0 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
            for (call.pos_args) |arg| {
                const t = (try self.checkExpr(arg, false)).ty;
                if (!t.isStringLike() and t != .key) return error.InvalidArgumentType;
            }
            return .{ .ty = .void };
        }
        if (eq(name, "press")) {
            if (!self.active) return error.NoActiveSession;
            if (call.pos_args.len == 0 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
            for (call.pos_args) |arg| {
                const k = try self.checkStringLit(arg);
                _ = try util.keyBytes(self.a, k);
            }
            return .{ .ty = .void };
        }
        if (eq(name, "resize")) {
            if (!self.active) return error.NoActiveSession;
            if (call.pos_args.len == 2 and call.kw_args.len == 0) {
                _ = try self.checkU16Size(call.pos_args[0]);
                _ = try self.checkU16Size(call.pos_args[1]);
                return .{ .ty = .void };
            }
            if (call.pos_args.len == 0 and call.kw_args.len == 2) {
                var got_cols = false;
                var got_rows = false;
                for (call.kw_args) |kw| {
                    if (eq(kw.name, "cols")) {
                        _ = try self.checkU16Size(kw.value);
                        got_cols = true;
                    } else if (eq(kw.name, "rows")) {
                        _ = try self.checkU16Size(kw.value);
                        got_rows = true;
                    } else return error.UnknownOption;
                }
                if (!got_cols or !got_rows) return error.WrongNumberOfArguments;
                return .{ .ty = .void };
            }
            return error.WrongNumberOfArguments;
        }
        if (eq(name, "crash")) {
            if (!self.active) return error.NoActiveSession;
            if (call.pos_args.len != 0 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
            self.active = false;
            return .{ .ty = .void };
        }
        return error.UnknownMethod;
    }

    fn screenHasTextKw(screen_expr: ast.Expr) bool {
        if (screen_expr != .call) return false;
        for (screen_expr.call.kw_args) |kw| if (eq(kw.name, "text")) return true;
        return false;
    }

    fn checkScreenMethod(self: *Checker, target_expr: ast.Expr, name: Str, call: ast.CallExpr) !ExprMeta {
        try self.checkNoDuplicateKw(call.kw_args);
        const has_loc_text = screenHasTextKw(target_expr);
        if (eq(name, "click")) {
            if (call.pos_args.len > 1) return error.WrongNumberOfArguments;
            if (call.pos_args.len == 1) {
                if (has_loc_text) return error.DuplicateMouseTarget;
                const s = try self.checkStringLit(call.pos_args[0]);
                if (s.len == 0) return error.EmptyScreenText;
            } else if (!has_loc_text) return error.ExpectedMouseTarget;
            for (call.kw_args) |kw| {
                self.setAt(kw.span);
                if (eq(kw.name, "button")) {
                    const b = try self.checkStringLit(kw.value);
                    if (!eq(b, "left") and !eq(b, "right")) return error.InvalidButton;
                } else if (eq(kw.name, "count")) {
                    _ = try self.checkPositiveInt(kw.value);
                } else if (eq(kw.name, "timeout")) {
                    _ = try self.checkDuration(kw.value, false);
                } else return error.UnknownOption;
            }
            return .{ .ty = .void };
        }
        if (eq(name, "hover") or eq(name, "drag")) {
            if (call.pos_args.len > 1) return error.WrongNumberOfArguments;
            if (call.pos_args.len == 1) {
                if (has_loc_text) return error.DuplicateMouseTarget;
                const s = try self.checkStringLit(call.pos_args[0]);
                if (s.len == 0) return error.EmptyScreenText;
            } else if (!has_loc_text) return error.ExpectedMouseTarget;
            for (call.kw_args) |kw| {
                self.setAt(kw.span);
                if (eq(kw.name, "timeout")) {
                    _ = try self.checkDuration(kw.value, false);
                } else return error.UnknownOption;
            }
            return .{ .ty = .void };
        }
        if (eq(name, "scroll")) {
            // Forms:
            //   screen(...).scroll("target", "down"[, 3])
            //   screen(..., text="target").scroll("down"[, 3])
            //   screen(...).scroll("target", direction="down", count=3, timeout=10s)
            var got_text = has_loc_text;
            var got_dir = false;
            var got_count = false;
            var idx: usize = 0;
            if (!got_text) {
                if (idx >= call.pos_args.len) return error.ExpectedMouseTarget;
                const s = try self.checkStringLit(call.pos_args[idx]);
                if (s.len == 0) return error.EmptyScreenText;
                got_text = true;
                idx += 1;
            }
            if (idx < call.pos_args.len) {
                const dir = try self.checkStringLit(call.pos_args[idx]);
                if (!isDirection(dir)) return error.InvalidDirection;
                got_dir = true;
                idx += 1;
            }
            if (idx < call.pos_args.len) {
                _ = try self.checkPositiveInt(call.pos_args[idx]);
                got_count = true;
                idx += 1;
            }
            if (idx < call.pos_args.len) return error.WrongNumberOfArguments;
            for (call.kw_args) |kw| {
                self.setAt(kw.span);
                if (eq(kw.name, "direction")) {
                    if (got_dir) return error.DuplicateOption;
                    const dir = try self.checkStringLit(kw.value);
                    if (!isDirection(dir)) return error.InvalidDirection;
                    got_dir = true;
                } else if (eq(kw.name, "count")) {
                    if (got_count) return error.DuplicateOption;
                    _ = try self.checkPositiveInt(kw.value);
                    got_count = true;
                } else if (eq(kw.name, "timeout")) {
                    _ = try self.checkDuration(kw.value, false);
                } else return error.UnknownOption;
            }
            if (!got_dir) return error.WrongNumberOfArguments;
            return .{ .ty = .void };
        }
        if (eq(name, "count")) {
            if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
            const s = try self.checkStringLit(call.pos_args[0]);
            if (s.len == 0) return error.EmptyScreenText;
            return .{ .ty = .int };
        }
        if (eq(name, "col") or eq(name, "row")) {
            if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
            const s = try self.checkStringLit(call.pos_args[0]);
            if (s.len == 0) return error.EmptyScreenText;
            return .{ .ty = .opt_int };
        }
        return error.UnknownMethod;
    }

    fn checkFileMethod(self: *Checker, target_expr: ast.Expr, name: Str, call: ast.CallExpr) !ExprMeta {
        if (eq(name, "write")) {
            if (call.pos_args.len != 1 or call.kw_args.len != 0) return error.WrongNumberOfArguments;
            const t = (try self.checkExpr(call.pos_args[0], false)).ty;
            if (!t.isStringLike()) return error.InvalidArgumentType;
            // Writing requires a strict fixture-internal path (no `..` escape).
            if (target_expr == .call and target_expr.call.pos_args.len == 1) {
                if (literalString(target_expr.call.pos_args[0])) |p| try util.pathName(p);
            }
            return .{ .ty = .void };
        }
        return error.UnknownMethod;
    }
};

fn isDirection(s: Str) bool {
    return eq(s, "up") or eq(s, "down") or eq(s, "left") or eq(s, "right");
}

fn literalString(expr: ast.Expr) ?Str {
    return switch (expr) {
        .literal => |lit| switch (lit.value) {
            .string => |s| s,
            else => null,
        },
        else => null,
    };
}

pub fn check(a: Allocator, script: *ast.Script, at: *lexer.Location) !void {
    var c = Checker{ .a = a, .source = script.source, .at = at };
    try c.checkStmts(@constCast(script.stmts));
    if (!c.launched) return error.MissingLaunch;
    script.track_processes = c.track_processes;
    script.needs_composer_phar = c.needs_composer_phar;
}
