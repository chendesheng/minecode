// Port of `vscode-json-languageservice/src/services/configuration.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jsonc = @import("../../../jsonc-parser/src/main.zig");
const schema_mod = @import("../jsonSchema.zig");
const draft_2019_09 = @import("schemas/draft-2019-09-flat.zig");
const draft_2020_12 = @import("schemas/draft-2020-12-flat.zig");

const draft_04_json =
    \\{
    \\  "definitions": {
    \\    "schemaArray": { "type": "array", "minItems": 1, "items": { "$ref": "#" } },
    \\    "positiveInteger": { "type": "integer", "minimum": 0 },
    \\    "positiveIntegerDefault0": { "allOf": [{ "$ref": "#/definitions/positiveInteger" }, { "default": 0 }] },
    \\    "simpleTypes": { "type": "string", "enum": ["array", "boolean", "integer", "null", "number", "object", "string"] },
    \\    "stringArray": { "type": "array", "items": { "type": "string" }, "minItems": 1, "uniqueItems": true }
    \\  },
    \\  "type": "object",
    \\  "properties": {
    \\    "id": { "type": "string", "format": "uri" },
    \\    "$schema": { "type": "string", "format": "uri" },
    \\    "title": { "type": "string" },
    \\    "description": { "type": "string" },
    \\    "default": {},
    \\    "multipleOf": { "type": "number", "minimum": 0, "exclusiveMinimum": true },
    \\    "maximum": { "type": "number" },
    \\    "exclusiveMaximum": { "type": "boolean", "default": false },
    \\    "minimum": { "type": "number" },
    \\    "exclusiveMinimum": { "type": "boolean", "default": false },
    \\    "maxLength": { "allOf": [{ "$ref": "#/definitions/positiveInteger" }] },
    \\    "minLength": { "allOf": [{ "$ref": "#/definitions/positiveIntegerDefault0" }] },
    \\    "pattern": { "type": "string", "format": "regex" },
    \\    "additionalItems": { "anyOf": [{ "type": "boolean" }, { "$ref": "#" }], "default": {} },
    \\    "items": { "anyOf": [{ "$ref": "#" }, { "$ref": "#/definitions/schemaArray" }], "default": {} },
    \\    "maxItems": { "allOf": [{ "$ref": "#/definitions/positiveInteger" }] },
    \\    "minItems": { "allOf": [{ "$ref": "#/definitions/positiveIntegerDefault0" }] },
    \\    "uniqueItems": { "type": "boolean", "default": false },
    \\    "maxProperties": { "allOf": [{ "$ref": "#/definitions/positiveInteger" }] },
    \\    "minProperties": { "allOf": [{ "$ref": "#/definitions/positiveIntegerDefault0" }] },
    \\    "required": { "allOf": [{ "$ref": "#/definitions/stringArray" }] },
    \\    "additionalProperties": { "anyOf": [{ "type": "boolean" }, { "$ref": "#" }], "default": {} },
    \\    "definitions": { "type": "object", "additionalProperties": { "$ref": "#" }, "default": {} },
    \\    "properties": { "type": "object", "additionalProperties": { "$ref": "#" }, "default": {} },
    \\    "patternProperties": { "type": "object", "additionalProperties": { "$ref": "#" }, "default": {} },
    \\    "dependencies": { "type": "object", "additionalProperties": { "anyOf": [{ "$ref": "#" }, { "$ref": "#/definitions/stringArray" }] } },
    \\    "enum": { "type": "array", "minItems": 1, "uniqueItems": true },
    \\    "type": { "anyOf": [{ "$ref": "#/definitions/simpleTypes" }, { "type": "array", "items": { "$ref": "#/definitions/simpleTypes" }, "minItems": 1, "uniqueItems": true }] },
    \\    "format": { "anyOf": [{ "type": "string", "enum": ["date-time", "uri", "email", "hostname", "ipv4", "ipv6", "regex"] }, { "type": "string" }] },
    \\    "allOf": { "allOf": [{ "$ref": "#/definitions/schemaArray" }] },
    \\    "anyOf": { "allOf": [{ "$ref": "#/definitions/schemaArray" }] },
    \\    "oneOf": { "allOf": [{ "$ref": "#/definitions/schemaArray" }] },
    \\    "not": { "allOf": [{ "$ref": "#" }] }
    \\  },
    \\  "dependencies": { "exclusiveMaximum": ["maximum"], "exclusiveMinimum": ["minimum"] },
    \\  "default": {}
    \\}
