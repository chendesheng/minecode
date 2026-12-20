// Zig adaptation of the workspace text-search service. The editor supplies
// snapshots before the search worker starts. Open editors take precedence
// over disk results, including when their current text has no matches.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const search = @import("search.zig");
const TextQuery = search.TextQuery;
const TextSearchMatch = search.TextSearchMatch;
const RangeLocation = search.RangeLocation;
const SearchFileResult = search.SearchFileResult;
const SearchStep = search.SearchStep;
const SearchMessage = search.SearchMessage;
const FileContentProvider = search.FileContentProvider;
const ISearchJob = search.ISearchJob;
const ISearchService = search.ISearchService;
const glob_module = @import("../../../../base/common/glob.zig");
const glob = glob_module.GlobList;
const ParsedExcludeExpression = glob_module.ParsedExcludeExpression;
const workspace_context = @import("../../../services/workspaces/common/workspaceContextService.zig");
const WorkspaceContextService = workspace_context.WorkspaceContextService;
const text_worker = @import("../node/textSearchWorker.zig");
const text_engine = @import("../node/ripgrepTextSearchEngine.zig");
const TextSearchWorker = text_worker.TextSearchWorker;

pub const MAX_FILE_SIZE: usize = 10 * 1024 * 1024;

pub const SearchService = struct {
    allocator: Allocator,
    io: Io,
    workspace: *WorkspaceContextService,
    provider: FileContentProvider,

    pub fn init(
        allocator: Allocator,
        io: Io,
        workspace: *WorkspaceContextService,
        provider: FileContentProvider,
    ) SearchService {
        return .{
            .allocator = allocator,
            .io = io,
            .workspace = workspace,
            .provider = provider,
        };
    }

    pub fn startTextSearch(self: *SearchService, query: *const TextQuery) !ISearchJob {
        const job = try TextSearchJob.init(self, query);
        return job.interface();
    }

    pub fn interface(self: *SearchService) ISearchService {
        return .{ .context = self, .start_text_search = startTextSearchCallback };
    }
};

fn startTextSearchCallback(context: *anyopaque, query: *const TextQuery) anyerror!ISearchJob {
    const self: *SearchService = @ptrCast(@alignCast(context));
    return self.startTextSearch(query);
}

