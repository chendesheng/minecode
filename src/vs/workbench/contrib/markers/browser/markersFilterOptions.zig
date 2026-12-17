// Port of `src/vs/workbench/contrib/markers/browser/markersFilterOptions.ts`.
//
// Terminal adaptation: files-exclude configuration and URI identity/glob
// matcher trees remain outside this slice. The portable filter keeps the
// upstream text/source/severity fields and glob parsing for include/exclude
// patterns; `filterMarkers` mirrors MarkersTable.reset's row selection and
// metadata collection.

const std = @import("std");
const Allocator = std.mem.Allocator;
const markers = @import("../../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const filters = @import("../../../../base/common/filters.zig");
const glob = @import("../../../../base/common/glob.zig");
const model_mod = @import("./markersModel.zig");

pub const TextFilter = struct {
    text: []const u8,
    negate: bool,
};

pub const FilesExcludeRoot = struct {
    root: []const u8,
    value: ?*const std.json.Value = null,
};

pub const SiblingQuery = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque, path: []const u8, name: []const u8) bool,
};

const CompiledFilesExcludeRoot = struct {
    root: []const u8,
    parsed: glob.ParsedExcludeExpression,
};

pub const FileLabel = union(enum) {
    tree,
    table: ?@import("../../../../platform/label/common/label.zig").ILabelService,
};

