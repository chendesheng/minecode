// Port of the formatting-related configuration declarations in
// src/vs/workbench/contrib/files/browser/files.contribution.ts. Save participant
// behavior belongs to the text-file service, not the schema registry.
const registry = @import("../../../../platform/configuration/common/configurationRegistry.zig");

pub const properties = [_]registry.PropertySchema{
    .{ .key = "files.eol", .value_type = "string", .enum_values = &.{ "\n", "\r\n", "auto" }, .default = .{ .string = "auto" }, .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "files.insertFinalNewline", .value_type = "boolean", .default = .{ .bool = false }, .scope = .LANGUAGE_OVERRIDABLE },
};
