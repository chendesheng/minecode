//! Port of `minimist` 1.2.8 `index.js` (MIT; see ../README.md).
//!
//! Upstream: https://github.com/minimistjs/minimist/blob/v1.2.8/index.js
//!
//! The control flow mirrors `index.js` one helper at a time: `isNumber`,
//! `isConstructorOrProto`, `setKey`, `setArg`, `argDefined`, the inline /
//! `--no-` / long / short / positional branches, the boolean pre-seeding,
//! defaults and the `--` split. The deliberate adaptations are documented in
//! ../README.md; the important ones are:
//!
//! * The result is a typed, arena-owned tree instead of a JavaScript object.
//!   All keys and strings are copied from the caller's arguments and options,
//!   so a `Parsed` never borrows from them.
//! * There is no prototype chain. Path segments named `__proto__` or
//!   `constructor` are ignored exactly where upstream's `setKey` refuses to
//!   write (which is what the upstream `proto.js` tests observe), and dotted
//!   paths that would traverse a primitive or an array stop instead of
//!   throwing a JavaScript `TypeError`.
//! * Arguments are strings, as in the VS Code caller. Upstream also accepts
//!   numbers in its argument array; the numeric coercion tests are expressed
//!   with their string spellings, which take the same `isNumber` path.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `opts.alias` entry: `name` and the aliases minimist assigns to it. Upstream
/// accepts a string or an array of strings for each alias value.
pub const Alias = struct {
    name: []const u8,
    aliases: []const []const u8,
};

/// `opts.default` entry. Upstream defaults may be any JavaScript value; the
/// port accepts the JSON-compatible values representable by `Value` and copies
/// them into the result (upstream shares object references instead).
pub const Default = struct {
    key: []const u8,
    value: Value,
};

/// Context-carrying form of `opts.unknown`. The simple `Options.unknown`
/// function pointer below cannot capture test state, so the port also exposes
/// this variant; it is consulted first when both are set.
pub const Unknown = struct {
    context: ?*anyopaque = null,
    callback: *const fn (context: ?*anyopaque, arg: []const u8) bool,

    pub fn call(self: Unknown, arg: []const u8) bool {
        return self.callback(self.context, arg);
    }
};

/// Port of minimist's `opts` object. Field names that differ are noted.
pub const Options = struct {
    /// `opts.string`: option names that always keep string values.
    string: []const []const u8 = &.{},
    /// `opts.boolean`: option names declared as booleans.
    boolean: []const []const u8 = &.{},
    /// `opts.boolean === true`: every `--name` (without `=`) is a boolean.
    all_boolean: bool = false,
    /// `opts.alias`.
    alias: []const Alias = &.{},
    /// `opts.default`.
    default: []const Default = &.{},
    /// `opts.unknown`: return `false` to drop the argument, as in upstream.
    unknown: ?*const fn (arg: []const u8) bool = null,
    /// Context-carrying `opts.unknown`; takes precedence over `unknown`.
    unknown_context: ?Unknown = null,
    /// `opts.stopEarly`.
    stop_early: bool = false,
    /// `opts['--']`: collect arguments after `--` under the key `--` instead
    /// of appending them to `_`.
    double_dash: bool = false,
};

/// Ordered object node. Upstream objects are keyed by insertion order for
/// non-integer keys; this port always uses insertion order (see README).
pub const Object = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct {
        key: []const u8,
        value: Value,
    };

    pub fn get(self: *const Object, key: []const u8) ?Value {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }

    /// Borrowed slot for in-tree mutation. Valid until this object receives a
    /// new entry.
    pub fn getPtr(self: *Object, key: []const u8) ?*Value {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) return &entry.value;
        }
        return null;
    }

    pub fn count(self: *const Object) usize {
        return self.entries.items.len;
    }
};

