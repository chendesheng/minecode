// Port of `test/kv_short.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "short -k=v" {
    try cases.expectArgv(&.{"-b=123"}, .{},
        \\{"b":123,"_":[]}
    );
}

test "multi short -k=v" {
    try cases.expectArgv(&.{ "-a=whatever", "-b=robots" }, .{},
        \\{"a":"whatever","b":"robots","_":[]}
    );
}

test "short with embedded equals -k=a=b" {
    try cases.expectArgv(&.{"-k=a=b"}, .{},
        \\{"k":"a=b","_":[]}
    );
}

test "short with later equals like -ab=c" {
    try cases.expectArgv(&.{"-ab=c"}, .{},
        \\{"a":true,"b":"c","_":[]}
    );
}
