// Built-in `vscode://schemas/tasks` association for the workspace and user
// task files, corresponding to the schema contribution in upstream's
// `extensions/configuration-editing/package.json`.
const std = @import("std");
const json_language = @import("../../../services/language/common/jsonLanguageClient.zig");

pub const schema_json =
    \\{
    \\  "$schema": "http://json-schema.org/draft-07/schema#",
    \\  "title": "Task Configuration",
    \\  "type": "object",
    \\  "properties": {
    \\    "version": { "type": "string", "enum": ["2.0.0"] },
    \\    "tasks": { "type": "array", "items": { "$ref": "#/definitions/task" } },
    \\    "inputs": { "type": "array", "items": { "$ref": "#/definitions/input" } }
    \\  },
    \\  "definitions": {
    \\    "task": {
    \\      "type": "object",
    \\      "required": ["label"],
    \\      "properties": {
    \\        "label": { "type": "string" },
    \\        "type": { "type": "string", "enum": ["shell", "process"] },
    \\        "command": { "type": "string" },
    \\        "args": {
    \\          "type": "array",
    \\          "items": {
    \\            "anyOf": [
    \\              { "type": "string" },
    \\              { "type": "object" }
    \\            ]
    \\          }
    \\        },
    \\        "options": {
    \\          "type": "object",
    \\          "properties": {
    \\            "cwd": { "type": "string" },
    \\            "env": { "type": "object", "additionalProperties": { "type": ["string", "null"] } },
    \\            "shell": { "type": "object" }
    \\          }
    \\        },
    \\        "group": {
    \\          "anyOf": [
    \\            { "type": "string", "enum": ["build", "test", "none"] },
    \\            {
    \\              "type": "object",
    \\              "required": ["kind"],
    \\              "properties": {
    \\                "kind": { "type": "string", "enum": ["build", "test"] },
    \\                "isDefault": { "type": "boolean" }
    \\              }
    \\            }
    \\          ]
    \\        },
    \\        "dependsOn": {
    \\          "anyOf": [
    \\            { "type": "string" },
    \\            {
    \\              "type": "array",
    \\              "items": {
    \\                "anyOf": [
    \\                  { "type": "string" },
    \\                  {
    \\                    "type": "object",
    \\                    "required": ["task"],
    \\                    "properties": { "task": { "type": "string" } }
    \\                  }
    \\                ]
    \\              }
    \\            }
    \\          ]
    \\        },
    \\        "dependsOrder": { "type": "string", "enum": ["parallel", "sequence"] },
    \\        "problemMatcher": {
    \\          "anyOf": [
    \\            { "type": "string" },
    \\            { "type": "array" },
    \\            { "type": "object" }
    \\          ]
    \\        },
    \\        "isBackground": { "type": "boolean" },
    \\        "detail": { "type": "string" },
    \\        "hide": { "type": "boolean" },
    \\        "icon": { "type": "object" },
    \\        "presentation": {
    \\          "type": "object",
    \\          "properties": {
    \\            "reveal": { "type": "string", "enum": ["always", "silent", "never"] },
    \\            "focus": { "type": "boolean" },
    \\            "echo": { "type": "boolean" },
    \\            "panel": { "type": "string", "enum": ["shared", "dedicated", "new"] },
    \\            "showReuseMessage": { "type": "boolean" },
    \\            "clear": { "type": "boolean" },
    \\            "close": { "type": "boolean" },
    \\            "group": { "type": "string" }
    \\          }
    \\        },
    \\        "runOptions": {
    \\          "type": "object",
    \\          "properties": {
    \\            "reevaluateOnRerun": { "type": "boolean" },
    \\            "runOn": { "type": "string", "enum": ["default", "folderOpen"] },
    \\            "instanceLimit": { "type": "integer", "minimum": 1 },
    \\            "instancePolicy": { "type": "string", "enum": ["terminate", "silent", "prompt"] }
    \\          }
    \\        },
    \\        "osx": { "type": "object" },
    \\        "windows": { "type": "object" },
    \\        "linux": { "type": "object" }
    \\      }
    \\    },
    \\    "input": {
    \\      "type": "object",
    \\      "required": ["id", "type"],
    \\      "properties": {
    \\        "id": { "type": "string" },
    \\        "type": { "type": "string", "enum": ["promptString", "pickString", "command"] },
    \\        "description": { "type": "string" },
    \\        "default": { "type": "string" },
    \\        "password": { "type": "boolean" },
    \\        "options": { "type": "array" },
    \\        "command": { "type": "string" },
    \\        "args": { "type": "object" }
    \\      }
    \\    }
    \\  }
    \\}
;

pub fn setting(a: std.mem.Allocator) !json_language.JsonSchemaSetting {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, schema_json, .{});
    return .{
        .url = null,
        .file_match = &.{ "**/.minecode/tasks.json", "**/User/tasks.json" },
        .schema = try json_language.jsonValueFromStdJson(a, parsed),
    };
}