/// Parsed value. Upstream's dynamic JavaScript values are narrowed to the
/// values minimist can actually produce from string arguments and options
/// (plus `null`, which `opts.default` allows).
pub const Value = union(enum) {
    null,
    boolean: bool,
    number: f64,
    string: []const u8,
    array: []const Value,
    object: *Object,

    pub fn get(self: Value, key: []const u8) ?Value {
        return switch (self) {
            .object => |object| object.get(key),
            else => null,
        };
    }

    pub fn isArray(self: Value) bool {
        return switch (self) {
            .array => true,
            else => false,
        };
    }

    /// Converts this value to strings the way the VS Code `argv.ts` port needs
    /// them: a single scalar becomes one element, arrays are flattened, booleans
    /// become `"true"`/`"false"`, and numbers use a JavaScript-like shortest
    /// representation. Every returned string and the outer slice are allocated
    /// from `allocator`.
    pub fn toStrings(self: Value, allocator: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (out.items) |item| allocator.free(item);
            out.deinit(allocator);
        }
        try self.appendStrings(allocator, &out);
        return try out.toOwnedSlice(allocator);
    }

    fn appendStrings(self: Value, allocator: Allocator, out: *std.ArrayList([]const u8)) !void {
        switch (self) {
            .string => |string| try out.append(allocator, try allocator.dupe(u8, string)),
            .boolean => |boolean| try out.append(allocator, try allocator.dupe(u8, if (boolean) "true" else "false")),
            .number => |number| try out.append(allocator, try formatNumber(allocator, number)),
            .null => try out.append(allocator, try allocator.dupe(u8, "null")),
            .array => |items| {
                for (items) |item| try item.appendStrings(allocator, out);
            },
            .object => return error.UnsupportedValue,
        }
    }

    /// Structural equality used by the conformance test. Objects are compared
    /// by key/value membership, matching JavaScript `deepEqual` semantics.
    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .boolean => |value| switch (b) {
                .boolean => |other| value == other,
                else => false,
            },
            .number => |value| switch (b) {
                .number => |other| value == other,
                else => false,
            },
            .string => |value| switch (b) {
                .string => |other| std.mem.eql(u8, value, other),
                else => false,
            },
            .array => |items| switch (b) {
                .array => |other| blk: {
                    if (items.len != other.len) break :blk false;
                    for (items, other) |item, other_item| {
                        if (!eql(item, other_item)) break :blk false;
                    }
                    break :blk true;
                },
                else => false,
            },
            .object => |object| switch (b) {
                .object => |other| blk: {
                    if (object.entries.items.len != other.entries.items.len) break :blk false;
                    for (object.entries.items) |entry| {
                        const other_value = other.get(entry.key) orelse break :blk false;
                        if (!eql(entry.value, other_value)) break :blk false;
                    }
                    break :blk true;
                },
                else => false,
            },
        };
    }

    /// JSON representation, used for debugging and by the test harness. Only
    /// finite numbers are valid JSON.
    pub fn jsonStringify(self: Value, jws: anytype) !void {
        switch (self) {
            .null => try jws.write(null),
            .boolean => |boolean| try jws.write(boolean),
            .number => |number| try jws.write(number),
            .string => |string| try jws.write(string),
            .array => |items| {
                try jws.beginArray();
                for (items) |item| try jws.write(item);
                try jws.endArray();
            },
            .object => |object| {
                try jws.beginObject();
                for (object.entries.items) |entry| {
                    try jws.objectField(entry.key);
                    try jws.write(entry.value);
                }
                try jws.endObject();
            },
        }
    }
};