;

const draft_07_json =
    \\{
    \\  "definitions": {
    \\    "schemaArray": { "type": "array", "minItems": 1, "items": { "$ref": "#" } },
    \\    "nonNegativeInteger": { "type": "integer", "minimum": 0 },
    \\    "nonNegativeIntegerDefault0": { "allOf": [{ "$ref": "#/definitions/nonNegativeInteger" }, { "default": 0 }] },
    \\    "simpleTypes": { "enum": ["array", "boolean", "integer", "null", "number", "object", "string"] },
    \\    "stringArray": { "type": "array", "items": { "type": "string" }, "uniqueItems": true, "default": [] }
    \\  },
    \\  "type": ["object", "boolean"],
    \\  "properties": {
    \\    "$id": { "type": "string", "format": "uri-reference" },
    \\    "$schema": { "type": "string", "format": "uri" },
    \\    "$ref": { "type": "string", "format": "uri-reference" },
    \\    "$comment": { "type": "string" },
    \\    "title": { "type": "string" },
    \\    "description": { "type": "string" },
    \\    "default": true,
    \\    "readOnly": { "type": "boolean", "default": false },
    \\    "examples": { "type": "array", "items": true },
    \\    "multipleOf": { "type": "number", "exclusiveMinimum": 0 },
    \\    "maximum": { "type": "number" },
    \\    "exclusiveMaximum": { "type": "number" },
    \\    "minimum": { "type": "number" },
    \\    "exclusiveMinimum": { "type": "number" },
    \\    "maxLength": { "$ref": "#/definitions/nonNegativeInteger" },
    \\    "minLength": { "$ref": "#/definitions/nonNegativeIntegerDefault0" },
    \\    "pattern": { "type": "string", "format": "regex" },
    \\    "additionalItems": { "$ref": "#" },
    \\    "items": { "anyOf": [{ "$ref": "#" }, { "$ref": "#/definitions/schemaArray" }], "default": true },
    \\    "maxItems": { "$ref": "#/definitions/nonNegativeInteger" },
    \\    "minItems": { "$ref": "#/definitions/nonNegativeIntegerDefault0" },
    \\    "uniqueItems": { "type": "boolean", "default": false },
    \\    "contains": { "$ref": "#" },
    \\    "maxProperties": { "$ref": "#/definitions/nonNegativeInteger" },
    \\    "minProperties": { "$ref": "#/definitions/nonNegativeIntegerDefault0" },
    \\    "required": { "$ref": "#/definitions/stringArray" },
    \\    "additionalProperties": { "$ref": "#" },
    \\    "definitions": { "type": "object", "additionalProperties": { "$ref": "#" }, "default": {} },
    \\    "properties": { "type": "object", "additionalProperties": { "$ref": "#" }, "default": {} },
    \\    "patternProperties": { "type": "object", "additionalProperties": { "$ref": "#" }, "propertyNames": { "format": "regex" }, "default": {} },
    \\    "dependencies": { "type": "object", "additionalProperties": { "anyOf": [{ "$ref": "#" }, { "$ref": "#/definitions/stringArray" }] } },
    \\    "propertyNames": { "$ref": "#" },
    \\    "const": true,
    \\    "enum": { "type": "array", "items": true, "minItems": 1, "uniqueItems": true },
    \\    "type": { "anyOf": [{ "$ref": "#/definitions/simpleTypes" }, { "type": "array", "items": { "$ref": "#/definitions/simpleTypes" }, "minItems": 1, "uniqueItems": true }] },
    \\    "format": { "type": "string" },
    \\    "contentMediaType": { "type": "string" },
    \\    "contentEncoding": { "type": "string" },
    \\    "if": { "$ref": "#" },
    \\    "then": { "$ref": "#" },
    \\    "else": { "$ref": "#" },
    \\    "allOf": { "$ref": "#/definitions/schemaArray" },
    \\    "anyOf": { "$ref": "#/definitions/schemaArray" },
    \\    "oneOf": { "$ref": "#/definitions/schemaArray" },
    \\    "not": { "$ref": "#" }
    \\  },
    \\  "default": true
    \\}
