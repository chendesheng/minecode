// Port of `vscode-json-languageservice/src/utils/objects.ts`.

const std = @import("std");
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const schema = @import("../jsonSchema.zig");

pub fn equalsJson(one: jsonc.JsonValue, other: jsonc.JsonValue) bool {
    return one.eql(other);
}

pub fn equalsSchema(one: schema.SchemaValue, other: schema.SchemaValue) bool {
    return one.eql(other);
}

pub fn equalsSchemaAndJson(one: schema.SchemaValue, other: jsonc.JsonValue) bool {
    return one.eqlJsonValue(other);
}
