// Port of the problem matcher model and registry from
// `src/vs/workbench/contrib/tasks/common/problemMatcher.ts`.
//
// Built-in, inline and extension-contributed single-line, multi-line and
// background watching pattern sequences are supported, including `applyTo`
// open/closed-document filters.
const std = @import("std");
const RegExp = @import("../../../../../support/regexp.zig").RegExp;
const markers = @import("../../../../platform/markers/common/markers.zig");
const tasks = @import("tasks.zig");
const manager = @import("../../../services/extensions/common/extensionHostManager.zig");

/// One additional line in a multi-line matcher. Groups left absent are
/// inherited from the first line/previous pattern.
pub const Pattern = struct {
    regexp: RegExp,
    file_group: ?usize = null,
    line_group: ?usize = null,
    column_group: ?usize = null,
    end_line_group: ?usize = null,
    end_column_group: ?usize = null,
    severity_group: ?usize = null,
    code_group: ?usize = null,
    message_group: ?usize = null,
    location_group: ?usize = null,
};

pub const ApplyTo = enum { all, open, closed };

pub const BackgroundPatterns = struct {
    begins: RegExp,
    ends: RegExp,
};

pub const ProblemMatcher = struct {
    name: []const u8,
    owner: []const u8,
    source: []const u8,
    regexp: RegExp,
    additional_patterns: []const Pattern = &.{},
    background: ?BackgroundPatterns = null,
    apply_to: ApplyTo = .all,
    file_group: usize = 1,
    line_group: usize = 2,
    column_group: usize = 3,
    end_line_group: usize = 0,
    end_column_group: usize = 0,
    severity_group: usize = 0,
    code_group: usize = 0,
    message_group: usize = 0,
    location_group: usize = 0,
    default_severity: u32 = markers.MarkerSeverity.Error,
    absolute_file: bool = false,
    file_prefix: ?[]const u8 = null,

    pub fn microsoftCompiler() !ProblemMatcher {
        return .{
            .name = "$msCompile",
            .owner = "msCompile",
            .source = "cpp",
            .regexp = try RegExp.init("^\\s*(?:\\s*\\d+>)?(\\S.*?)(?:\\((\\d+|\\d+,\\d+|\\d+,\\d+,\\d+,\\d+)\\))?\\s*:\\s+(?:(\\S+)\\s+)?((?:fatal +)?error|warning|info)\\s+(\\w+\\d+)?\\s*:\\s*(.*)$", .{}),
            // msCompile uses one location capture (2) and derives line/column.
            .file_group = 1,
            .line_group = 0,
            .column_group = 0,
            .severity_group = 4,
            .code_group = 5,
            .message_group = 6,
            .absolute_file = true,
        };
    }

    /// Upstream `$tsc`: `file(line,col): error TS1234: message`.
    pub fn typescript() !ProblemMatcher {
        return .{
            .name = "$tsc",
            .owner = "typescript",
            .source = "ts",
            .regexp = try RegExp.init("^(\\S.*?)\\((\\d+),(\\d+)\\):\\s+(error|warning|info)\\s+(TS\\d+)?\\s*:\\s*(.*)$", .{}),
            .file_group = 1,
            .line_group = 2,
            .column_group = 3,
            .severity_group = 4,
            .code_group = 5,
            .message_group = 6,
            .absolute_file = true,
        };
    }

    /// TypeScript watch output adds the same location prefix and uses the
    /// per-file diagnostic lines; reuse the single-line pattern.
    pub fn typescriptWatch() !ProblemMatcher {
        var matcher = try typescript();
        matcher.name = "$tsc-watch";
        var begins = try RegExp.init("^.*Starting compilation in watch mode", .{});
        const ends = RegExp.init("^.*Found \\d+ errors?", .{}) catch |err| {
            begins.deinit();
            return err;
        };
        matcher.background = .{ .begins = begins, .ends = ends };
        return matcher;
    }

    /// Upstream `$go`: `file.go:line:col: message`.
    pub fn go() !ProblemMatcher {
        return .{
            .name = "$go",
            .owner = "go",
            .source = "go",
            .regexp = try RegExp.init("^(\\S.*?):(\\d+):(\\d+)?\\s*:\\s*(.*)$", .{}),
            .file_group = 1,
            .line_group = 2,
            .column_group = 3,
            .message_group = 4,
            .default_severity = markers.MarkerSeverity.Error,
        };
    }

    /// Upstream `$gcc`: `file:line:col: error: message`.
    pub fn gcc() !ProblemMatcher {
        return .{
            .name = "$gcc",
            .owner = "cpp",
            .source = "cpp",
            .regexp = try RegExp.init("^(.+?):(\\d+):(\\d+):\\s+(error|warning|note):\\s+(.*)$", .{}),
            .file_group = 1,
            .line_group = 2,
            .column_group = 3,
            .severity_group = 4,
            .message_group = 5,
        };
    }

    /// Upstream `$jshint`: `file: line 1, col 2, Error - message`.
    pub fn jshint() !ProblemMatcher {
        return .{
            .name = "$jshint",
            .owner = "jshint",
            .source = "jshint",
            .regexp = try RegExp.init("^(.+?):\\s+line (\\d+), col (\\d+),\\s+(Error|Warning)\\s+-\\s+(.*)$", .{}),
            .file_group = 1,
            .line_group = 2,
            .column_group = 3,
            .severity_group = 4,
            .message_group = 5,
            .absolute_file = true,
        };
    }

    /// Upstream `$lessc`: `file.less(line) error: message`.
    pub fn lessCompile() !ProblemMatcher {
        return .{
            .name = "$lessc",
            .owner = "lessCompile",
            .source = "less",
            .regexp = try RegExp.init("^(.+?)\\((\\d+)\\)\\s+(error|warning):\\s+(.*)$", .{}),
            .file_group = 1,
            .line_group = 2,
            .column_group = 0,
            .severity_group = 3,
            .message_group = 4,
            .absolute_file = true,
            .default_severity = markers.MarkerSeverity.Error,
        };
    }

    pub fn deinit(self: *ProblemMatcher) void {
        self.regexp.deinit();
        for (self.additional_patterns) |*pattern| pattern.regexp.deinit();
        if (self.background) |*background| {
            background.begins.deinit();
            background.ends.deinit();
        }
    }

    pub fn lineCount(self: *const ProblemMatcher) usize {
        return 1 + self.additional_patterns.len;
    }

    /// Looks up a built-in matcher by its task name (with or without the
    /// leading `$`). Returns a fresh regexp owned by the caller.
    pub fn forName(name: []const u8) !?ProblemMatcher {
        const plain = if (name.len > 0 and name[0] == '$') name[1..] else name;
        if (std.mem.eql(u8, plain, "msCompile")) return try microsoftCompiler();
        if (std.mem.eql(u8, plain, "tsc")) return try typescript();
        if (std.mem.eql(u8, plain, "tsc-watch")) return try typescriptWatch();
        if (std.mem.eql(u8, plain, "go")) return try go();
        if (std.mem.eql(u8, plain, "gcc")) return try gcc();
        if (std.mem.eql(u8, plain, "jshint")) return try jshint();
        if (std.mem.eql(u8, plain, "lessc")) return try lessCompile();
        return null;
    }

    /// Matches a multi-line diagnostic block. Additional patterns apply in
    /// order to the following lines and only override the groups they declare.
    pub fn matchLines(self: *const ProblemMatcher, a: std.mem.Allocator, lines: []const []const u8, folder: ?[]const u8) !?markers.ResourceMarker {
        if (self.additional_patterns.len == 0) {
            if (lines.len == 0) return null;
            return self.match(a, lines[0], folder);
        }
        if (lines.len < self.lineCount()) return null;
        const first = self.regexp.search(lines[0]) orelse return null;
        defer first.deinit();
        var filename = first.groupNOrNull(self.file_group) orelse return null;
        const first_location = if (self.location_group != 0) parseLocation(first, self.location_group) else null;
        var start_line: u32 = if (self.line_group != 0) blk: {
            const value = first.groupNOrNull(self.line_group) orelse break :blk 1;
            break :blk std.fmt.parseInt(u32, value, 10) catch 1;
        } else if (first_location) |location| location.line else 1;
        var start_column: u32 = if (self.column_group != 0) blk: {
            const value = first.groupNOrNull(self.column_group) orelse break :blk 1;
            break :blk std.fmt.parseInt(u32, value, 10) catch 1;
        } else if (first_location) |location| location.column else 1;
        var end_line = start_line;
        var end_column = start_column;
        var severity = if (self.severity_group != 0) severityOf(first.groupNOrNull(self.severity_group)) else self.default_severity;
        var code = if (self.code_group != 0) first.groupNOrNull(self.code_group) else null;
        var message = first.groupNOrNull(self.message_group) orelse "";
        for (self.additional_patterns, 1..) |pattern, index| {
            const matched = pattern.regexp.search(lines[index]) orelse return null;
            defer matched.deinit();
            if (pattern.file_group) |group| if (matched.groupNOrNull(group)) |value| {
                filename = value;
            };
            if (pattern.location_group) |group| if (parseLocation(matched, group)) |location| {
                start_line = location.line;
                start_column = location.column;
                if (location.end_line) |value| end_line = value;
                if (location.end_column) |value| end_column = value;
            };
            if (pattern.line_group) |group| if (matched.groupNOrNull(group)) |value| {
                start_line = std.fmt.parseInt(u32, value, 10) catch start_line;
            };
            if (pattern.column_group) |group| if (matched.groupNOrNull(group)) |value| {
                start_column = std.fmt.parseInt(u32, value, 10) catch start_column;
            };
            if (pattern.end_line_group) |group| if (matched.groupNOrNull(group)) |value| {
                end_line = std.fmt.parseInt(u32, value, 10) catch start_line;
            };
            if (pattern.end_column_group) |group| if (matched.groupNOrNull(group)) |value| {
                end_column = std.fmt.parseInt(u32, value, 10) catch start_column;
            };
            if (pattern.severity_group) |group| severity = severityOf(matched.groupNOrNull(group));
            if (pattern.code_group) |group| if (matched.groupNOrNull(group)) |value| {
                code = value;
            };
            if (pattern.message_group) |group| if (matched.groupNOrNull(group)) |value| {
                message = value;
            };
        }
        if (message.len == 0) return null;
        if (end_line == start_line and end_column == start_column) {
            end_line = start_line;
            end_column = start_column;
        }
        const path = try resolvePath(a, self.file_prefix, folder, filename);
        return .{
            .resource = .{ .scheme = "file", .path = path },
            .marker = .{
                .source = self.source,
                .message = try a.dupe(u8, message),
                .code = if (code) |value| try a.dupe(u8, value) else null,
                .severity = severity,
                .start_line_number = start_line,
                .start_column = start_column,
                .end_line_number = end_line,
                .end_column = end_column,
            },
        };
    }

    pub fn match(self: *const ProblemMatcher, a: std.mem.Allocator, line: []const u8, folder: ?[]const u8) !?markers.ResourceMarker {
        const matched = self.regexp.search(line) orelse return null;
        defer matched.deinit();
        const filename = matched.groupNOrNull(self.file_group) orelse return null;
        const location_value = if (self.location_group != 0) parseLocation(matched, self.location_group) else null;
        var start_line: u32 = if (self.line_group != 0) blk: {
            const value = matched.groupNOrNull(self.line_group) orelse break :blk 1;
            break :blk std.fmt.parseInt(u32, value, 10) catch 1;
        } else if (location_value) |location| location.line else 1;
        var start_column: u32 = if (self.column_group != 0) blk: {
            const value = matched.groupNOrNull(self.column_group) orelse break :blk 1;
            break :blk std.fmt.parseInt(u32, value, 10) catch 1;
        } else if (location_value) |location| location.column else 1;
        var end_line: u32 = if (self.end_line_group != 0) blk: {
            const value = matched.groupNOrNull(self.end_line_group) orelse break :blk start_line;
            break :blk std.fmt.parseInt(u32, value, 10) catch start_line;
        } else start_line;
        var end_column: u32 = if (self.end_column_group != 0) blk: {
            const value = matched.groupNOrNull(self.end_column_group) orelse break :blk start_column;
            break :blk std.fmt.parseInt(u32, value, 10) catch start_column;
        } else start_column;
        if (location_value) |location| {
            if (location.end_line) |end| end_line = end;
            if (location.end_column) |end| end_column = end;
        }
        // msCompile's location capture can carry start and end coordinates.
        if (std.mem.eql(u8, self.name, "$msCompile")) {
            if (parseLocation(matched, 2)) |location| {
                start_line = location.line;
                start_column = location.column;
                end_line = location.end_line orelse start_line;
                end_column = location.end_column orelse start_column;
            }
        }
        const severity = if (self.severity_group != 0) blk: {
            const value = matched.groupNOrNull(self.severity_group) orelse break :blk self.default_severity;
            break :blk if (std.ascii.eqlIgnoreCase(value, "warning")) markers.MarkerSeverity.Warning else if (std.ascii.eqlIgnoreCase(value, "info") or std.ascii.eqlIgnoreCase(value, "note")) markers.MarkerSeverity.Info else markers.MarkerSeverity.Error;
        } else self.default_severity;
        const code = if (self.code_group != 0) matched.groupNOrNull(self.code_group) else null;
        const message = matched.groupNOrNull(self.message_group) orelse "";
        if (message.len == 0) return null;
        const path = try resolvePath(a, self.file_prefix, folder, filename);
        return .{
            .resource = .{ .scheme = "file", .path = path },
            .marker = .{
                .source = self.source,
                .message = try a.dupe(u8, message),
                .code = if (code) |value| try a.dupe(u8, value) else null,
                .severity = severity,
                .start_line_number = start_line,
                .start_column = start_column,
                .end_line_number = end_line,
                .end_column = end_column,
            },
        };
    }
};