pub const FilterOptions = struct {
    arena: std.heap.ArenaAllocator,
    allocator: Allocator,
    show_warnings: bool,
    show_errors: bool,
    show_infos: bool,
    text_filter: TextFilter,
    include_source_filters: []const []const u8,
    exclude_source_filters: []const []const u8,
    include_patterns: []const []const u8,
    exclude_patterns: []const []const u8,
    files_exclude: ?glob.ParsedExcludeExpression = null,
    files_exclude_roots: []const CompiledFilesExcludeRoot = &.{},
    sibling_query: ?SiblingQuery = null,

    pub fn init(
        allocator: Allocator,
        filter_text: []const u8,
        show_warnings: bool,
        show_errors: bool,
        show_infos: bool,
    ) !FilterOptions {
        return initWithFilesExclude(allocator, filter_text, show_warnings, show_errors, show_infos, null);
    }

    pub fn initWithFilesExclude(
        allocator: Allocator,
        filter_text: []const u8,
        show_warnings: bool,
        show_errors: bool,
        show_infos: bool,
        files_exclude_value: ?*const std.json.Value,
    ) !FilterOptions {
        return initWithFilesExcludeRoots(allocator, filter_text, show_warnings, show_errors, show_infos, files_exclude_value, &.{}, null);
    }

    pub fn initWithFilesExcludeRoots(
        allocator: Allocator,
        filter_text: []const u8,
        show_warnings: bool,
        show_errors: bool,
        show_infos: bool,
        files_exclude_value: ?*const std.json.Value,
        files_exclude_roots: []const FilesExcludeRoot,
        sibling_query: ?SiblingQuery,
    ) !FilterOptions {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const trimmed = std.mem.trim(u8, filter_text, " \t\r\n");
        var remaining: std.ArrayList(u8) = .empty;
        var include_sources: std.ArrayList([]const u8) = .empty;
        var exclude_sources: std.ArrayList([]const u8) = .empty;

        var cursor: usize = 0;
        while (findSourceFilter(trimmed, cursor)) |source_start| {
            const negated = source_start > 0 and trimmed[source_start - 1] == '!';
            const remove_start = if (negated) source_start - 1 else source_start;
            const value_start = source_start + "@source:".len;
            if (value_start >= trimmed.len) break;
            var value_end = value_start;
            if (trimmed[value_start] == '"') {
                value_end = value_start + 1;
                while (value_end < trimmed.len and trimmed[value_end] != '"') value_end += 1;
                if (value_end >= trimmed.len) break;
                try includeOrExcludeSource(a, &include_sources, &exclude_sources, trimmed[value_start + 1 .. value_end], negated);
                value_end += 1;
            } else {
                while (value_end < trimmed.len and
                    !std.ascii.isWhitespace(trimmed[value_end]) and trimmed[value_end] != ',') value_end += 1;
                if (value_end == value_start) break;
                try includeOrExcludeSource(a, &include_sources, &exclude_sources, trimmed[value_start..value_end], negated);
            }
            try remaining.appendSlice(a, trimmed[cursor..remove_start]);
            cursor = value_end;
            while (cursor < trimmed.len and std.ascii.isWhitespace(trimmed[cursor])) cursor += 1;
        }
        try remaining.appendSlice(a, trimmed[cursor..]);
        const remaining_text = std.mem.trim(u8, remaining.items, " \t\r\n");
        const negate = remaining_text.len > 0 and remaining_text[0] == '!';
        var text = remaining_text;
        if (negate) {
            while (text.len > 0 and text[0] == '!') text = text[1..];
        }
        text = std.mem.trim(u8, text, " \t\r\n");

        var include_patterns: std.ArrayList([]const u8) = .empty;
        var exclude_patterns: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, remaining_text, ',');
        while (parts.next()) |part| {
            const item = std.mem.trim(u8, part, " \t\r\n");
            if (item.len == 0) continue;
            if (item[0] == '!') {
                const pattern = std.mem.trim(u8, item[1..], " \t\r\n");
                if (pattern.len > 0) try exclude_patterns.append(a, try a.dupe(u8, pattern));
            } else {
                try include_patterns.append(a, try a.dupe(u8, item));
            }
        }

        var files_exclude: ?glob.ParsedExcludeExpression = null;
        if (files_exclude_value) |value| {
            const entries = try buildFilesExcludeEntries(a, value);
            files_exclude = try glob.ParsedExcludeExpression.init(allocator, entries, .{});
        }
        errdefer if (files_exclude) |*expression| expression.deinit();

        var compiled_roots: std.ArrayList(CompiledFilesExcludeRoot) = .empty;
        errdefer {
            for (compiled_roots.items) |*entry| entry.parsed.deinit();
            compiled_roots.deinit(a);
        }
        for (files_exclude_roots) |root| {
            const entries = if (root.value) |value| try buildFilesExcludeEntries(a, value) else &.{};
            const path = try a.dupe(u8, root.root);
            try compiled_roots.ensureUnusedCapacity(a, 1);
            const parsed = try glob.ParsedExcludeExpression.init(allocator, entries, .{});
            compiled_roots.appendAssumeCapacity(.{ .root = path, .parsed = parsed });
        }

        // The final text copy can grow the arena. Transfer its state only
        // after every allocation, including the compiled exclusion roots.
        const owned_text = try a.dupe(u8, text);
        return .{
            .arena = arena,
            .allocator = allocator,
            .show_warnings = show_warnings,
            .show_errors = show_errors,
            .show_infos = show_infos,
            .text_filter = .{ .text = owned_text, .negate = negate },
            .include_source_filters = include_sources.items,
            .exclude_source_filters = exclude_sources.items,
            .include_patterns = include_patterns.items,
            .exclude_patterns = exclude_patterns.items,
            .files_exclude = files_exclude,
            .files_exclude_roots = compiled_roots.items,
            .sibling_query = sibling_query,
        };
    }

    pub fn deinit(self: *FilterOptions) void {
        for (self.files_exclude_roots) |entry| {
            var parsed = entry.parsed;
            parsed.deinit();
        }
        if (self.files_exclude) |*expression| expression.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn matchesSourceFilters(self: *const FilterOptions, marker_source: ?[]const u8) bool {
        if (self.include_source_filters.len == 0 and self.exclude_source_filters.len == 0) return true;
        const source = marker_source orelse return self.include_source_filters.len == 0;
        for (self.exclude_source_filters) |excluded| {
            if (std.ascii.eqlIgnoreCase(source, excluded)) return false;
        }
        if (self.include_source_filters.len == 0) return true;
        for (self.include_source_filters) |included| {
            if (std.ascii.eqlIgnoreCase(source, included)) return true;
        }
        return false;
    }

    pub fn matchesExcludePath(self: *const FilterOptions, path: []const u8) bool {
        return matchesPatterns(self.allocator, self.exclude_patterns, path);
    }

    pub fn matchesFilesExcludePath(self: *const FilterOptions, path: []const u8) bool {
        if (self.files_exclude_roots.len > 0) {
            var best_root: ?*const CompiledFilesExcludeRoot = null;
            var best_len: usize = 0;
            for (self.files_exclude_roots) |*entry| {
                if (relativeUnderRoot(path, entry.root)) |_| {
                    if (entry.root.len > best_len) {
                        best_root = entry;
                        best_len = entry.root.len;
                    }
                }
            }
            const root = best_root orelse return false;
            const relative = relativeUnderRoot(path, root.root) orelse return false;
            return self.matchesCompiledExclude(&root.parsed, relative, path);
        }
        if (self.files_exclude) |*expression| return self.matchesCompiledExclude(expression, path, path);
        return false;
    }

    fn matchesCompiledExclude(self: *const FilterOptions, expression: *const glob.ParsedExcludeExpression, relative_path: []const u8, full_path: []const u8) bool {
        const basename = std.fs.path.basename(relative_path);
        if (self.sibling_query) |query| {
            var context = SiblingContext{ .query = query, .path = full_path };
            return expression.matchesWithSiblings(relative_path, basename, .{
                .context = &context,
                .callback = hasSiblingCallback,
            });
        }
        return expression.matches(relative_path, basename);
    }

    pub fn matchesIncludePath(self: *const FilterOptions, path: []const u8) bool {
        return matchesPatterns(self.allocator, self.include_patterns, path);
    }

    fn matchesSeverity(self: *const FilterOptions, severity: u32) bool {
        return (self.show_errors and severity == markers.MarkerSeverity.Error) or
            (self.show_warnings and severity == markers.MarkerSeverity.Warning) or
            (self.show_infos and severity == markers.MarkerSeverity.Info);
    }

    /// Mirrors MarkersTable.reset's row projection. Caller owns the returned
    /// items and must call `MarkerTableItem.deinit` for each.
    pub fn filterMarkers(
        self: *const FilterOptions,
        allocator: Allocator,
        resources: []const *model_mod.ResourceMarkers,
        file_label: FileLabel,
    ) ![]model_mod.MarkerTableItem {
        var scorer: ?filters.FuzzyScorer = null;
        defer if (scorer) |*value| value.deinit();
        var items: std.ArrayList(model_mod.MarkerTableItem) = .empty;
        errdefer {
            for (items.items) |*item| item.deinit(allocator);
            items.deinit(allocator);
        }
        for (resources) |resource| {
            for (resource.markers.items) |marker| {
                if (MarkerService.isUnsupportedScheme(marker.resource.scheme)) continue;
                if (self.matchesExcludePath(marker.resource.path)) continue;
                if (self.matchesFilesExcludePath(marker.resource.path)) continue;
                if (self.matchesIncludePath(marker.resource.path)) {
                    try items.append(allocator, model_mod.MarkerTableItem.init(marker));
                    continue;
                }
                if (!self.matchesSeverity(marker.severity)) continue;
                if (!self.matchesSourceFilters(if (marker.source) |source| source else null)) continue;
                if (self.text_filter.text.len == 0) {
                    try items.append(allocator, model_mod.MarkerTableItem.init(marker));
                    continue;
                }
                var item = model_mod.MarkerTableItem.init(marker);
                errdefer item.deinit(allocator);
                var matched = false;
                const query = self.text_filter.text;
                if (scorer == null and (marker.source != null or marker.code != null or file_label == .tree)) {
                    scorer = try filters.FuzzyScorer.init(allocator);
                }
                if (marker.source) |source| {
                    item.source_matches = (try scorer.?.matchesFuzzy2(query, source)) orelse &.{};
                    matched = matched or item.source_matches.len > 0;
                }
                if (marker.code) |code| {
                    item.code_matches = (try scorer.?.matchesFuzzy2(query, code)) orelse &.{};
                    matched = matched or item.code_matches.len > 0;
                }
                item.message_matches = (try filters.matchesFuzzy(allocator, query, marker.message)) orelse &.{};
                matched = matched or item.message_matches.len > 0;
                // MarkersTable matches the displayed relative URI. The tree
                // matches positive filters on the parent resource basename.
                switch (file_label) {
                    .table => |service| {
                        const label = if (service) |labels| try labels.getUriLabel(allocator, marker.resource.toUri(), .{ .relative = true }) else null;
                        defer if (label) |owned| allocator.free(owned);
                        item.file_matches = (try filters.matchesFuzzy(allocator, query, label orelse marker.resource.path)) orelse &.{};
                    },
                    .tree => if (!self.text_filter.negate) {
                        item.file_matches = (try scorer.?.matchesFuzzy2(query, std.fs.path.basename(marker.resource.path))) orelse &.{};
                    },
                }
                matched = matched or item.file_matches.len > 0;
                if (matched == self.text_filter.negate) {
                    item.deinit(allocator);
                    continue;
                }
                try items.append(allocator, item);
            }
        }
        return try items.toOwnedSlice(allocator);
    }
};