const TextSearchJob = struct {
    allocator: Allocator,
    io: Io,
    provider: FileContentProvider,
    query: *const TextQuery,
    include_list: glob,
    exclude_list: glob,
    exclude_expression: ?ParsedExcludeExpression = null,
    pattern: text_engine.Pattern,
    snapshots: std.ArrayList(text_worker.Snapshot) = .empty,
    progress: ?search.SearchProgressListener = null,
    open_paths: std.StringHashMap(void),
    seen_paths: std.StringHashMap(void),
    sibling_root: []const u8 = "",
    has_sibling_clauses: bool = false,
    has_exceptions: bool = false,

    worker: ?*TextSearchWorker = null,
    done: bool = false,
    cancelled: bool = false,
    limit_hit: bool = false,
    total_matches: usize = 0,

    fn init(service: *SearchService, query: *const TextQuery) !*TextSearchJob {
        const self = try service.allocator.create(TextSearchJob);
        {
            errdefer service.allocator.destroy(self);
            var include_list = try glob.init(service.allocator, query.include_pattern);
            errdefer include_list.deinit();
            var exclude_list = try glob.init(service.allocator, query.exclude_pattern);
            errdefer exclude_list.deinit();
            self.* = .{
                .allocator = service.allocator,
                .io = service.io,
                .provider = service.provider,
                .query = query,
                .include_list = include_list,
                .exclude_list = exclude_list,
                .pattern = try text_engine.Pattern.init(service.allocator, query),
                .open_paths = std.StringHashMap(void).init(service.allocator),
                .seen_paths = std.StringHashMap(void).init(service.allocator),
            };
        }
        errdefer self.deinit();

        if (query.exclude_entries.len > 0) {
            self.exclude_expression = try ParsedExcludeExpression.init(service.allocator, query.exclude_entries, .{
                .ignore_case = query.ignore_glob_case,
            });
            if (self.exclude_expression) |*expression| {
                self.has_sibling_clauses = expression.sibling_rules.len > 0;
                self.has_exceptions = expression.has_exceptions;
            }
        }
        if (!self.has_exceptions) {
            for (self.exclude_list.rules.items) |rule| {
                if (rule.negated) {
                    self.has_exceptions = true;
                    break;
                }
            }
        }
        try self.snapshotOpenBuffers();
        self.worker = try TextSearchWorker.init(
            service.allocator,
            query,
            &self.pattern,
            self.snapshots.items,
            &self.open_paths,
            self.has_sibling_clauses,
        );
        return self;
    }

    fn interface(self: *TextSearchJob) ISearchJob {
        return .{
            .context = self,
            .set_progress_listener = setProgressListener,
            .step = stepCallback,
            .cancel = cancelCallback,
            .deinit = deinitCallback,
        };
    }

    fn setProgressListener(context: *anyopaque, listener: search.SearchProgressListener) void {
        const self: *TextSearchJob = @ptrCast(@alignCast(context));
        self.progress = listener;
        if (self.worker) |worker| worker.setProgressListener(listener);
    }

    fn stepCallback(context: *anyopaque, allocator: Allocator, max_files: usize) anyerror!SearchStep {
        const self: *TextSearchJob = @ptrCast(@alignCast(context));
        return self.step(allocator, max_files);
    }

    fn cancelCallback(context: *anyopaque) void {
        const self: *TextSearchJob = @ptrCast(@alignCast(context));
        self.cancel();
    }

    fn deinitCallback(context: *anyopaque) void {
        const self: *TextSearchJob = @ptrCast(@alignCast(context));
        self.deinit();
    }

    fn deinit(self: *TextSearchJob) void {
        if (self.worker) |worker| worker.deinit();
        self.pattern.deinit();
        for (self.snapshots.items) |snapshot| {
            self.allocator.free(snapshot.content);
            self.allocator.free(snapshot.path);
        }
        self.snapshots.deinit(self.allocator);
        self.include_list.deinit();
        self.exclude_list.deinit();
        if (self.exclude_expression) |*expression| expression.deinit();
        freeMapKeys(self.allocator, &self.open_paths);
        freeMapKeys(self.allocator, &self.seen_paths);
        self.open_paths.deinit();
        self.seen_paths.deinit();
        self.allocator.destroy(self);
    }

    fn cancel(self: *TextSearchJob) void {
        self.cancelled = true;
        if (self.worker) |worker| worker.cancel();
    }

    fn step(self: *TextSearchJob, allocator: Allocator, max_files: usize) !SearchStep {
        var results: std.ArrayList(SearchFileResult) = .empty;
        errdefer {
            for (results.items) |*result| result.deinit();
            results.deinit(allocator);
        }
        var messages: std.ArrayList(SearchMessage) = .empty;
        errdefer {
            for (messages.items) |message| allocator.free(message.text);
            messages.deinit(allocator);
        }

        if (self.cancelled) {
            self.done = true;
            return .{
                .results = try results.toOwnedSlice(allocator),
                .done = true,
                .limit_hit = self.limit_hit,
                .messages = try messages.toOwnedSlice(allocator),
            };
        }

        if (self.worker) |worker| {
            if (self.progress == null) _ = worker.waitForWork(10);
            const items = try worker.takeBatch(allocator, max_files -| results.items.len);
            defer allocator.free(items);
            for (items) |item_value| {
                var item = item_value;
                defer item.deinit();
                if (self.cancelled or self.limit_hit) continue;
                _ = try self.acceptItem(allocator, &item, &results);
                if (self.limit_hit) worker.cancel();
            }
            if (self.limit_hit) self.done = true;
            if (!self.done and worker.isFinished() and !worker.hasQueued()) {
                self.done = true;
            }
            if (self.done) {
                const worker_messages = try worker.takeMessages(allocator);
                defer self.allocator.free(worker_messages);
                for (worker_messages) |message| try messages.append(allocator, message);
            }
        } else {
            self.done = true;
        }

        if (!self.done and self.worker != null and self.worker.?.hasQueued()) {
            if (self.progress) |listener| listener.notify(listener.context);
        }
        return .{
            .results = try results.toOwnedSlice(allocator),
            .done = self.done,
            .limit_hit = self.limit_hit,
            .messages = try messages.toOwnedSlice(allocator),
        };
    }

    fn acceptItem(
        self: *TextSearchJob,
        allocator: Allocator,
        item: *text_worker.Item,
        results: *std.ArrayList(SearchFileResult),
    ) !bool {
        const folder_index = item.folder_index;
        if (!item.open_buffer and folder_index >= self.query.folder_paths.len) return false;
        const root = if (item.open_buffer) "" else self.query.folder_paths[folder_index];
        const relative = item.file.path;
        const resource = if (item.open_buffer) try self.allocator.dupe(u8, relative) else try std.fs.path.join(self.allocator, &.{ root, relative });
        var resource_owned = true;
        defer if (resource_owned) self.allocator.free(resource);

        if (!item.open_buffer) {
            if (self.open_paths.count() > 0) {
                if (comptime builtin.os.tag == .windows) {
                    const resource_key = try openPathKey(self.allocator, resource);
                    defer self.allocator.free(resource_key);
                    if (self.open_paths.contains(resource_key)) return false;
                } else {
                    if (self.open_paths.contains(resource)) return false;
                }
            }
            if (self.has_exceptions) {
                if (item.exception_run) {
                    if (self.seen_paths.contains(resource)) return false;
                    var excepted = self.excludeListExcepted(relative);
                    if (self.exclude_expression) |*expression| {
                        if (self.isExceptedPath(expression, root, relative)) excepted = true;
                    }
                    if (!excepted) return false;
                    if (!self.matchesInclude(relative)) return false;
                    if (self.isNestedRoot(folder_index, relative)) return false;
                    const key = try self.allocator.dupe(u8, resource);
                    errdefer self.allocator.free(key);
                    try self.seen_paths.put(key, {});
                } else {
                    if (self.has_sibling_clauses) {
                        if (self.exclude_expression) |*expression| {
                            self.sibling_root = root;
                            defer self.sibling_root = "";
                            if (self.excludedByConfig(expression, relative)) return false;
                        }
                    }
                    const excepted = self.excludeListExcepted(relative) or
                        (if (self.exclude_expression) |*expression| self.isExceptedPath(expression, root, relative) else false);
                    if (excepted and !self.seen_paths.contains(resource)) {
                        const key = try self.allocator.dupe(u8, resource);
                        errdefer self.allocator.free(key);
                        try self.seen_paths.put(key, {});
                    }
                }
            } else if (self.has_sibling_clauses) {
                if (self.exclude_expression) |*expression| {
                    self.sibling_root = root;
                    defer self.sibling_root = "";
                    if (self.excludedByConfig(expression, relative)) return false;
                }
            }
        }
        const range_count = countRanges(item.file.matches);
        if (range_count == 0) return false;
        const remaining = if (self.query.max_results > self.total_matches)
            self.query.max_results - self.total_matches
        else
            0;
        if (remaining == 0) {
            self.limit_hit = true;
            return false;
        }

        var matches = item.file.matches;
        const contexts = item.file.contexts;
        const relative_path = item.file.path;
        item.file.matches = &.{};
        item.file.contexts = &.{};
        item.file.path = &.{};
        self.allocator.free(relative_path);

        if (range_count > remaining) {
            const trimmed = try self.trimMatches(matches, remaining);
            self.allocator.free(matches);
            matches = trimmed;
            self.limit_hit = true;
        }
        self.total_matches += @min(range_count, remaining);

        errdefer {
            for (matches) |*match| match.deinit();
            self.allocator.free(matches);
            for (contexts) |*context| context.deinit(self.allocator);
            self.allocator.free(contexts);
        }
        try results.append(allocator, .{
            .allocator = self.allocator,
            .resource = resource,
            .results = matches,
            .contexts = contexts,
        });
        resource_owned = false;
        return true;
    }

    fn trimMatches(self: *TextSearchJob, matches: []TextSearchMatch, allowed: usize) ![]TextSearchMatch {
        var kept: std.ArrayList(TextSearchMatch) = .empty;
        errdefer {
            for (kept.items) |*match| match.deinit();
            kept.deinit(self.allocator);
        }
        var remaining = allowed;
        for (matches, 0..) |match, index| {
            if (remaining == 0) {
                var mutable = match;
                mutable.deinit();
                continue;
            }
            if (match.range_locations.len <= remaining) {
                try kept.append(self.allocator, match);
                remaining -= match.range_locations.len;
                continue;
            }
            const preview = try self.allocator.dupe(u8, match.preview_text);
            errdefer self.allocator.free(preview);
            const ranges = try self.allocator.dupe(RangeLocation, match.range_locations[0..remaining]);
            errdefer self.allocator.free(ranges);
            var original = match;
            original.deinit();
            try kept.append(self.allocator, .{
                .allocator = self.allocator,
                .preview_text = preview,
                .range_locations = ranges,
            });
            remaining = 0;
            _ = index;
        }
        return kept.toOwnedSlice(self.allocator);
    }

    fn countRanges(matches: []const TextSearchMatch) usize {
        var count: usize = 0;
        for (matches) |match| count += match.range_locations.len;
        return count;
    }

    fn matchesInclude(self: *TextSearchJob, relative: []const u8) bool {
        if (!self.include_list.isEmpty()) {
            if (!self.include_list.hasPositiveRule() or !self.include_list.matches(relative)) return false;
        }
        return true;
    }

    fn matchesFilter(self: *TextSearchJob, root: []const u8, relative: []const u8) bool {
        if (!self.include_list.isEmpty()) {
            if (!self.include_list.hasPositiveRule() or !self.include_list.matches(relative)) return false;
        }
        if (!self.exclude_list.isEmpty() and self.excludeListMatches(relative)) return false;
        if (self.exclude_expression) |*expression| {
            self.sibling_root = root;
            defer self.sibling_root = "";
            if (self.excludedByConfig(expression, relative)) return false;
        }
        return true;
    }

    fn excludedByConfig(self: *TextSearchJob, expression: *ParsedExcludeExpression, relative: []const u8) bool {
        var current = relative;
        while (true) {
            if (expression.matchesWithSiblings(current, baseName(current), .{
                .context = self,
                .callback = hasSiblingCallback,
            })) return true;
            current = parentPath(current) orelse return false;
        }
    }

    fn isExceptedPath(self: *TextSearchJob, expression: *ParsedExcludeExpression, root: []const u8, relative: []const u8) bool {
        self.sibling_root = root;
        defer self.sibling_root = "";
        var current = relative;
        while (true) {
            if (expression.isExcepted(current, baseName(current))) return true;
            current = parentPath(current) orelse return false;
        }
    }

    fn excludeListExcepted(self: *TextSearchJob, relative: []const u8) bool {
        var current = relative;
        while (true) {
            if (self.exclude_list.matchesNegated(current)) return true;
            current = parentPath(current) orelse return false;
        }
    }

    fn excludeListMatches(self: *TextSearchJob, relative: []const u8) bool {
        if (self.exclude_list.matchesNegated(relative)) return false;
        var current = relative;
        while (true) {
            if (self.exclude_list.matches(current)) return true;
            current = parentPath(current) orelse return false;
        }
    }

    fn hasSiblingCallback(context: *anyopaque, clause: []const u8) bool {
        const self: *TextSearchJob = @ptrCast(@alignCast(context));
        if (self.sibling_root.len == 0) return false;
        if (std.fs.path.dirname(clause) != null) {
            const path = std.fs.path.join(self.allocator, &.{ self.sibling_root, clause }) catch return false;
            defer self.allocator.free(path);
            Io.Dir.cwd().access(self.io, path, .{}) catch return false;
            return true;
        }
        var dir = Io.Dir.cwd().openDir(self.io, self.sibling_root, .{ .iterate = true }) catch return false;
        defer dir.close(self.io);
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch null) |child| {
            if (std.mem.eql(u8, child.name, clause)) return true;
        }
        return false;
    }

    fn isNestedRoot(self: *TextSearchJob, folder_index: usize, relative: []const u8) bool {
        const root = self.query.folder_paths[folder_index];
        for (self.query.folder_paths, 0..) |other, other_index| {
            if (other_index == folder_index) continue;
            if (!pathIsEqualOrParent(other, root)) continue;
            var nested = std.mem.trimStart(u8, other[root.len..], "/\\");
            if (nested.len == 0) continue;
            if (std.mem.indexOfScalar(u8, nested, '\\') != null) {
                const normalized = self.allocator.dupe(u8, nested) catch continue;
                defer self.allocator.free(normalized);
                for (normalized) |*ch| {
                    if (ch.* == '\\') ch.* = '/';
                }
                nested = normalized;
                if (pathIsEqualOrParent(relative, nested)) return true;
                continue;
            }
            if (pathIsEqualOrParent(relative, nested)) return true;
        }
        return false;
    }

    fn snapshotOpenBuffers(self: *TextSearchJob) !void {
        const open_files = self.collectOpenPaths() catch return;
        defer if (self.provider.free_paths) |free_paths| {
            free_paths(self.provider.context, self.allocator, open_files);
        } else {
            for (open_files) |path| self.allocator.free(path);
            self.allocator.free(open_files);
        };

        for (open_files) |path| {
            const open_key = try openPathKey(self.allocator, path);
            defer self.allocator.free(open_key);
            if (self.open_paths.contains(open_key)) continue;
            const read = self.provider.read orelse continue;
            const content = (read(self.provider.context, self.allocator, path) catch null) orelse continue;
            var transferred = false;
            defer if (!transferred) self.allocator.free(content);
            {
                const key = try openPathKey(self.allocator, path);
                errdefer self.allocator.free(key);
                try self.open_paths.put(key, {});
            }
            const root = self.workspaceFolderFor(path) orelse std.fs.path.dirname(path) orelse path;
            if (content.len > (self.query.max_file_size orelse MAX_FILE_SIZE) or !self.matchesFilter(root, relativePathFor(root, path))) continue;
            try self.snapshots.ensureUnusedCapacity(self.allocator, 1);
            self.snapshots.appendAssumeCapacity(.{ .path = try self.allocator.dupe(u8, path), .content = content });
            transferred = true;
        }
    }

    fn collectOpenPaths(self: *TextSearchJob) ![][]u8 {
        if (self.provider.open_files) |open_files| {
            return open_files(self.provider.context, self.allocator);
        }
        if (self.provider.extra_files) |extra_files| {
            return extra_files(self.provider.context, self.allocator);
        }
        return self.allocator.alloc([]u8, 0);
    }

    fn workspaceFolderFor(self: *TextSearchJob, path: []const u8) ?[]const u8 {
        var best: ?[]const u8 = null;
        for (self.query.folder_paths) |folder| {
            if (!pathIsEqualOrParent(path, folder)) continue;
            if (best == null or folder.len > best.?.len) best = folder;
        }
        return best;
    }
};

