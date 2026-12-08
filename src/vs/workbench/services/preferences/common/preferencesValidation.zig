// Port of `src/vs/workbench/services/preferences/common/preferencesValidation.ts`.
//
// The validator contract is upstream's: `createValidator` returns a validator
// whose `validate` returns an error message (or null when valid), and
// `getInvalidTypeError` explains a value that cannot be rendered by the
// settings UI. Terminal adaptations:
// - values are `std.json.Value` rather than JavaScript values;
// - messages are allocated in a caller-provided arena instead of using nls;
// - string lengths count UTF-8 bytes (the editor's native offsets);
// - JSON-Schema regexes use Oniguruma through `support/regexp.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const regexp = @import("../../../../../support/regexp.zig");

pub const Schema = struct {
    value_type: ?[]const u8 = null,
    value_types: ?[]const []const u8 = null,
    enum_values: ?[]const std.json.Value = null,
    any_of: ?json.Value = null,
    items: ?json.Value = null,
    minimum: ?f64 = null,
    maximum: ?f64 = null,
    exclusive_minimum: ?f64 = null,
    exclusive_maximum: ?f64 = null,
    multiple_of: ?f64 = null,
    min_length: ?usize = null,
    max_length: ?usize = null,
    pattern: ?[]const u8 = null,
    pattern_error_message: ?[]const u8 = null,
    min_items: ?usize = null,
    max_items: ?usize = null,
    unique_items: bool = false,
    error_message: ?[]const u8 = null,

    fn typeList(self: *const Schema, scratch: *[2][]const u8) []const []const u8 {
        if (self.value_types) |types| return types;
        if (self.value_type) |value_type| {
            scratch[0] = value_type;
            return scratch[0..1];
        }
        return &.{};
    }

    fn canBeType(self: *const Schema, wanted: []const u8) bool {
        var scratch: [2][]const u8 = undefined;
        for (self.typeList(&scratch)) |ty| {
            if (std.mem.eql(u8, ty, wanted)) return true;
        }
        return false;
    }

    fn isNullable(self: *const Schema) bool {
        return self.canBeType("null");
    }

    fn isNumeric(self: *const Schema) bool {
        var scratch: [2][]const u8 = undefined;
        const types = self.typeList(&scratch);
        return (self.canBeType("number") or self.canBeType("integer")) and
            (types.len == 1 or (types.len == 2 and self.isNullable()));
    }
};