;

const DescEntry = struct { key: []const u8, desc: []const u8 };

const descriptions = [_]DescEntry{
    .{ .key = "id", .desc = "A unique identifier for the schema." },
    .{ .key = "$schema", .desc = "The schema to verify this document against." },
    .{ .key = "title", .desc = "A descriptive title of the schema." },
    .{ .key = "description", .desc = "A long description of the schema. Used in hover menus and suggestions." },
    .{ .key = "default", .desc = "A default value. Used by suggestions." },
    .{ .key = "multipleOf", .desc = "A number that should cleanly divide the current value (i.e. have no remainder)." },
    .{ .key = "maximum", .desc = "The maximum numerical value, inclusive by default." },
    .{ .key = "exclusiveMaximum", .desc = "Makes the maximum property exclusive." },
    .{ .key = "minimum", .desc = "The minimum numerical value, inclusive by default." },
    .{ .key = "exclusiveMinimum", .desc = "Makes the minimum property exclusive." },
    .{ .key = "maxLength", .desc = "The maximum length of a string." },
    .{ .key = "minLength", .desc = "The minimum length of a string." },
    .{ .key = "pattern", .desc = "A regular expression to match the string against. It is not implicitly anchored." },
    .{ .key = "additionalItems", .desc = "For arrays, only when items is set as an array. If items are a schema, this schema validates items after the ones specified by the items schema. If false, additional items will cause validation to fail." },
    .{ .key = "items", .desc = "For arrays. Can either be a schema to validate every element against or an array of schemas to validate each item against in order (the first schema will validate the first element, the second schema will validate the second element, and so on." },
    .{ .key = "maxItems", .desc = "The maximum number of items that can be inside an array. Inclusive." },
    .{ .key = "minItems", .desc = "The minimum number of items that can be inside an array. Inclusive." },
    .{ .key = "uniqueItems", .desc = "If all of the items in the array must be unique. Defaults to false." },
    .{ .key = "maxProperties", .desc = "The maximum number of properties an object can have. Inclusive." },
    .{ .key = "minProperties", .desc = "The minimum number of properties an object can have. Inclusive." },
    .{ .key = "required", .desc = "An array of strings that lists the names of all properties required on this object." },
    .{ .key = "additionalProperties", .desc = "Either a schema or a boolean. If a schema, used to validate all properties not matched by 'properties', 'propertyNames', or 'patternProperties'. If false, any properties not defined by the adjacent keywords will cause this schema to fail." },
    .{ .key = "definitions", .desc = "Not used for validation. Place subschemas here that you wish to reference inline with $ref." },
    .{ .key = "properties", .desc = "A map of property names to schemas for each property." },
    .{ .key = "patternProperties", .desc = "A map of regular expressions on property names to schemas for matching properties." },
    .{ .key = "dependencies", .desc = "A map of property names to either an array of property names or a schema. An array of property names means the property named in the key depends on the properties in the array being present in the object in order to be valid. If the value is a schema, then the schema is only applied to the object if the property in the key exists on the object." },
    .{ .key = "enum", .desc = "The set of literal values that are valid." },
    .{ .key = "type", .desc = "Either a string of one of the basic schema types (number, integer, null, array, object, boolean, string) or an array of strings specifying a subset of those types." },
    .{ .key = "format", .desc = "Describes the format expected for the value. By default, not used for validation" },
    .{ .key = "allOf", .desc = "An array of schemas, all of which must match." },
    .{ .key = "anyOf", .desc = "An array of schemas, where at least one must match." },
    .{ .key = "oneOf", .desc = "An array of schemas, exactly one of which must match." },
    .{ .key = "not", .desc = "A schema which must not match." },
    .{ .key = "$id", .desc = "A unique identifier for the schema." },
    .{ .key = "$ref", .desc = "Reference a definition hosted on any location." },
    .{ .key = "$comment", .desc = "Comments from schema authors to readers or maintainers of the schema." },
    .{ .key = "readOnly", .desc = "Indicates that the value of the instance is managed exclusively by the owning authority." },
    .{ .key = "examples", .desc = "Sample JSON values associated with a particular schema, for the purpose of illustrating usage." },
    .{ .key = "contains", .desc = "An array instance is valid against \"contains\" if at least one of its elements is valid against the given schema." },
    .{ .key = "propertyNames", .desc = "If the instance is an object, this keyword validates if every property name in the instance validates against the provided schema." },
    .{ .key = "const", .desc = "An instance validates successfully against this keyword if its value is equal to the value of the keyword." },
    .{ .key = "contentMediaType", .desc = "Describes the media type of a string property." },
    .{ .key = "contentEncoding", .desc = "Describes the content encoding of a string property." },
    .{ .key = "if", .desc = "The validation outcome of the \"if\" subschema controls which of the \"then\" or \"else\" keywords are evaluated." },
    .{ .key = "then", .desc = "The \"then\" subschema is used for validation when the \"if\" subschema succeeds." },
    .{ .key = "else", .desc = "The \"else\" subschema is used for validation when the \"if\" subschema fails." },
};