/// Owned parse result. `Parsed.deinit` frees the internal arena and therefore
/// every key, string, object and array reachable from `value()`.
///
/// The result must not be copied; there is exactly one `deinit` per `parse`.
pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    root: *Value,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }

    /// Top-level argv object (`{ _: [...], ... }` in JavaScript).
    pub fn value(self: *const Parsed) Value {
        return self.root.*;
    }

    pub fn object(self: *const Parsed) *Object {
        return switch (self.root.*) {
            .object => |obj| obj,
            else => unreachable,
        };
    }

    /// Top-level lookup; `null` when the key was not set.
    pub fn get(self: *const Parsed, key: []const u8) ?Value {
        return self.root.get(key);
    }

    /// `_` stringified, in positional order.
    pub fn positionals(self: *const Parsed, allocator: Allocator) ![]const []const u8 {
        const positional_value = self.get("_") orelse return &.{};
        return positional_value.toStrings(allocator);
    }

    /// Top-level own keys in insertion order, including `_` and possibly `--`.
    /// The outer slice and every string are allocated from `allocator`.
    pub fn topLevelKeys(self: *const Parsed, allocator: Allocator) ![]const []const u8 {
        const entries = self.object().entries.items;
        const keys = try allocator.alloc([]const u8, entries.len);
        var initialized: usize = 0;
        errdefer {
            for (keys[0..initialized]) |key| allocator.free(key);
            allocator.free(keys);
        }
        for (entries) |entry| {
            keys[initialized] = try allocator.dupe(u8, entry.key);
            initialized += 1;
        }
        return keys;
    }

    /// Port of the assignment VS Code's `argv.ts` performs for extracted
    /// `--no-KEY` booleans (`parsedArgs[noKey] = true`): replace an existing
    /// top-level value, or append a new key. Aliases are *not* propagated,
    /// matching a plain property assignment.
    pub fn setBoolean(self: *Parsed, key: []const u8, boolean_value: bool) !void {
        const allocator = self.arena.allocator();
        const root_object = self.object();
        if (root_object.getPtr(key)) |slot| {
            slot.* = .{ .boolean = boolean_value };
            return;
        }
        try root_object.entries.append(allocator, .{
            .key = try allocator.dupe(u8, key),
            .value = .{ .boolean = boolean_value },
        });
    }
};

/// Alias kept for callers that describe the return value as a result.
pub const Result = Parsed;

/// Parses `args` with minimist 1.2.8 semantics. `args`, option name slices and
/// default string values only need to live for the duration of the call; the
/// returned tree owns copies of everything it keeps.
pub fn parse(allocator: Allocator, args: []const []const u8, options: Options) Allocator.Error!Parsed {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    var parser = Parser{ .allocator = arena.allocator(), .options = options };
    try parser.init();
    try parser.run(args);

    return .{ .arena = arena, .root = parser.root };
}