fn parentPath(path: []const u8) ?[]const u8 {
    var end = path.len;
    while (end > 0) : (end -= 1) {
        if (path[end - 1] == '/' or path[end - 1] == '\\') {
            if (end == 1) return null;
            return path[0 .. end - 1];
        }
    }
    return null;
}

fn baseName(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0) : (end -= 1) {
        if (path[end - 1] == '/' or path[end - 1] == '\\') return path[end..];
    }
    return path;
}

fn relativePathFor(root: []const u8, path: []const u8) []const u8 {
    if (std.mem.eql(u8, root, path)) return baseName(path);
    if (!std.mem.startsWith(u8, path, root)) return path;
    var index = root.len;
    if (index < path.len and (path[index] == '/' or path[index] == '\\')) index += 1;
    return path[index..];
}

fn pathIsEqualOrParent(path: []const u8, parent: []const u8) bool {
    if (std.mem.eql(u8, path, parent)) return true;
    if (path.len <= parent.len) return false;
    if (!std.mem.startsWith(u8, path, parent)) return false;
    return path[parent.len] == '/' or path[parent.len] == '\\';
}

/// Canonical map key for the open-buffer set. Ripgrep reports `\` separators
/// on Windows while editors keep the path spelling the caller supplied, so the
/// same file would be searched twice, and its open-buffer result plus the
/// workspace match would both surface. POSIX keeps `\` as a filename byte, so
/// only Windows rewrites separators.
fn openPathKey(allocator: Allocator, path: []const u8) ![]u8 {
    const key = try allocator.dupe(u8, path);
    if (builtin.os.tag == .windows) {
        for (key) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
    }
    return key;
}

fn freeMapKeys(allocator: Allocator, map: *std.StringHashMap(void)) void {
    var iterator = map.keyIterator();
    while (iterator.next()) |key| allocator.free(key.*);
}
