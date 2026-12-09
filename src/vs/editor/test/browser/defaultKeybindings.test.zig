// Port of the default-keybinding parity check for
// `src/vs/editor/browser/coreCommands.ts`, `editorExtensions.ts` and the
// `editor/contrib/**` `kbOpts` declarations.
//
// The checked-in `defaultKeybindings.jsonl` is the reviewable snapshot of every
// editor default the port declares next to its command. It is generated from
// the same declarations the workbench registers with the KeybindingsRegistry,
// so a changed chord or `when` clause shows up as a manifest diff instead of
// silently changing the terminal's shortcuts.
//
// Set `MINECODE_UPDATE_KEYBINDINGS=1` to refresh the manifest. The test also
// rejects duplicate chords with the same weight and `when` expression.
const std = @import("std");
const Allocator = std.mem.Allocator;
const key_bindings = @import("../../../base/common/keybindings.zig");
const platform = @import("../../../base/common/platform.zig");
const us_layout = @import("../../../platform/keybinding/common/usLayoutResolvedKeybinding.zig");
const contextkey = @import("../../../platform/contextkey/common/contextkey.zig");
const keybinding_registry = @import("../../../platform/keybinding/common/keybindingsRegistry.zig");
const editor_all = @import("../../editor.all.zig");
const clipboard = @import("../../contrib/clipboard/browser/clipboard.zig");

const manifest_path = "src/vs/editor/test/browser/defaultKeybindings.jsonl";

fn bindingOS() platform.OperatingSystem {
    // Same terminal adaptation as the workbench keybinding host: macOS
    // resolves as Linux because terminals only deliver Ctrl.
    return switch (platform.OS) {
        .Macintosh => .Linux,
        else => platform.OS,
    };
}

const Rule = struct {
    id: []const u8,
    weight: i64,
    when: ?*const contextkey.Expr,
    bindings: keybinding_registry.IKeybindings,
};

fn ruleForOS(rule: Rule, os: platform.OperatingSystem) Rule {
    var result = rule;
    const platform_binding = switch (os) {
        .Windows => rule.bindings.win,
        .Macintosh => rule.bindings.mac,
        .Linux => rule.bindings.linux,
    } orelse return result;
    result.bindings.primary = platform_binding.primary;
    result.bindings.secondary = platform_binding.secondary;
    return result;
}

fn label(allocator: Allocator, encoded: u32, os: platform.OperatingSystem) ![]u8 {
    const decoded = (try key_bindings.decodeKeybinding(allocator, .{ .single = encoded }, os)).?;
    defer key_bindings.freeChords(allocator, decoded);
    var resolved = (try us_layout.USLayoutResolvedKeybinding.resolveKeybinding(allocator, decoded, os)).?;
    defer resolved.deinit();
    const settings_label = resolved.interface().getUserSettingsLabel() orelse return error.MissingLabel;
    return allocator.dupe(u8, settings_label);
}

fn appendJsonString(list: *std.ArrayList(u8), allocator: Allocator, value: []const u8) !void {
    try list.append(allocator, '"');
    for (value) |byte| {
        switch (byte) {
            '"' => try list.appendSlice(allocator, "\\\""),
            '\\' => try list.appendSlice(allocator, "\\\\"),
            '\n' => try list.appendSlice(allocator, "\\n"),
            '\r' => try list.appendSlice(allocator, "\\r"),
            '\t' => try list.appendSlice(allocator, "\\t"),
            else => {
                if (byte < 0x20) {
                    const escaped = try std.fmt.allocPrint(allocator, "\\u{x:0>4}", .{byte});
                    defer allocator.free(escaped);
                    try list.appendSlice(allocator, escaped);
                } else {
                    try list.append(allocator, byte);
                }
            },
        }
    }
    try list.append(allocator, '"');
}

/// One JSONL line per rule, sorted by id. The `when` expression is serialized
/// exactly as the resolver sees it; a missing clause is JSON `null`.
fn serializeRule(
    list: *std.ArrayList(u8),
    allocator: Allocator,
    rule: Rule,
    os: platform.OperatingSystem,
) !void {
    try list.append(allocator, '{');
    try list.appendSlice(allocator, "\"id\":");
    try appendJsonString(list, allocator, rule.id);
    const prefix = try std.fmt.allocPrint(allocator, ",\"weight\":{d},\"when\":", .{rule.weight});
    defer allocator.free(prefix);
    try list.appendSlice(allocator, prefix);
    if (rule.when) |when_expr| {
        const serialized = try when_expr.serialize(allocator);
        defer allocator.free(serialized);
        try appendJsonString(list, allocator, serialized);
    } else {
        try list.appendSlice(allocator, "null");
    }
    try list.appendSlice(allocator, ",\"primary\":");
    if (rule.bindings.primary) |encoded| {
        const primary_label = try label(allocator, encoded, os);
        defer allocator.free(primary_label);
        try appendJsonString(list, allocator, primary_label);
    } else {
        try list.appendSlice(allocator, "null");
    }
    try list.appendSlice(allocator, ",\"secondary\":[");
    if (rule.bindings.secondary) |secondary| {
        for (secondary, 0..) |encoded, index| {
            if (index > 0) try list.append(allocator, ',');
            const secondary_label = try label(allocator, encoded, os);
            defer allocator.free(secondary_label);
            try appendJsonString(list, allocator, secondary_label);
        }
    }
    try list.appendSlice(allocator, "]}\n");
}