pub const Validator = struct {
    schema: Schema,

    pub fn validate(self: *const Validator, arena: Allocator, value: json.Value) !?[]u8 {
        if (self.schema.enum_values == null and self.schema.any_of == null and self.schema.isNullable() and isNullOrEmpty(value)) return null;

        var errors: std.ArrayList(u8) = .empty;

        var type_scratch: [2][]const u8 = undefined;
        const types = self.schema.typeList(&type_scratch);
        const multiple_types = types.len > 1;
        if (multiple_types) {
            if (try getInvalidTypeError(arena, value, types)) |message| try appendMessage(arena, &errors, message);
        }
        if (!multiple_types and self.schema.canBeType("boolean") and value != .bool) {
            try appendMessage(arena, &errors, "Incorrect type. Expected \"boolean\".");
        }

        if ((self.schema.isNumeric() or (multiple_types and (self.schema.canBeType("number") or self.schema.canBeType("integer")) and numericValue(value) != null)) and
            !(value == .null and self.schema.isNullable()))
        {
            if (numericValue(value)) |number| {
                try self.appendNumericErrors(arena, &errors, number);
            } else {
                try appendMessage(arena, &errors, "Value must be a number.");
            }
        }

        if (self.schema.canBeType("string") and (!multiple_types or value == .string)) {
            if (value != .string) {
                try appendMessage(arena, &errors, "Incorrect type. Expected \"string\".");
            } else {
                try self.appendStringErrors(arena, &errors, value.string);
            }
        }

        if (value == .array) {
            try self.appendArrayErrors(arena, &errors, value.array);
            if (self.schema.items) |items| {
                for (value.array.items) |item| {
                    if (!matchesSchema(items, item)) {
                        try appendMessage(arena, &errors, "Array contains a value that does not match the item schema.");
                        break;
                    }
                }
            }
        }
        if (self.schema.any_of) |alternatives| {
            if (!matchesAnyOf(alternatives, value)) try appendMessage(arena, &errors, "Value does not match any of the allowed types or schemas.");
        }

        if (self.schema.enum_values) |values| {
            const found = for (values) |option| {
                if (configuration.jsonValuesEqual(option, value)) break true;
            } else false;
            if (!found) {
                var list: std.ArrayList(u8) = .empty;
                for (values, 0..) |option, index| {
                    if (index > 0) try list.appendSlice(arena, ", ");
                    try list.appendSlice(arena, try json.Stringify.valueAlloc(arena, option, .{}));
                }
                try appendFmt(arena, &errors, "Value is not accepted. Valid values: {s}.", .{list.items});
            }
        }

        if (errors.items.len > 0) {
            if (self.schema.error_message) |prefix| {
                return try std.fmt.allocPrint(arena, "{s} {s}", .{ prefix, errors.items });
            }
            return try arena.dupe(u8, errors.items);
        }
        return null;
    }

    fn appendNumericErrors(self: *const Validator, arena: Allocator, errors: *std.ArrayList(u8), number: f64) !void {
        if (self.schema.exclusive_maximum) |maximum| {
            if (number >= maximum) try appendFmt(arena, errors, "Value must be strictly less than {d}.", .{maximum});
        } else if (self.schema.maximum) |maximum| {
            if (number > maximum) try appendFmt(arena, errors, "Value must be less than or equal to {d}.", .{maximum});
        }
        if (self.schema.exclusive_minimum) |minimum| {
            if (number <= minimum) try appendFmt(arena, errors, "Value must be strictly greater than {d}.", .{minimum});
        } else if (self.schema.minimum) |minimum| {
            if (number < minimum) try appendFmt(arena, errors, "Value must be greater than or equal to {d}.", .{minimum});
        }
        if (self.schema.multiple_of) |multiple| {
            if (multiple != 0 and @mod(number, multiple) != 0) {
                try appendFmt(arena, errors, "Value must be a multiple of {d}.", .{multiple});
            }
        }
        if (self.schema.canBeType("integer") and !self.schema.canBeType("number") and @floor(number) != number) {
            try appendMessage(arena, errors, "Value must be an integer.");
        }
    }

    fn appendStringErrors(self: *const Validator, arena: Allocator, errors: *std.ArrayList(u8), text: []const u8) !void {
        if (self.schema.max_length) |maximum| {
            if (text.len > maximum) try appendFmt(arena, errors, "Value must be {d} or fewer characters long.", .{maximum});
        }
        if (self.schema.min_length) |minimum| {
            if (text.len < minimum) try appendFmt(arena, errors, "Value must be {d} or more characters long.", .{minimum});
        }
        if (self.schema.pattern) |pattern| {
            var compiled = regexp.RegExp.init(pattern, .{}) catch null;
            if (compiled) |*expression| {
                defer expression.deinit();
                if (!expression.isMatch(text)) {
                    if (self.schema.pattern_error_message) |message| {
                        try appendMessage(arena, errors, message);
                    } else {
                        try appendFmt(arena, errors, "Value must match regex `{s}`.", .{pattern});
                    }
                }
            }
        }
    }

    fn appendArrayErrors(self: *const Validator, arena: Allocator, errors: *std.ArrayList(u8), array: json.Array) !void {
        if (self.schema.min_items) |minimum| {
            if (array.items.len < minimum) try appendFmt(arena, errors, "Array must have at least {d} items", .{minimum});
        }
        if (self.schema.max_items) |maximum| {
            if (array.items.len > maximum) try appendFmt(arena, errors, "Array must have at most {d} items", .{maximum});
        }
        if (self.schema.unique_items) {
            for (array.items, 0..) |item, index| {
                for (array.items[0..index]) |previous| {
                    if (jsonValueEquals(item, previous)) {
                        try appendMessage(arena, errors, "Array has duplicate items");
                        return;
                    }
                }
            }
        }
    }
};