fn relativeUnderRoot(path: []const u8, root_input: []const u8) ?[]const u8 {
    var root = root_input;
    while (root.len > 0 and (root[root.len - 1] == '/' or root[root.len - 1] == '\\')) root = root[0 .. root.len - 1];
    if (root.len == 0) return null;
    if (std.fs.path.isAbsolute(root)) {
        if (path.len < root.len or !pathPrefixMatches(path, root)) return null;
        if (path.len == root.len) return "";
        if (path[root.len] != '/' and path[root.len] != '\\') return null;
        return path[root.len + 1 ..];
    }
    // Relative workspace roots (used by terminal test harnesses) are matched
    // at a directory boundary inside the absolute marker path.
    var search: usize = 1;
    while (search + root.len <= path.len) : (search += 1) {
        if (path[search - 1] != '/' and path[search - 1] != '\\') continue;
        if (!pathPrefixMatches(path[search..], root)) continue;
        const end = search + root.len;
        if (end == path.len) return "";
        if (path[end] == '/' or path[end] == '\\') return path[end + 1 ..];
    }
    return null;
}

fn pathPrefixMatches(text: []const u8, prefix: []const u8) bool {
    for (text[0..prefix.len], prefix) |text_ch, prefix_ch| {
        if (text_ch == prefix_ch) continue;
        if ((text_ch == '/' or text_ch == '\\') and (prefix_ch == '/' or prefix_ch == '\\')) continue;
        return false;
    }
    return true;
}