const Parser = struct {
    allocator: Allocator,
    options: Options,
    root: *Value = undefined,
    bools: std.StringArrayHashMapUnmanaged(void) = .empty,
    strings: std.StringArrayHashMapUnmanaged(void) = .empty,
    aliases: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,

    fn init(self: *Parser) Allocator.Error!void {
        // `if (typeof opts.boolean === 'boolean' && opts.boolean) { allBools }`
        // else every truthy entry of the array form becomes a boolean.
        if (!self.options.all_boolean) {
            for (self.options.boolean) |key| {
                if (key.len == 0) continue;
                try self.bools.put(self.allocator, key, {});
            }
        }

        // Upstream builds `aliases[key]` first and then fills the reverse
        // entries; later declarations overwrite earlier ones in that order.
        for (self.options.alias) |alias| {
            var members: std.ArrayList([]const u8) = .empty;
            for (alias.aliases) |name| try members.append(self.allocator, name);
            try self.aliases.put(self.allocator, alias.name, members);

            for (alias.aliases) |name| {
                var reverse: std.ArrayList([]const u8) = .empty;
                try reverse.append(self.allocator, alias.name);
                for (alias.aliases) |other| {
                    if (!std.mem.eql(u8, name, other)) try reverse.append(self.allocator, other);
                }
                try self.aliases.put(self.allocator, name, reverse);
            }
        }

        // Strings are marked for the option itself and for every direct alias
        // member (`aliases[key]`), exactly as upstream does.
        for (self.options.string) |key| {
            if (key.len == 0) continue;
            try self.strings.put(self.allocator, key, {});
            if (self.aliasesOf(key)) |members| {
                for (members) |member| try self.strings.put(self.allocator, member, {});
            }
        }

        const root_object = try self.allocator.create(Object);
        root_object.* = .{};
        try root_object.entries.append(self.allocator, .{
            .key = try self.allocator.dupe(u8, "_"),
            .value = .{ .array = try self.allocator.alloc(Value, 0) },
        });
        self.root = try self.allocator.create(Value);
        self.root.* = .{ .object = root_object };

        // `Object.keys(flags.bools).forEach(key => setArg(key, default ?? false))`
        const bool_keys = self.bools.keys();
        for (bool_keys) |key| {
            const value = self.defaultFor(key) orelse Value{ .boolean = false };
            try self.setArg(key, value, null);
        }
    }

    fn run(self: *Parser, args: []const []const u8) Allocator.Error!void {
        // Upstream splits at the first exact `--`; everything after it is
        // collected raw (no numeric coercion) and never seen by the loop.
        var terminator_index: ?usize = null;
        for (args, 0..) |arg, index| {
            if (std.mem.eql(u8, arg, "--")) {
                terminator_index = index;
                break;
            }
        }
        const parsed_args = if (terminator_index) |index| args[0..index] else args;
        const not_flags = if (terminator_index) |index| args[index + 1 ..] else &.{};

        var index: usize = 0;
        while (index < parsed_args.len) : (index += 1) {
            const arg = parsed_args[index];

            if (inlineLongKeyEnd(arg)) |equals| {
                // `--key=value`
                const key = arg[2..equals];
                const raw_value = arg[equals + 1 ..];
                const value: Value = if (self.isBoolKey(key))
                    .{ .boolean = !std.mem.eql(u8, raw_value, "false") }
                else
                    .{ .string = raw_value };
                try self.setArg(key, value, arg);
            } else if (isNoLongFlag(arg)) {
                // `--no-key`
                try self.setArg(arg[5..], .{ .boolean = false }, arg);
            } else if (isLongFlag(arg)) {
                // `--key [value]`
                const key = arg[2..];
                const next: ?[]const u8 = if (index + 1 < parsed_args.len) parsed_args[index + 1] else null;
                if (next) |candidate| {
                    if (!isFlagLike(candidate) and
                        !self.isBoolKey(key) and
                        !self.options.all_boolean and
                        !self.isAliasBoolean(key))
                    {
                        try self.setArg(key, .{ .string = candidate }, arg);
                        index += 1;
                    } else if (isBooleanLiteral(candidate)) {
                        try self.setArg(key, .{ .boolean = std.mem.eql(u8, candidate, "true") }, arg);
                        index += 1;
                    } else {
                        try self.setArg(key, self.emptyOrTrue(key), arg);
                    }
                } else {
                    try self.setArg(key, self.emptyOrTrue(key), arg);
                }
            } else if (isShortFlag(arg)) {
                try self.runShort(arg, parsed_args, &index);
            } else {
                // Positional argument.
                var keep = true;
                if (self.hasUnknown()) keep = self.callUnknown(arg);
                if (keep) {
                    const value: Value = if (self.strings.contains("_") or !isNumberString(arg))
                        .{ .string = arg }
                    else
                        .{ .number = parseNumber(arg) };
                    try self.pushPositional(value);
                }
                if (self.options.stop_early) {
                    for (parsed_args[index + 1 ..]) |rest| {
                        try self.pushPositional(.{ .string = rest });
                    }
                    break;
                }
            }
        }

        // Defaults for keys that were not set. Upstream uses `hasKey` on the
        // dotted path and then writes the value through `setKey`.
        for (self.options.default) |default| {
            if (self.hasKey(default.key)) continue;
            try self.setKeySplit(default.key, default.value);
            if (self.aliasesOf(default.key)) |members| {
                for (members) |member| try self.setKeySplit(member, default.value);
            }
        }

        if (self.options.double_dash) {
            const items = try self.allocator.alloc(Value, not_flags.len);
            for (not_flags, 0..) |flag, item_index| {
                items[item_index] = .{ .string = try self.allocator.dupe(u8, flag) };
            }
            try self.setDirect("--", .{ .array = items });
        } else {
            for (not_flags) |flag| {
                try self.pushPositional(.{ .string = try self.allocator.dupe(u8, flag) });
            }
        }
    }

    fn runShort(self: *Parser, arg: []const u8, args: []const []const u8, index: *usize) Allocator.Error!void {
        // `arg.slice(1, -1).split('')`: every character but the first dash and
        // the last character; the last character is handled separately.
        const letters = arg[1 .. arg.len - 1];
        var broken = false;
        var letter_index: usize = 0;
        while (letter_index < letters.len) : (letter_index += 1) {
            const letter = letters[letter_index];
            const key = arg[letter_index + 1 .. letter_index + 2];
            const next = arg[letter_index + 2 ..];

            if (std.mem.eql(u8, next, "-")) {
                try self.setArg(key, .{ .string = next }, arg);
                continue;
            }

            if (std.ascii.isAlphabetic(letter) and next.len > 0 and next[0] == '=') {
                try self.setArg(key, .{ .string = next[1..] }, arg);
                broken = true;
                break;
            }

            // Upstream's regex is intentionally unanchored at the start
            // (`/-?\d+(\.\d*)?(e-?\d+)?$/`), so a numeric suffix is enough.
            if (std.ascii.isAlphabetic(letter) and hasSignedNumberSuffix(next)) {
                try self.setArg(key, .{ .string = next }, arg);
                broken = true;
                break;
            }

            if (letter_index + 1 < letters.len and !isWordChar(letters[letter_index + 1])) {
                try self.setArg(key, .{ .string = arg[letter_index + 2 ..] }, arg);
                broken = true;
                break;
            }

            try self.setArg(key, self.emptyOrTrue(key), arg);
        }

        const last_key = arg[arg.len - 1 ..];
        if (broken or last_key[0] == '-') return;

        // `args[i + 1] && ...`: an empty string is falsy in JavaScript, so it
        // is not consumed by the short-flag branch.
        if (index.* + 1 < args.len) {
            const candidate = args[index.* + 1];
            if (candidate.len != 0 and
                !isFlagLike(candidate) and
                !self.isBoolKey(last_key) and
                !self.isAliasBoolean(last_key))
            {
                try self.setArg(last_key, .{ .string = candidate }, arg);
                index.* += 1;
            } else if (isBooleanLiteral(candidate)) {
                try self.setArg(last_key, .{ .boolean = std.mem.eql(u8, candidate, "true") }, arg);
                index.* += 1;
            } else {
                try self.setArg(last_key, self.emptyOrTrue(last_key), arg);
            }
        } else {
            try self.setArg(last_key, self.emptyOrTrue(last_key), arg);
        }
    }

    fn setArg(self: *Parser, key: []const u8, value_in: Value, arg: ?[]const u8) Allocator.Error!void {
        if (arg) |argument| {
            if (argument.len != 0 and !self.argDefined(key, argument) and !self.callUnknown(argument)) return;
        }

        var value = value_in;
        switch (value_in) {
            .string => |string| {
                if (!self.strings.contains(key) and isNumberString(string)) {
                    value = .{ .number = parseNumber(string) };
                }
            },
            else => {},
        }

        try self.setKeySplit(key, value);
        if (self.aliasesOf(key)) |members| {
            for (members) |member| try self.setKeySplit(member, value);
        }
    }

    /// Port of upstream `setKey`. `keys` is a dotted path split on `.`.
    fn setKey(self: *Parser, keys: []const []const u8, value: Value) Allocator.Error!void {
        var current = self.root;
        var key_index: usize = 0;
        while (key_index + 1 < keys.len) : (key_index += 1) {
            const key = keys[key_index];
            // Upstream's `isConstructorOrProto` refuses these segments.
            if (isPrototypeKey(key)) return;

            const object = switch (current.*) {
                .object => |object| object,
                // Array and primitive intermediates make upstream throw a
                // JavaScript TypeError. The port stops the assignment.
                else => return,
            };

            if (object.getPtr(key)) |child| {
                if (child.* != .object) return;
                current = child;
            } else {
                const child_object = try self.allocator.create(Object);
                child_object.* = .{};
                try object.entries.append(self.allocator, .{
                    .key = try self.allocator.dupe(u8, key),
                    .value = .{ .object = child_object },
                });
                current = object.getPtr(key).?;
            }
        }

        const last_key = keys[keys.len - 1];
        if (isPrototypeKey(last_key)) return;

        const object = switch (current.*) {
            .object => |object| object,
            else => return,
        };

        const owned = try self.cloneValue(value);
        if (object.getPtr(last_key)) |slot| {
            const replace = self.bools.contains(last_key) or switch (slot.*) {
                .boolean => true,
                else => false,
            };
            if (replace) {
                slot.* = owned;
            } else switch (slot.*) {
                .array => |items| {
                    const grown = try self.allocator.alloc(Value, items.len + 1);
                    @memcpy(grown[0..items.len], items);
                    grown[items.len] = owned;
                    slot.* = .{ .array = grown };
                },
                else => {
                    const pair = try self.allocator.alloc(Value, 2);
                    pair[0] = slot.*;
                    pair[1] = owned;
                    slot.* = .{ .array = pair };
                },
            }
        } else {
            try object.entries.append(self.allocator, .{
                .key = try self.allocator.dupe(u8, last_key),
                .value = owned,
            });
        }
    }

    fn setKeySplit(self: *Parser, key: []const u8, value: Value) Allocator.Error!void {
        const keys = try self.splitKey(key);
        try self.setKey(keys, value);
    }

    /// Upstream `hasKey`: walk the dotted path and test the last key. Only own
    /// keys exist in this tree; inherited `Object.prototype` names are not
    /// treated as present (documented adaptation).
    fn hasKey(self: *Parser, key: []const u8) bool {
        var iterator = std.mem.splitScalar(u8, key, '.');
        var current: *Value = self.root;
        var segment = iterator.next() orelse return false;
        while (iterator.next()) |next_segment| {
            const object = switch (current.*) {
                .object => |object| object,
                else => return false,
            };
            current = object.getPtr(segment) orelse return false;
            segment = next_segment;
        }
        const object = switch (current.*) {
            .object => |object| object,
            else => return false,
        };
        return object.get(segment) != null;
    }

    fn pushPositional(self: *Parser, value: Value) Allocator.Error!void {
        const object = self.rootObject();
        const slot = object.getPtr("_") orelse unreachable;
        switch (slot.*) {
            .array => |items| {
                const grown = try self.allocator.alloc(Value, items.len + 1);
                @memcpy(grown[0..items.len], items);
                grown[items.len] = value;
                slot.* = .{ .array = grown };
            },
            else => unreachable,
        }
    }

    fn setDirect(self: *Parser, key: []const u8, value: Value) Allocator.Error!void {
        const object = self.rootObject();
        if (object.getPtr(key)) |slot| {
            slot.* = value;
            return;
        }
        try object.entries.append(self.allocator, .{
            .key = try self.allocator.dupe(u8, key),
            .value = value,
        });
    }

    fn rootObject(self: *Parser) *Object {
        return switch (self.root.*) {
            .object => |obj| obj,
            else => unreachable,
        };
    }

    fn cloneValue(self: *Parser, value: Value) Allocator.Error!Value {
        return switch (value) {
            .null, .boolean, .number => value,
            .string => |string| .{ .string = try self.allocator.dupe(u8, string) },
            .array => |items| blk: {
                const copy = try self.allocator.alloc(Value, items.len);
                for (items, 0..) |item, index| copy[index] = try self.cloneValue(item);
                break :blk .{ .array = copy };
            },
            .object => |object| blk: {
                const copy = try self.allocator.create(Object);
                copy.* = .{};
                for (object.entries.items) |entry| {
                    try copy.entries.append(self.allocator, .{
                        .key = try self.allocator.dupe(u8, entry.key),
                        .value = try self.cloneValue(entry.value),
                    });
                }
                break :blk .{ .object = copy };
            },
        };
    }

    fn splitKey(self: *Parser, key: []const u8) Allocator.Error![]const []const u8 {
        var count: usize = 1;
        for (key) |character| {
            if (character == '.') count += 1;
        }
        const parts = try self.allocator.alloc([]const u8, count);
        var iterator = std.mem.splitScalar(u8, key, '.');
        var index: usize = 0;
        while (iterator.next()) |part| : (index += 1) {
            parts[index] = part;
        }
        return parts;
    }

    fn emptyOrTrue(self: *Parser, key: []const u8) Value {
        return if (self.strings.contains(key)) .{ .string = "" } else .{ .boolean = true };
    }

    fn isBoolKey(self: *Parser, key: []const u8) bool {
        return self.bools.contains(key);
    }

    fn defaultFor(self: *Parser, key: []const u8) ?Value {
        var index = self.options.default.len;
        while (index > 0) {
            index -= 1;
            if (std.mem.eql(u8, self.options.default[index].key, key)) {
                return self.options.default[index].value;
            }
        }
        return null;
    }

    fn aliasesOf(self: *Parser, key: []const u8) ?[]const []const u8 {
        const members = self.aliases.get(key) orelse return null;
        return members.items;
    }

    fn isAliasBoolean(self: *Parser, key: []const u8) bool {
        const members = self.aliasesOf(key) orelse return false;
        for (members) |member| {
            if (self.bools.contains(member)) return true;
        }
        return false;
    }

    /// Upstream `argDefined`.
    fn argDefined(self: *Parser, key: []const u8, arg: []const u8) bool {
        return (self.options.all_boolean and isLongBooleanArg(arg)) or
            self.strings.contains(key) or
            self.bools.contains(key) or
            self.aliases.contains(key);
    }

    fn hasUnknown(self: *const Parser) bool {
        return self.options.unknown_context != null or self.options.unknown != null;
    }

    fn callUnknown(self: *const Parser, arg: []const u8) bool {
        if (self.options.unknown_context) |unknown| return unknown.call(arg);
        if (self.options.unknown) |unknown| return unknown(arg);
        return true;
    }
};

