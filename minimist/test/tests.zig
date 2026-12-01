//! Aggregator for the minimist 1.2.8 port tests.
//!
//! Every upstream `test/*.js` basename has a matching `.test.zig` sibling;
//! `test/conformance.test.zig` replays the shared vectors in
//! `test/reference/cases.json`.

test {
    _ = @import("all_bool.test.zig");
    _ = @import("bool.test.zig");
    _ = @import("dash.test.zig");
    _ = @import("default_bool.test.zig");
    _ = @import("dotted.test.zig");
    _ = @import("kv_short.test.zig");
    _ = @import("long.test.zig");
    _ = @import("num.test.zig");
    _ = @import("parse.test.zig");
    _ = @import("parse_modified.test.zig");
    _ = @import("proto.test.zig");
    _ = @import("short.test.zig");
    _ = @import("stop_early.test.zig");
    _ = @import("unknown.test.zig");
    _ = @import("whitespace.test.zig");
    _ = @import("parser.test.zig");
    _ = @import("result.test.zig");
    _ = @import("conformance.test.zig");
}