pub fn createValidator(schema: Schema) Validator {
    return .{ .schema = schema };
}

/// Returns an error string if the value is invalid and cannot be displayed by
/// the settings editor for any of the given JSON-schema types.
pub fn getInvalidTypeError(arena: Allocator, value: json.Value, types: []const []const u8) !?[]u8 {
    for (types) |ty| {
        if (valueValidatesAsType(value, ty)) return null;
    }
    var rendered: std.ArrayList(u8) = .empty;
    if (types.len == 1) {
        try rendered.appendSlice(arena, try std.fmt.allocPrint(arena, "\"{s}\"", .{types[0]}));
    } else {
        try rendered.append(arena, '[');
        for (types, 0..) |ty, index| {
            if (index > 0) try rendered.append(arena, ',');
            try rendered.appendSlice(arena, try std.fmt.allocPrint(arena, "\"{s}\"", .{ty}));
        }
        try rendered.append(arena, ']');
    }
    return try std.fmt.allocPrint(arena, "Setting has an invalid type, expected {s}. Fix in JSON.", .{rendered.items});
}

fn appendMessage(list_allocator: std.mem.Allocator, errors: *std.ArrayList(u8), message: []const u8) !void {
    if (errors.items.len > 0) try errors.append(list_allocator, ' ');
    try errors.appendSlice(list_allocator, message);
}

fn appendFmt(arena: Allocator, errors: *std.ArrayList(u8), comptime format: []const u8, args: anytype) !void {
    try appendMessage(arena, errors, try std.fmt.allocPrint(arena, format, args));
}

fn jsonValueEquals(a: json.Value, b: json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .string => |text| std.mem.eql(u8, text, b.string),
        .integer => |number| number == b.integer,
        .float => |number| number == b.float,
        .bool => |inner| inner == b.bool,
        .null => true,
        else => false,
    };
}

fn valueValidatesAsType(value: json.Value, ty: []const u8) bool {
    if (std.mem.eql(u8, ty, "boolean")) return value == .bool;
    if (std.mem.eql(u8, ty, "object")) return value == .object;
    if (std.mem.eql(u8, ty, "null")) return value == .null;
    if (std.mem.eql(u8, ty, "array")) return value == .array;
    if (std.mem.eql(u8, ty, "string")) return value == .string;
    if (std.mem.eql(u8, ty, "number") or std.mem.eql(u8, ty, "integer")) {
        return value == .integer or value == .float or value == .number_string;
    }
    return false;
}

fn matchesAnyOf(alternatives: json.Value, value: json.Value) bool {
    if (alternatives != .array) return true;
    for (alternatives.array.items) |alternative| {
        if (matchesSchema(alternative, value)) return true;
    }
    return false;
}

fn matchesSchema(schema: json.Value, value: json.Value) bool {
    if (schema == .bool) return schema.bool;
    if (schema != .object) return true;
    const fields = schema.object;
    if (fields.get("type")) |types| {
        const valid = switch (types) {
            .string => |ty| valueValidatesAsType(value, ty),
            .array => |array| for (array.items) |ty| {
                if (ty == .string and valueValidatesAsType(value, ty.string)) break true;
            } else false,
            else => true,
        };
        if (!valid) return false;
    }
    if (fields.get("enum")) |values| {
        if (values == .array) {
            const found = for (values.array.items) |candidate| {
                if (configuration.jsonValuesEqual(candidate, value)) break true;
            } else false;
            if (!found) return false;
        }
    }
    if (fields.get("anyOf")) |alternatives| if (!matchesAnyOf(alternatives, value)) return false;
    if (value == .object) {
        const properties = fields.get("properties");
        var it = value.object.iterator();
        while (it.next()) |entry| {
            if (properties != null and properties.? == .object) {
                if (properties.?.object.get(entry.key_ptr.*)) |property| {
                    if (!matchesSchema(property, entry.value_ptr.*)) return false;
                    continue;
                }
            }
            if (fields.get("additionalProperties")) |additional| {
                if (!matchesSchema(additional, entry.value_ptr.*)) return false;
            }
        }
    }
    return true;
}