fn isPrototypeKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "__proto__") or std.mem.eql(u8, key, "constructor");
}

fn isBooleanLiteral(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "true") or std.mem.eql(u8, arg, "false");
}

/// `^--[^=]+$`.
fn isLongBooleanArg(arg: []const u8) bool {
    if (arg.len < 3 or !std.mem.startsWith(u8, arg, "--")) return false;
    return std.mem.indexOfScalar(u8, arg[2..], '=') == null;
}

/// `^--.+=`: returns the index of the first `=` that acts as the key/value
/// separator, or null. Newlines before the separator are excluded because
/// upstream's `.` does not match them.
fn inlineLongKeyEnd(arg: []const u8) ?usize {
    if (arg.len < 4 or !std.mem.startsWith(u8, arg, "--")) return null;
    const equals = std.mem.indexOfScalarPos(u8, arg, 2, '=') orelse return null;
    if (equals <= 2) return null;
    if (std.mem.indexOfScalar(u8, arg[2..equals], '\n') != null) return null;
    return equals;
}

/// `^--no-.+`.
fn isNoLongFlag(arg: []const u8) bool {
    if (!std.mem.startsWith(u8, arg, "--no-") or arg.len <= 5) return false;
    return arg[5] != '\n';
}

/// `^--.+`.
fn isLongFlag(arg: []const u8) bool {
    return arg.len > 2 and std.mem.startsWith(u8, arg, "--") and arg[2] != '\n';
}