fn severityOf(value: ?[]const u8) u32 {
    const text = value orelse return markers.MarkerSeverity.Error;
    return if (std.ascii.eqlIgnoreCase(text, "warning")) markers.MarkerSeverity.Warning else if (std.ascii.eqlIgnoreCase(text, "info") or std.ascii.eqlIgnoreCase(text, "note")) markers.MarkerSeverity.Info else markers.MarkerSeverity.Error;
}

fn resolvePath(a: std.mem.Allocator, prefix: ?[]const u8, folder: ?[]const u8, filename: []const u8) ![]const u8 {
    return if (std.fs.path.isAbsolute(filename))
        std.fs.path.resolve(a, &.{filename})
    else if (prefix) |value|
        std.fs.path.resolve(a, &.{ value, filename })
    else if (folder) |root|
        std.fs.path.resolve(a, &.{ root, filename })
    else
        std.fs.path.resolve(a, &.{ std.fs.path.sep_str, filename });
}

const Location = struct {
    line: u32,
    column: u32,
    end_line: ?u32 = null,
    end_column: ?u32 = null,
};

/// A location capture is `line`, `line,col`, or
/// `line,col,endLine,endCol` (msCompile and custom patterns).
fn parseLocation(matched: @import("../../../../../support/regexp.zig").SearchResult, group: usize) ?Location {
    const location = matched.groupNOrNull(group) orelse return null;
    var parts = std.mem.splitScalar(u8, location, ',');
    const line = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    const column = if (parts.next()) |part| std.fmt.parseInt(u32, part, 10) catch 1 else 1;
    var result: Location = .{ .line = line, .column = column };
    if (parts.next()) |part| {
        if (std.fmt.parseInt(u32, part, 10)) |end_line| {
            result.end_line = end_line;
            if (parts.next()) |end_part| result.end_column = std.fmt.parseInt(u32, end_part, 10) catch column;
        } else |_| {}
    }
    return result;
}

