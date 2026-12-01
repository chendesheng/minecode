// Port of `test/short.js` from minimist 1.2.8.
const cases = @import("cases.zig");

test "numeric short args" {
    try cases.expectArgv(&.{"-n123"}, .{},
        \\{"n":123,"_":[]}
    );
    try cases.expectArgv(&.{ "-123", "456" }, .{},
        \\{"1":true,"2":true,"3":456,"_":[]}
    );
}

test "short" {
    try cases.expectArgv(&.{"-b"}, .{},
        \\{"b":true,"_":[]}
    );
    try cases.expectArgv(&.{ "foo", "bar", "baz" }, .{},
        \\{"_":["foo","bar","baz"]}
    );
    try cases.expectArgv(&.{"-cats"}, .{},
        \\{"c":true,"a":true,"t":true,"s":true,"_":[]}
    );
    try cases.expectArgv(&.{ "-cats", "meow" }, .{},
        \\{"c":true,"a":true,"t":true,"s":"meow","_":[]}
    );
    try cases.expectArgv(&.{ "-h", "localhost" }, .{},
        \\{"h":"localhost","_":[]}
    );
    try cases.expectArgv(&.{ "-h", "localhost", "-p", "555" }, .{},
        \\{"h":"localhost","p":555,"_":[]}
    );
}

test "mixed short bool and capture" {
    try cases.expectArgv(&.{ "-h", "localhost", "-fp", "555", "script.js" }, .{},
        \\{"f":true,"p":555,"h":"localhost","_":["script.js"]}
    );
}

test "short and long" {
    try cases.expectArgv(&.{ "-h", "localhost", "-fp", "555", "script.js" }, .{},
        \\{"f":true,"p":555,"h":"localhost","_":["script.js"]}
    );
}