fn findDescription(prop_name: []const u8) ?[]const u8 {
    for (descriptions) |entry| {
        if (std.mem.eql(u8, entry.key, prop_name)) return entry.desc;
    }
    return null;
}

pub const MetaSchemaEntry = struct {
    uri: []const u8,
    schema: *schema_mod.SchemaObject,
};

pub fn buildBuiltInMetaSchemas(arena: Allocator) ![]MetaSchemaEntry {
    return buildBuiltInMetaSchemasWithScratch(arena, arena);
}

pub fn buildBuiltInMetaSchemasWithScratch(arena: Allocator, scratch: Allocator) ![]MetaSchemaEntry {
    const raw = [_]struct { uri: []const u8, json: []const u8 }{
        .{ .uri = "https://json-schema.org/draft-04/schema", .json = draft_04_json },
        .{ .uri = "https://json-schema.org/draft-07/schema", .json = draft_07_json },
        .{ .uri = "https://json-schema.org/draft/2020-12/schema", .json = draft_2020_12.schema_json },
        .{ .uri = "https://json-schema.org/draft/2019-09/schema", .json = draft_2019_09.schema_json },
    };

    var out = try arena.alloc(MetaSchemaEntry, raw.len);
    for (raw, 0..) |entry, i| {
        const sv = (try schema_mod.SchemaValue.parseJson(arena, scratch, entry.json, null, .{})).?;
        const obj = sv.object;
        // Inject upstream descriptions into schema.properties[prop]
        if (obj.getObject("properties")) |props| {
            var it = props.props.iterator();
            while (it.next()) |prop_entry| {
                if (findDescription(prop_entry.key_ptr.*)) |desc| {
                    var prop_obj: *schema_mod.SchemaObject = undefined;
                    if (prop_entry.value_ptr.* == .bool) {
                        prop_obj = try schema_mod.SchemaObject.create(arena);
                        prop_entry.value_ptr.* = .{ .object = prop_obj };
                    } else if (prop_entry.value_ptr.* == .object) {
                        prop_obj = prop_entry.value_ptr.object;
                    } else {
                        continue;
                    }
                    try prop_obj.props.put(arena, "description", .{ .string = desc });
                }
            }
        }
        out[i] = .{ .uri = entry.uri, .schema = obj };
    }
    return out;
}