const Collected = struct {
    rules: std.ArrayList(Rule) = .empty,
    lines: std.ArrayList([]u8) = .empty,
    /// `chord|when|weight` of every primary/secondary, for duplicate checks.
    chords: std.StringHashMap([]const u8) = undefined,

    fn deinit(self: *Collected, allocator: Allocator) void {
        self.rules.deinit(allocator);
        for (self.lines.items) |line| allocator.free(line);
        self.lines.deinit(allocator);
        var iterator = self.chords.iterator();
        while (iterator.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.chords.deinit();
    }
};

fn collectEditorRules(allocator: Allocator) !Collected {
    var collected = Collected{};
    collected.chords = std.StringHashMap([]const u8).init(allocator);
    errdefer collected.deinit(allocator);
    for (editor_all.shortcut_commands) |action| {
        for (action.keybindings) |rule| {
            try collected.rules.append(allocator, .{
                .id = action.id,
                .weight = rule.weight,
                .when = rule.when,
                .bindings = rule.bindings,
            });
        }
    }
    for (clipboard.editor_keybindings) |rule| {
        try collected.rules.append(allocator, .{
            .id = rule.id,
            .weight = rule.weight,
            .when = rule.when,
            .bindings = rule.bindings,
        });
    }
    return collected;
}

fn generate(allocator: Allocator) ![]u8 {
    const os = bindingOS();
    var collected = try collectEditorRules(allocator);
    defer collected.deinit(allocator);

    for (collected.rules.items) |declared| {
        const rule = ruleForOS(declared, os);
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(allocator);
        try serializeRule(&line, allocator, rule, os);
        try collected.lines.append(allocator, try line.toOwnedSlice(allocator));
    }
    std.mem.sort([]u8, collected.lines.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    for (collected.lines.items) |line| try output.appendSlice(allocator, line);
    return output.toOwnedSlice(allocator);
}

/// Reject two different commands claiming the same chord with the same weight
/// and `when` expression. Rules at a different weight are a deliberate
/// override, and a different `when` is a context-specific chord.
fn expectNoConflicts(allocator: Allocator) !void {
    const os = bindingOS();
    var collected = try collectEditorRules(allocator);
    defer collected.deinit(allocator);
    for (collected.rules.items) |declared| {
        const rule = ruleForOS(declared, os);
        if (rule.bindings.primary) |encoded| try recordChord(&collected, allocator, rule, encoded, os);
        if (rule.bindings.secondary) |secondary| {
            for (secondary) |encoded| try recordChord(&collected, allocator, rule, encoded, os);
        }
    }
}

fn recordChord(
    collected: *Collected,
    allocator: Allocator,
    rule: Rule,
    encoded: u32,
    os: platform.OperatingSystem,
) !void {
    const chord_label = try label(allocator, encoded, os);
    defer allocator.free(chord_label);
    const when_label = if (rule.when) |expr| try expr.serialize(allocator) else try allocator.dupe(u8, "");
    defer if (rule.when != null) allocator.free(when_label);
    const key = try std.fmt.allocPrint(allocator, "{s}\x00{s}\x00{d}", .{ chord_label, when_label, rule.weight });
    errdefer allocator.free(key);
    if (collected.chords.getKey(key)) |existing| {
        std.debug.print(
            "duplicate default keybinding: {s} is declared by both {s} and {s}\n",
            .{ chord_label, existing, rule.id },
        );
        return error.DuplicateDefaultKeybinding;
    }
    const id = try allocator.dupe(u8, rule.id);
    errdefer allocator.free(id);
    try collected.chords.put(key, id);
}

test "editor default keybindings match the checked-in manifest" {
    const allocator = std.testing.allocator;
    const actual = try generate(allocator);
    defer allocator.free(actual);

    const update = std.c.getenv("MINECODE_UPDATE_KEYBINDINGS") != null;
    if (update) {
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = manifest_path, .data = actual });
        return;
    }

    const expected = std.Io.Dir.cwd().readFileAlloc(std.testing.io, manifest_path, allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("missing {s}; run with MINECODE_UPDATE_KEYBINDINGS=1\n", .{manifest_path});
            return error.MissingDefaultKeybindingsManifest;
        },
        else => return err,
    };
    defer allocator.free(expected);

    var actual_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, actual, "\n"), '\n');
    var expected_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, expected, "\r\n"), '\n');
    var line_number: usize = 1;
    while (true) {
        const actual_line = if (actual_lines.next()) |line| std.mem.trimEnd(u8, line, "\r") else null;
        const expected_line = if (expected_lines.next()) |line| std.mem.trimEnd(u8, line, "\r") else null;
        if (actual_line == null and expected_line == null) break;
        if (actual_line == null or expected_line == null or !std.mem.eql(u8, actual_line.?, expected_line.?)) {
            std.debug.print(
                "default keybindings differ at line {d}\n  expected: {s}\n  actual:   {s}\n" ++
                    "run with MINECODE_UPDATE_KEYBINDINGS=1 and review the diff\n",
                .{
                    line_number,
                    expected_line orelse "<end>",
                    actual_line orelse "<end>",
                },
            );
            return error.DefaultKeybindingsMismatch;
        }
        line_number += 1;
    }
}

test "editor default keybindings have no duplicate chords" {
    try expectNoConflicts(std.testing.allocator);
}