/// `^-[^-]+`.
fn isShortFlag(arg: []const u8) bool {
    return arg.len >= 2 and arg[0] == '-' and arg[1] != '-';
}

/// `^(-|--)[^-]`.
fn isFlagLike(arg: []const u8) bool {
    if (arg.len >= 2 and arg[0] == '-') {
        if (arg[1] != '-') return true;
        if (arg.len >= 3 and arg[2] != '-') return true;
    }
    return false;
}

fn isWordChar(character: u8) bool {
    return std.ascii.isAlphanumeric(character) or character == '_';
}

fn isDigit(character: u8) bool {
    return character >= '0' and character <= '9';
}

/// `/^0x[0-9a-f]+$/i`.
fn isHexString(string: []const u8) bool {
    if (string.len < 3 or string[0] != '0' or (string[1] != 'x' and string[1] != 'X')) return false;
    for (string[2..]) |character| {
        if (!std.ascii.isHex(character)) return false;
    }
    return true;
}

/// `/^[-+]?(?:\d+(?:\.\d*)?|\.\d+)(e[-+]?\d+)?$/`.
fn isDecimalNumber(string: []const u8) bool {
    var index: usize = 0;
    if (index < string.len and (string[index] == '+' or string[index] == '-')) index += 1;

    var digits: usize = 0;
    while (index < string.len and isDigit(string[index])) : (index += 1) digits += 1;
    if (digits > 0) {
        if (index < string.len and string[index] == '.') {
            index += 1;
            while (index < string.len and isDigit(string[index])) : (index += 1) {}
        }
    } else {
        if (index >= string.len or string[index] != '.') return false;
        index += 1;
        const fraction_start = index;
        while (index < string.len and isDigit(string[index])) : (index += 1) {}
        if (index == fraction_start) return false;
    }

    if (index < string.len and string[index] == 'e') {
        index += 1;
        if (index < string.len and (string[index] == '+' or string[index] == '-')) index += 1;
        const exponent_start = index;
        while (index < string.len and isDigit(string[index])) : (index += 1) {}
        if (index == exponent_start) return false;
    }
    return index == string.len;
}