const SiblingContext = struct {
    query: SiblingQuery,
    path: []const u8,
};

fn hasSiblingCallback(context: *anyopaque, name: []const u8) bool {
    const self: *SiblingContext = @ptrCast(@alignCast(context));
    return self.query.callback(self.query.context, self.path, name);
}

fn buildFilesExcludeEntries(arena: Allocator, value: *const std.json.Value) ![]glob.ExcludeEntry {
    if (value.* != .object) return &.{};
    var entries: std.ArrayList(glob.ExcludeEntry) = .empty;
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        const pattern = try arena.dupe(u8, entry.key_ptr.*);
        switch (entry.value_ptr.*) {
            .bool => |enabled| try entries.append(arena, .{ .pattern = pattern, .enabled = enabled }),
            .object => |clause| {
                const when = if (clause.get("when")) |when_value| switch (when_value) {
                    .string => |text| try arena.dupe(u8, text),
                    else => null,
                } else null;
                try entries.append(arena, .{ .pattern = pattern, .when = when });
            },
            else => {},
        }
    }
    return entries.toOwnedSlice(arena);
}

fn includeOrExcludeSource(
    arena: Allocator,
    includes: *std.ArrayList([]const u8),
    excludes: *std.ArrayList([]const u8),
    source: []const u8,
    negated: bool,
) !void {
    const lowered = try arena.alloc(u8, source.len);
    for (source, 0..) |ch, index| lowered[index] = std.ascii.toLower(ch);
    if (negated) try excludes.append(arena, lowered) else try includes.append(arena, lowered);
}

test "MarkersFilterOptions: files.exclude root matches Windows separators" {
    var exclude = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"**/diag-table.txt\":true}", .{});
    defer exclude.deinit();
    const roots = [_]FilesExcludeRoot{.{ .root = ".zig-cache/tmp/test", .value = &exclude.value }};
    var options = try FilterOptions.initWithFilesExcludeRoots(std.testing.allocator, "", true, true, true, null, &roots, null);
    defer options.deinit();
    try std.testing.expect(options.matchesFilesExcludePath("C:\\work\\.zig-cache\\tmp\\test\\diag-table.txt"));
    try std.testing.expect(!options.matchesFilesExcludePath("C:\\work\\.zig-cache\\tmp\\test\\other.txt"));
}

fn findSourceFilter(text: []const u8, from: usize) ?usize {
    if (text.len < "@source:".len) return null;
    var index = from;
    while (index + "@source:".len <= text.len) : (index += 1) {
        var matched = true;
        for ("@source:", 0..) |ch, offset| {
            if (std.ascii.toLower(text[index + offset]) != std.ascii.toLower(ch)) {
                matched = false;
                break;
            }
        }
        if (matched) return index;
    }
    return null;
}

/// Applies the text-filter include/exclude patterns as upstream's
/// FilterOptions does: a positive pattern is expanded to the two glob forms
/// `**/<pattern>/**` and `**/<pattern>`, while an exclude match wins.
fn matchesPatterns(allocator: Allocator, patterns: []const []const u8, path: []const u8) bool {
    if (patterns.len == 0) return false;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sources: std.ArrayList([]const u8) = .empty;
    for (patterns) |pattern| {
        const prefix = if (pattern.len > 0 and pattern[0] == '.') "*" else "";
        sources.append(a, std.fmt.allocPrint(a, "**/{s}{s}/**", .{ prefix, pattern }) catch return false) catch return false;
        sources.append(a, std.fmt.allocPrint(a, "**/{s}{s}", .{ prefix, pattern }) catch return false) catch return false;
    }
    const expression = glob.Expression.init(a, sources.items, .{}) catch return false;
    return expression.matches(path);
}