fn isNullOrEmpty(value: json.Value) bool {
    return switch (value) {
        .null => true,
        .string => |text| text.len == 0,
        else => false,
    };
}

fn numericValue(value: json.Value) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

test "preferencesValidation: numeric ranges, integer and multipleOf" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const validator = createValidator(.{ .value_type = "number", .minimum = 0, .maximum = 10, .multiple_of = 2 });
    try std.testing.expect((try validator.validate(arena.allocator(), .{ .integer = 4 })) == null);
    try std.testing.expectEqualStrings("Value must be less than or equal to 10.", (try validator.validate(arena.allocator(), .{ .integer = 12 })).?);
    try std.testing.expectEqualStrings("Value must be greater than or equal to 0.", (try validator.validate(arena.allocator(), .{ .integer = -2 })).?);
    try std.testing.expectEqualStrings("Value must be a multiple of 2.", (try validator.validate(arena.allocator(), .{ .integer = 3 })).?);
    try std.testing.expectEqualStrings("Value must be a number.", (try validator.validate(arena.allocator(), .{ .string = "x" })).?);

    const integer = createValidator(.{ .value_type = "integer" });
    try std.testing.expectEqualStrings("Value must be an integer.", (try integer.validate(arena.allocator(), .{ .float = 1.5 })).?);
}

test "preferencesValidation: string length, enum and pattern" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const lengths = createValidator(.{ .value_type = "string", .min_length = 2, .max_length = 5, .pattern = "^[a-z]+$" });
    try std.testing.expect((try lengths.validate(arena.allocator(), .{ .string = "alpha" })) == null);
    try std.testing.expectEqualStrings("Value must be 5 or fewer characters long.", (try lengths.validate(arena.allocator(), .{ .string = "alphabet" })).?);
    try std.testing.expectEqualStrings("Value must be 2 or more characters long.", (try lengths.validate(arena.allocator(), .{ .string = "a" })).?);
    try std.testing.expectEqualStrings("Value must match regex `^[a-z]+$`.", (try lengths.validate(arena.allocator(), .{ .string = "A1" })).?);

    const enumerated = createValidator(.{ .value_type = "string", .enum_values = &.{ .{ .string = "alpha" }, .{ .string = "beta" } } });
    try std.testing.expectEqualStrings("Value is not accepted. Valid values: \"alpha\", \"beta\".", (try enumerated.validate(arena.allocator(), .{ .string = "gamma" })).?);
}

test "preferencesValidation: nullable, boolean, array uniqueness and type errors" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const nullable = createValidator(.{ .value_types = &.{ "string", "null" } });
    try std.testing.expect((try nullable.validate(arena.allocator(), .null)) == null);
    try std.testing.expect((try nullable.validate(arena.allocator(), .{ .string = "" })) == null);

    const boolean = createValidator(.{ .value_type = "boolean" });
    try std.testing.expectEqualStrings("Incorrect type. Expected \"boolean\".", (try boolean.validate(arena.allocator(), .{ .string = "true" })).?);

    const list = createValidator(.{ .value_type = "array", .min_items = 2, .unique_items = true });
    try std.testing.expectEqualStrings("Array must have at least 2 items", (try list.validate(arena.allocator(), .{ .array = json.Array.init(arena.allocator()) })).?);
    var duplicates = json.Array.init(arena.allocator());
    try duplicates.append(.{ .string = "a" });
    try duplicates.append(.{ .string = "a" });
    try std.testing.expectEqualStrings("Array has duplicate items", (try list.validate(arena.allocator(), .{ .array = duplicates })).?);

    try std.testing.expectEqualStrings("Setting has an invalid type, expected \"number\". Fix in JSON.", (try getInvalidTypeError(arena.allocator(), .{ .string = "4" }, &.{"number"})).?);
    try std.testing.expect((try getInvalidTypeError(arena.allocator(), .{ .integer = 4 }, &.{ "number", "null" })) == null);
}