/// Maps a task's configured problem matcher names or inline matcher objects.
/// Extension-contributed matchers are resolved from the current host
/// descriptions before the built-in registry. The first recognized matcher is
/// returned for single-collector callers; `collectorsForTask` attaches all.
pub fn matcherForTask(a: std.mem.Allocator, task: std.json.Value, extensions: []const manager.ExtensionDescription) !?ProblemMatcher {
    const list = tasks.field(task, "problemMatchers");
    if (list != .array) return null;
    const folder = workspaceFolder(task);
    for (list.array.items) |entry| {
        if (try matcherForEntry(a, entry, extensions, folder)) |matcher| return matcher;
    }
    return null;
}

/// Resolves one configured matcher entry (name or inline object).
pub fn matcherForEntry(a: std.mem.Allocator, entry: std.json.Value, extensions: []const manager.ExtensionDescription, folder: ?[]const u8) !?ProblemMatcher {
    if (entry == .string) {
        if (try fromExtensions(a, entry.string, extensions, folder)) |matcher| return matcher;
        if (try ProblemMatcher.forName(entry.string)) |matcher| return matcher;
    } else if (entry == .object) {
        if (try fromObject(a, entry, folder)) |matcher| return matcher;
    }
    return null;
}

/// Looks up a matcher contributed by an extension's `problemMatchers`
/// extension point, resolving string `pattern` references against the same
/// extension's `problemPatterns`.
pub fn fromExtensions(a: std.mem.Allocator, name: []const u8, extensions: []const manager.ExtensionDescription, folder: ?[]const u8) !?ProblemMatcher {
    const plain = if (name.len > 0 and name[0] == '$') name[1..] else name;
    for (extensions) |extension| {
        const contributes = tasks.field(extension.manifest, "contributes");
        if (contributes != .object) continue;
        const matchers = tasks.field(contributes, "problemMatchers");
        if (matchers != .array) continue;
        for (matchers.array.items) |candidate| {
            if (candidate != .object) continue;
            const candidate_name = tasks.string(candidate, "name") orelse continue;
            if (!std.mem.eql(u8, candidate_name, plain)) continue;
            const cloned = try cloneValue(a, candidate);
            var matcher = cloned;
            const pattern_value = tasks.field(matcher, "pattern");
            if (pattern_value == .string) {
                if (findContributedPattern(contributes, pattern_value.string)) |pattern| {
                    try matcher.object.put(a, "pattern", try cloneValue(a, pattern));
                }
            } else if (pattern_value == .array) {
                var patterns = std.json.Array.init(a);
                for (pattern_value.array.items) |entry| {
                    if (entry == .string) {
                        if (findContributedPattern(contributes, entry.string)) |pattern| {
                            try patterns.append(try cloneValue(a, pattern));
                        }
                    } else {
                        try patterns.append(entry);
                    }
                }
                try matcher.object.put(a, "pattern", .{ .array = patterns });
            }
            if (matcher.object.getPtr("background")) |background| {
                if (background.* == .object) {
                    for ([_][]const u8{ "beginsPattern", "endsPattern" }) |key| {
                        const value = tasks.field(background.*, key);
                        if (value == .string) {
                            if (findContributedPattern(contributes, value.string)) |pattern| {
                                try background.object.put(a, key, try cloneValue(a, pattern));
                            }
                        }
                    }
                }
            }
            return try fromObject(a, matcher, folder);
        }
    }
    return null;
}

