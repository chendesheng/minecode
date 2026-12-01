// Port of `test/long.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "long opts" {
    try cases.expectArgv(&.{"--bool"}, .{},
        \\{"bool":true,"_":[]}
    );
    try cases.expectArgv(&.{ "--pow", "xixxle" }, .{},
        \\{"pow":"xixxle","_":[]}
    );
    try cases.expectArgv(&.{"--pow=xixxle"}, .{},
        \\{"pow":"xixxle","_":[]}
    );
    try cases.expectArgv(&.{ "--host", "localhost", "--port", "555" }, .{},
        \\{"host":"localhost","port":555,"_":[]}
    );
    try cases.expectArgv(&.{ "--host=localhost", "--port=555" }, .{},
        \\{"host":"localhost","port":555,"_":[]}
    );
}
