//! AST and core types for the Minecode E2E DSL.
const std = @import("std");

pub const Str = []const u8;
pub const last = std.math.maxInt(usize);

pub const Span = struct {
    line: usize = 0,
    col: usize = 0,
    start: usize = 0,
    end: usize = 0,
};

pub const Selector = struct {
    /// Built-in `data-testid` value; null means the whole screen.
    test_id: ?Str = null,
    /// 1-based row number within the region, or `last`.
    row_number: ?usize = null,
};

pub const Locator = struct {
    /// Built-in `data-testid` value; null means the whole screen.
    test_id: ?Str = null,
    row_number: ?usize = null,
    left: usize = 1,
    top: usize = 1,
    right: usize = last,
    bottom: usize = last,
    on_row: ?Str = null,
    exclude_row: ?Str = null,
    fg: ?u32 = null,
    bg: ?u32 = null,
    text: ?Str = null,
};

pub const MapEntry = struct {
    span: Span,
    key: Str,
    value: Expr,
};

pub const Literal = union(enum) {
    string: Str,
    int: i64,
    float: f64,
    duration_ms: u64,
    bool: bool,
    null,
    selector: Selector,
    list: []const Expr,
    map: []const MapEntry,
};

pub const KwArg = struct {
    span: Span,
    name: Str,
    value: Expr,
};

pub const CallExpr = struct {
    span: Span,
    callee: *const Expr,
    pos_args: []const Expr,
    kw_args: []const KwArg,
};

pub const UnaryOp = enum {
    not,
};

pub const BinaryOp = enum {
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    contains,
    not_contains,
    matches,
    not_matches,
    @"and",
    @"or",
};

pub const Expr = union(enum) {
    literal: struct { span: Span, value: Literal },
    ident: struct { span: Span, name: Str },
    member: struct { span: Span, target: *const Expr, name: Str },
    call: CallExpr,
    unary: struct { span: Span, op: UnaryOp, operand: *const Expr },
    binary: struct { span: Span, op: BinaryOp, left: *const Expr, right: *const Expr },

    pub fn span(self: Expr) Span {
        return switch (self) {
            .literal => |v| v.span,
            .ident => |v| v.span,
            .member => |v| v.span,
            .call => |v| v.span,
            .unary => |v| v.span,
            .binary => |v| v.span,
        };
    }
};

pub const ExpectStmt = struct {
    span: Span,
    is_block: bool = false,
    opts: []const KwArg = &.{},
    timeout_ms: ?u64 = null,
    hold_ms: ?u64 = null,
    exprs: []const Expr,
    /// True when this is a standalone `app.stopped` / `app.state == "stopped"` wait.
    app_wait_state: ?AppState = null,
    /// True when this is a standalone `app.children.stopped` wait.
    children_stopped: bool = false,
    /// True when this references `app.extensionHost.ready`.
    extension_host_ready: bool = false,
    /// Set for standalone `process(...).running` / `not process(...).running` checks.
    process_only: ?struct { negated: bool } = null,
};

pub const AppState = enum {
    stopped,
    suspended,
    running,
};

pub const FsWatchStmt = struct {
    span: Span,
    dir: Expr,
    log: Expr,
    body: []const Stmt,
};

pub const Stmt = union(enum) {
    call: CallExpr,
    expect: ExpectStmt,
    fswatch: FsWatchStmt,

    pub fn span(self: Stmt) Span {
        return switch (self) {
            .call => |c| c.span,
            .expect => |e| e.span,
            .fswatch => |f| f.span,
        };
    }
};

pub const Script = struct {
    source: Str,
    stmts: []const Stmt,
    track_processes: bool = false,
    needs_composer_phar: bool = false,
};

pub fn lineSlice(source: Str, line_number: usize) Str {
    if (line_number == 0) return "";
    var it = std.mem.splitScalar(u8, source, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        n += 1;
        if (n == line_number) return std.mem.trim(u8, line, " \t\r");
    }
    return "";
}