fn findContributedPattern(contributes: std.json.Value, name: []const u8) ?std.json.Value {
    const patterns = tasks.field(contributes, "problemPatterns");
    if (patterns != .array) return null;
    for (patterns.array.items) |pattern| {
        if (pattern != .object) continue;
        const pattern_name = tasks.string(pattern, "name") orelse continue;
        if (std.mem.eql(u8, pattern_name, name)) return pattern;
    }
    return null;
}

fn cloneValue(a: std.mem.Allocator, value: std.json.Value) !std.json.Value {
    const raw = try std.json.Stringify.valueAlloc(a, value, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
}

/// Parses an inline `problemMatcher` object, including multi-line pattern
/// arrays. Background watching begin/end patterns remain separate.
pub fn fromObject(a: std.mem.Allocator, value: std.json.Value, folder: ?[]const u8) !?ProblemMatcher {
    if (value != .object) return null;
    const pattern_value = tasks.field(value, "pattern");
    const pattern = switch (pattern_value) {
        .object => pattern_value,
        .array => if (pattern_value.array.items.len > 0) pattern_value.array.items[0] else return null,
        else => return null,
    };
    if (pattern != .object) return null;
    const regexp_text = tasks.string(pattern, "regexp") orelse return null;
    const regexp = RegExp.init(regexp_text, .{}) catch return null;
    const pattern_kind = tasks.string(pattern, "kind") orelse "location";
    const file_group = intField(pattern, "file") orelse 1;
    const message_group = intField(pattern, "message") orelse 0;
    const location_group = intField(pattern, "location") orelse 0;
    const line_group = if (location_group != 0 or std.mem.eql(u8, pattern_kind, "file")) 0 else intField(pattern, "line") orelse 2;
    const column_group = if (location_group != 0 or std.mem.eql(u8, pattern_kind, "file")) 0 else intField(pattern, "column") orelse 3;
    const severity_group = intField(pattern, "severity") orelse 0;
    const code_group = intField(pattern, "code") orelse 0;
    const severity_text = tasks.string(value, "severity") orelse "error";
    const owner = tasks.string(value, "owner") orelse "custom";
    const source = tasks.string(value, "source") orelse owner;
    const prefix_text = tasks.string(value, "filePrefix");
    const prefix = if (prefix_text) |text| try resolvePrefix(a, text, folder) else null;
    const apply_to = if (tasks.string(value, "applyTo")) |text|
        (if (std.mem.eql(u8, text, "openDocuments")) ApplyTo.open else if (std.mem.eql(u8, text, "closedDocuments")) ApplyTo.closed else ApplyTo.all)
    else
        ApplyTo.all;
    var matcher: ProblemMatcher = .{
        .name = owner,
        .owner = try a.dupe(u8, owner),
        .source = try a.dupe(u8, source),
        .regexp = regexp,
        .file_group = file_group,
        .line_group = line_group,
        .column_group = column_group,
        .location_group = location_group,
        .severity_group = severity_group,
        .code_group = code_group,
        .message_group = message_group,
        .default_severity = severityFrom(severity_text),
        .absolute_file = true,
        .file_prefix = prefix,
        .apply_to = apply_to,
    };
    if (pattern_value == .array and pattern_value.array.items.len > 1) {
        const additional = try a.alloc(Pattern, pattern_value.array.items.len - 1);
        for (pattern_value.array.items[1..], additional, 0..) |entry, *target, index| {
            target.* = (try parseAdditionalPattern(entry)) orelse {
                for (additional[0..index]) |*parsed| parsed.regexp.deinit();
                matcher.regexp.deinit();
                return null;
            };
        }
        matcher.additional_patterns = additional;
    }
    if (tasks.field(value, "background") != .null) {
        matcher.background = try parseBackground(tasks.field(value, "background"));
    }
    return matcher;
}

fn parseBackground(value: std.json.Value) !?BackgroundPatterns {
    if (value != .object) return null;
    const begins_text = backgroundRegexp(tasks.field(value, "beginsPattern")) orelse return null;
    const ends_text = backgroundRegexp(tasks.field(value, "endsPattern")) orelse return null;
    var begins = RegExp.init(begins_text, .{}) catch return null;
    const ends = RegExp.init(ends_text, .{}) catch {
        begins.deinit();
        return null;
    };
    return .{ .begins = begins, .ends = ends };
}

fn backgroundRegexp(value: std.json.Value) ?[]const u8 {
    if (value == .string) return value.string;
    if (value == .object) return tasks.string(value, "regexp");
    return null;
}

fn parseAdditionalPattern(value: std.json.Value) !?Pattern {
    if (value != .object) return null;
    const regexp_text = tasks.string(value, "regexp") orelse return null;
    const regexp = RegExp.init(regexp_text, .{}) catch return null;
    const kind = tasks.string(value, "kind") orelse "location";
    return .{
        .regexp = regexp,
        .file_group = intField(value, "file"),
        .line_group = if (std.mem.eql(u8, kind, "file")) null else intField(value, "line"),
        .column_group = if (std.mem.eql(u8, kind, "file")) null else intField(value, "column"),
        .end_line_group = intField(value, "endLine"),
        .end_column_group = intField(value, "endColumn"),
        .severity_group = intField(value, "severity"),
        .code_group = intField(value, "code"),
        .message_group = intField(value, "message"),
        .location_group = intField(value, "location"),
    };
}

fn intField(object: std.json.Value, key: []const u8) ?usize {
    const value = tasks.field(object, key);
    return if (value == .integer and value.integer >= 0) std.math.cast(usize, value.integer) else null;
}

fn severityFrom(value: []const u8) u32 {
    if (std.ascii.eqlIgnoreCase(value, "warning")) return markers.MarkerSeverity.Warning;
    if (std.ascii.eqlIgnoreCase(value, "info")) return markers.MarkerSeverity.Info;
    return markers.MarkerSeverity.Error;
}

fn resolvePrefix(a: std.mem.Allocator, text: []const u8, folder: ?[]const u8) ![]const u8 {
    var result = try a.dupe(u8, text);
    if (folder) |root| {
        result = try std.mem.replaceOwned(u8, a, result, "${workspaceFolder}", root);
        result = try std.mem.replaceOwned(u8, a, result, "${workspaceFolderBasename}", std.fs.path.basename(root));
    }
    return result;
}

/// Extracts the workspace folder path from a task source scope for relative
/// file-location matchers.
pub fn workspaceFolder(task: std.json.Value) ?[]const u8 {
    const scope = tasks.field(tasks.field(task, "source"), "scope");
    if (scope == .string) return scope.string;
    if (scope == .object) return tasks.string(scope, "path");
    return null;
}

test "ProblemMatcher: built-in names and tsc diagnostics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var matcher = (try ProblemMatcher.forName("$tsc")).?;
    defer matcher.deinit();
    const result = (try matcher.match(arena.allocator(), "/workspace/src/app.ts(3,7): error TS2322: Type mismatch", "/workspace")) orelse return error.MissingMatch;
    try std.testing.expectEqualStrings("Type mismatch", result.marker.message);
    try std.testing.expectEqual(@as(u32, 3), result.marker.start_line_number);
    try std.testing.expectEqual(@as(u32, 7), result.marker.start_column);
    try std.testing.expectEqualStrings("TS2322", result.marker.code.?);
    try std.testing.expectEqual(markers.MarkerSeverity.Error, result.marker.severity);

    var go_matcher = (try ProblemMatcher.forName("go")).?;
    defer go_matcher.deinit();
    const go_result = (try go_matcher.match(arena.allocator(), "main.go:12:4: undefined: answer", "/workspace")) orelse return error.MissingMatch;
    try std.testing.expectEqualStrings("undefined: answer", go_result.marker.message);
    try std.testing.expectEqual(@as(u32, 12), go_result.marker.start_line_number);
    try std.testing.expectEqual(@as(u32, 4), go_result.marker.start_column);
}

