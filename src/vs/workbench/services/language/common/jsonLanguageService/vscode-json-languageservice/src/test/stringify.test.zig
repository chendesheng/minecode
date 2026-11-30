// Port of `vscode-json-languageservice/src/test/stringify.test.ts`.

const std = @import("std");
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const schema_mod = @import("../jsonSchema.zig");
const json_util = @import("../utils/json.zig");

test "json-languageservice stringify: stringifyObject" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = (try jsonc.parse(a, "{\"a\":1,\"b\":[true,{\"c\":\"hi\"}],\"emptyObj\":{},\"emptyArr\":[]}", null, .{})).?;
    const sv = try schema_mod.SchemaValue.fromJsonValue(a, parsed);

    const out = try json_util.stringifyObject(allocator, sv, "", .{ .stringifyFn = json_util.defaultLiteralStringifier });
    defer allocator.free(out);
    try std.testing.expectEqualStrings(
        "{\n\t\"a\": 1,\n\t\"b\": [\n\t\ttrue,\n\t\t{\n\t\t\t\"c\": \"hi\"\n\t\t}\n\t],\n\t\"emptyObj\": {},\n\t\"emptyArr\": []\n}",
        out,
    );
}