test "preferencesValidation: exclusive bounds, custom messages and array limits" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const exclusive = createValidator(.{ .value_type = "number", .exclusive_minimum = 1, .exclusive_maximum = 5 });
    try std.testing.expect((try exclusive.validate(arena.allocator(), .{ .integer = 3 })) == null);
    try std.testing.expectEqualStrings("Value must be strictly less than 5.", (try exclusive.validate(arena.allocator(), .{ .integer = 5 })).?);
    try std.testing.expectEqualStrings("Value must be strictly greater than 1.", (try exclusive.validate(arena.allocator(), .{ .integer = 1 })).?);

    const custom = createValidator(.{ .value_type = "number", .maximum = 2, .error_message = "Out of range." });
    try std.testing.expectEqualStrings("Out of range. Value must be less than or equal to 2.", (try custom.validate(arena.allocator(), .{ .integer = 3 })).?);

    const pattern = createValidator(.{ .value_type = "string", .pattern = "^[a-z]+$", .pattern_error_message = "Lowercase only." });
    try std.testing.expectEqualStrings("Lowercase only.", (try pattern.validate(arena.allocator(), .{ .string = "ABC" })).?);

    const list = createValidator(.{ .value_type = "array", .max_items = 1 });
    var too_many = json.Array.init(arena.allocator());
    try too_many.append(.{ .string = "a" });
    try too_many.append(.{ .string = "b" });
    try std.testing.expectEqualStrings("Array must have at most 1 items", (try list.validate(arena.allocator(), .{ .array = too_many })).?);
}

test "preferencesValidation: mixed enum keeps JSON boolean and string values distinct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const validator = createValidator(.{
        .value_types = &.{ "boolean", "string" },
        .enum_values = &.{ .{ .bool = true }, .{ .string = "active" }, .{ .bool = false } },
    });
    try std.testing.expect((try validator.validate(a, .{ .bool = true })) == null);
    try std.testing.expect((try validator.validate(a, .{ .bool = false })) == null);
    try std.testing.expect((try validator.validate(a, .{ .string = "active" })) == null);
    try std.testing.expect((try validator.validate(a, .{ .string = "true" })) != null);
    try std.testing.expect((try validator.validate(a, .{ .integer = 1 })) != null);
}

test "preferencesValidation: arbitrary JSON settings retain schema alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const alternatives = try json.parseFromSliceLeaky(json.Value, a,
        \\[{"type":"boolean"},{"type":"string","enum":["on","off"]},{"type":"object","properties":{"other":{"type":"string","enum":["on","off"]}},"additionalProperties":false}]
    , .{});
    const validator = createValidator(.{ .value_types = &.{ "boolean", "string", "object" }, .any_of = alternatives });
    try std.testing.expect((try validator.validate(a, .{ .bool = true })) == null);
    try std.testing.expect((try validator.validate(a, .{ .string = "on" })) == null);
    try std.testing.expect((try validator.validate(a, .{ .string = "bad" })) != null);
    const good = try json.parseFromSliceLeaky(json.Value, a, "{\"other\":\"off\"}", .{});
    const bad = try json.parseFromSliceLeaky(json.Value, a, "{\"other\":\"missing\"}", .{});
    try std.testing.expect((try validator.validate(a, good)) == null);
    try std.testing.expect((try validator.validate(a, bad)) != null);
}