test "ProblemMatcher: inline single-line pattern maps captures and prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"owner":"fixture","source":"fixture","severity":"warning","filePrefix":"${workspaceFolder}",
        \\ "pattern":{"regexp":"^(.+?):(\\d+):(\\d+):\\s+(.+)$","file":1,"line":2,"column":3,"message":4}}
    , .{});
    var matcher = (try fromObject(a, value, "/workspace")) orelse return error.MissingMatcher;
    defer matcher.deinit();
    const result = (try matcher.match(a, "src/app.zig:4:9: custom warning", "/workspace")) orelse return error.MissingMatch;
    try std.testing.expectEqualStrings("custom warning", result.marker.message);
    try std.testing.expectEqualStrings("fixture", result.marker.source.?);
    try std.testing.expectEqual(@as(u32, 4), result.marker.start_line_number);
    try std.testing.expectEqual(@as(u32, 9), result.marker.start_column);
    try std.testing.expectEqual(markers.MarkerSeverity.Warning, result.marker.severity);
    try std.testing.expectEqualStrings(try std.fs.path.resolve(a, &.{ "/workspace", "src/app.zig" }), result.resource.path);
}

test "ProblemMatcher: extension-contributed matcher resolves a named pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\{"contributes":{"problemPatterns":[{"name":"fixturePattern","regexp":"^(.+):(\\d+): (.+)$","file":1,"line":2,"message":3}],
        \\ "problemMatchers":[{"name":"fixtureMatcher","owner":"fixture","source":"fix","pattern":"fixturePattern"}]}}
    , .{});
    defer parsed.deinit();
    const extensions = [_]manager.ExtensionDescription{.{
        .path = "/ext",
        .parsed = parsed,
        .manifest = parsed.value,
        .identifier = "fixture",
        .activation_events = &.{},
    }};
    const task = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"problemMatchers":["$fixtureMatcher"],"source":{"scope":{"path":"/workspace"}}}
    , .{});
    var matcher = (try matcherForTask(a, task, &extensions)) orelse return error.MissingMatcher;
    defer matcher.deinit();
    try std.testing.expectEqualStrings("fixture", matcher.owner);
    const result = (try matcher.match(a, "src/file.zig:7: custom issue", "/workspace")) orelse return error.MissingMatch;
    try std.testing.expectEqualStrings("custom issue", result.marker.message);
    try std.testing.expectEqual(@as(u32, 7), result.marker.start_line_number);
}

test "ProblemMatcher: multi-line patterns merge file and location lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"owner":"multi","pattern":[
        \\ {"regexp":"^File: (.+)$","file":1},
        \\ {"regexp":"^Line: (\\d+):(\\d+): (warning|error): (.+)$","line":1,"column":2,"severity":3,"message":4}]}
    , .{});
    var matcher = (try fromObject(a, value, "/workspace")) orelse return error.MissingMatcher;
    defer matcher.deinit();
    try std.testing.expectEqual(@as(usize, 2), matcher.lineCount());
    const result = (try matcher.matchLines(a, &.{ "File: src/app.zig", "Line: 5:2: warning: multi line issue" }, "/workspace")) orelse return error.MissingMatch;
    try std.testing.expectEqualStrings("multi line issue", result.marker.message);
    try std.testing.expectEqual(@as(u32, 5), result.marker.start_line_number);
    try std.testing.expectEqual(@as(u32, 2), result.marker.start_column);
    try std.testing.expectEqual(markers.MarkerSeverity.Warning, result.marker.severity);
    try std.testing.expectEqualStrings(try std.fs.path.resolve(a, &.{ "/workspace", "src/app.zig" }), result.resource.path);
}
