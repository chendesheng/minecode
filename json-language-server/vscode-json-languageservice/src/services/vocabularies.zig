// Port of `vscode-json-languageservice/src/services/vocabularies.ts`.

const std = @import("std");
const types = @import("../jsonLanguageTypes.zig");
const SchemaDraft = types.SchemaDraft;
const Vocabularies = types.Vocabularies;

const CORE_201909 = "https://json-schema.org/draft/2019-09/vocab/core";
const CORE_202012 = "https://json-schema.org/draft/2020-12/vocab/core";

const VocabEntry = struct {
    uri: []const u8,
    keywords: []const []const u8,
};

const core_201909_keywords = [_][]const u8{
    "$id", "$schema", "$ref", "$anchor", "$recursiveRef", "$recursiveAnchor", "$defs", "$comment", "$vocabulary",
};
const core_202012_keywords = [_][]const u8{
    "$id", "$schema", "$ref", "$anchor", "$dynamicRef", "$dynamicAnchor", "$defs", "$comment", "$vocabulary",
};

const vocabulary_keywords = [_]VocabEntry{
    .{ .uri = CORE_201909, .keywords = &core_201909_keywords },
    .{
        .uri = "https://json-schema.org/draft/2019-09/vocab/applicator",
        .keywords = &.{
            "prefixItems", "items",             "contains",         "additionalProperties",
            "properties",  "patternProperties", "dependentSchemas", "propertyNames",
            "if",          "then",              "else",             "allOf",
            "anyOf",       "oneOf",             "not",
        },
    },
    .{
        .uri = "https://json-schema.org/draft/2019-09/vocab/validation",
        .keywords = &.{
            "type",     "enum",              "const",       "multipleOf",  "maximum",       "exclusiveMaximum",
            "minimum",  "exclusiveMinimum",  "maxLength",   "minLength",   "pattern",       "maxItems",
            "minItems", "uniqueItems",       "maxContains", "minContains", "maxProperties", "minProperties",
            "required", "dependentRequired",
        },
    },
    .{
        .uri = "https://json-schema.org/draft/2019-09/vocab/meta-data",
        .keywords = &.{ "title", "description", "default", "deprecated", "readOnly", "writeOnly", "examples" },
    },
    .{
        .uri = "https://json-schema.org/draft/2019-09/vocab/format",
        .keywords = &.{"format"},
    },
    .{
        .uri = "https://json-schema.org/draft/2019-09/vocab/content",
        .keywords = &.{ "contentEncoding", "contentMediaType", "contentSchema" },
    },
    .{ .uri = CORE_202012, .keywords = &core_202012_keywords },
    .{
        .uri = "https://json-schema.org/draft/2020-12/vocab/applicator",
        .keywords = &.{
            "prefixItems", "items",             "contains",         "additionalProperties",
            "properties",  "patternProperties", "dependentSchemas", "propertyNames",
            "if",          "then",              "else",             "allOf",
            "anyOf",       "oneOf",             "not",
        },
    },
    .{
        .uri = "https://json-schema.org/draft/2020-12/vocab/unevaluated",
        .keywords = &.{ "unevaluatedItems", "unevaluatedProperties" },
    },
    .{
        .uri = "https://json-schema.org/draft/2020-12/vocab/validation",
        .keywords = &.{
            "type",     "enum",              "const",       "multipleOf",  "maximum",       "exclusiveMaximum",
            "minimum",  "exclusiveMinimum",  "maxLength",   "minLength",   "pattern",       "maxItems",
            "minItems", "uniqueItems",       "maxContains", "minContains", "maxProperties", "minProperties",
            "required", "dependentRequired",
        },
    },
    .{
        .uri = "https://json-schema.org/draft/2020-12/vocab/meta-data",
        .keywords = &.{ "title", "description", "default", "deprecated", "readOnly", "writeOnly", "examples" },
    },
    .{
        .uri = "https://json-schema.org/draft/2020-12/vocab/format-annotation",
        .keywords = &.{"format"},
    },
    .{
        .uri = "https://json-schema.org/draft/2020-12/vocab/format-assertion",
        .keywords = &.{"format"},
    },
    .{
        .uri = "https://json-schema.org/draft/2020-12/vocab/content",
        .keywords = &.{ "contentEncoding", "contentMediaType", "contentSchema" },
    },
};

fn containsKeyword(list: []const []const u8, keyword: []const u8) bool {
    for (list) |k| {
        if (std.mem.eql(u8, k, keyword)) return true;
    }
    return false;
}

pub fn isKeywordEnabled(keyword: []const u8, active_vocabularies: ?*const Vocabularies) bool {
    const vocabs = active_vocabularies orelse return true;
    for (vocabulary_keywords) |entry| {
        if (containsKeyword(entry.keywords, keyword) and vocabs.contains(entry.uri)) {
            return true;
        }
    }
    if (containsKeyword(&core_201909_keywords, keyword) or containsKeyword(&core_202012_keywords, keyword)) {
        return true;
    }
    return false;
}

pub fn isFormatAssertionEnabled(active_vocabularies: ?*const Vocabularies, schema_draft: ?SchemaDraft) bool {
    if (active_vocabularies) |vocabs| {
        if (vocabs.count() > 0) {
            if (vocabs.contains("https://json-schema.org/draft/2020-12/vocab/format-assertion")) {
                return true;
            }
            if (vocabs.get("https://json-schema.org/draft/2019-09/vocab/format")) |req| {
                return req;
            }
            if (vocabs.contains("https://json-schema.org/draft/2020-12/vocab/format-annotation")) {
                return false;
            }
            return false;
        }
    }
    if (schema_draft) |draft| {
        if (@backingInt(draft) >= @backingInt(SchemaDraft.v2019_09)) {
            return false;
        }
    }
    return true;
}