/// Upstream `isNumber` for the string inputs this port accepts.
pub fn isNumberString(string: []const u8) bool {
    return isHexString(string) or isDecimalNumber(string);
}

fn parseNumber(string: []const u8) f64 {
    // Every accepted spelling is also accepted by Zig's float parser
    // (including `5.`, `.5`, `+5`, `1e-7` and hexadecimal integers).
    return std.fmt.parseFloat(f64, string) catch 0;
}

/// `/-?\d+(\.\d*)?(e-?\d+)?$/` without the start anchor, as upstream tests it
/// against the remainder of a short flag.
fn hasSignedNumberSuffix(string: []const u8) bool {
    var start: usize = 0;
    while (start < string.len) : (start += 1) {
        if (matchesSignedNumberAt(string, start)) return true;
    }
    return false;
}

fn matchesSignedNumberAt(string: []const u8, start: usize) bool {
    var index = start;
    if (index < string.len and string[index] == '-') index += 1;

    const integer_start = index;
    while (index < string.len and isDigit(string[index])) : (index += 1) {}
    if (index == integer_start) return false;

    if (index < string.len and string[index] == '.') {
        index += 1;
        while (index < string.len and isDigit(string[index])) : (index += 1) {}
    }

    if (index < string.len and string[index] == 'e') {
        index += 1;
        if (index < string.len and string[index] == '-') index += 1;
        const exponent_start = index;
        while (index < string.len and isDigit(string[index])) : (index += 1) {}
        if (index == exponent_start) return false;
    }
    return index == string.len;
}

/// JavaScript-like `String(number)` for the `toStrings` integration helper.
fn formatNumber(allocator: Allocator, number: f64) Allocator.Error![]const u8 {
    if (std.math.isNan(number)) return allocator.dupe(u8, "NaN");
    if (std.math.isInf(number)) return allocator.dupe(u8, if (number < 0) "-Infinity" else "Infinity");
    if (number == 0) return allocator.dupe(u8, "0");

    const magnitude = @abs(number);
    if (magnitude >= 1e21 or magnitude < 1e-6) {
        var buffer: [64]u8 = undefined;
        const scientific = std.fmt.bufPrint(&buffer, "{e}", .{number}) catch return error.OutOfMemory;
        const exponent_index = std.mem.indexOfScalar(u8, scientific, 'e') orelse
            return allocator.dupe(u8, scientific);
        const exponent = scientific[exponent_index + 1 ..];
        if (exponent.len > 0 and exponent[0] != '-') {
            return std.fmt.allocPrint(allocator, "{s}e+{s}", .{ scientific[0..exponent_index], exponent });
        }
        return allocator.dupe(u8, scientific);
    }
    return std.fmt.allocPrint(allocator, "{d}", .{number});
}
