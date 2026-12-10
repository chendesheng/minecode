// Port of `src/vs/workbench/contrib/tasks/common/problemCollectors.ts`'s
// StartStopProblemCollector for single-line, multi-line and background
// watching matchers. Terminal logical-line events feed the matcher; the shared
// MarkerService owns markers.
const std = @import("std");
const markers = @import("../../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const problem_matcher = @import("problemMatcher.zig");
const manager = @import("../../../services/extensions/common/extensionHostManager.zig");
const ProblemMatcher = problem_matcher.ProblemMatcher;
const tasks = @import("tasks.zig");

pub const StartStopProblemCollector = struct {
    arena: std.heap.ArenaAllocator,
    /// Allocator used for transient buffered lines; they are freed after a
    /// multi-line match is attempted.
    owned_allocator: std.mem.Allocator,
    matcher: ProblemMatcher,
    marker_service: *MarkerService,
    folder: ?[]const u8 = null,
    matches: std.ArrayList(markers.ResourceMarker) = .empty,
    current_resource: ?markers.Resource = null,
    resources_to_clean: std.ArrayList(markers.Resource) = .empty,
    pending_lines: std.ArrayList([]const u8) = .empty,
    background_processing: bool = false,
    state_context: ?*anyopaque = null,
    on_state_change: ?*const fn (?*anyopaque, bool) void = null,
    apply_to: problem_matcher.ApplyTo = .all,
    resource_context: ?*anyopaque = null,
    resource_open: ?*const fn (?*anyopaque, []const u8) bool = null,

    pub fn forTask(a: std.mem.Allocator, service: *MarkerService, task: std.json.Value, extensions: []const manager.ExtensionDescription) !?StartStopProblemCollector {
        var typed_arena = std.heap.ArenaAllocator.init(a);
        defer typed_arena.deinit();
        const typed = tasks.Task.fromJson(typed_arena.allocator(), task) catch return null;
        const folder = typed.source.scope_path orelse problem_matcher.workspaceFolder(task);
        for (typed.problem_matchers) |entry| {
            var arena = std.heap.ArenaAllocator.init(a);
            const matcher = (try problem_matcher.matcherForEntry(arena.allocator(), entry, extensions, folder)) orelse {
                arena.deinit();
                continue;
            };
            return try createWithArena(a, service, matcher, folder, arena);
        }
        return null;
    }

    /// Creates one collector per configured matcher. Multiple matchers can
    /// contribute markers for the same task; each owns its own match state.
    pub fn collectorsForTask(a: std.mem.Allocator, service: *MarkerService, task: std.json.Value, extensions: []const manager.ExtensionDescription) ![]StartStopProblemCollector {
        var typed_arena = std.heap.ArenaAllocator.init(a);
        defer typed_arena.deinit();
        const typed = tasks.Task.fromJson(typed_arena.allocator(), task) catch return &.{};
        const folder = typed.source.scope_path orelse problem_matcher.workspaceFolder(task);
        var result: std.ArrayList(StartStopProblemCollector) = .empty;
        errdefer {
            for (result.items) |*collector| collector.deinit();
            result.deinit(a);
        }
        for (typed.problem_matchers) |entry| {
            var arena = std.heap.ArenaAllocator.init(a);
            const matcher = (try problem_matcher.matcherForEntry(arena.allocator(), entry, extensions, folder)) orelse {
                arena.deinit();
                continue;
            };
            try result.append(a, try createWithArena(a, service, matcher, folder, arena));
        }
        return result.toOwnedSlice(a);
    }

    fn createWithArena(a: std.mem.Allocator, service: *MarkerService, matcher_in: ProblemMatcher, folder: ?[]const u8, arena_in: std.heap.ArenaAllocator) !StartStopProblemCollector {
        var matcher = matcher_in;
        errdefer matcher.deinit();
        var arena = arena_in;
        errdefer arena.deinit();
        var collector: StartStopProblemCollector = .{
            .arena = arena,
            .owned_allocator = a,
            .matcher = matcher,
            .marker_service = service,
            .folder = folder,
        };
        collector.apply_to = collector.matcher.apply_to;
        const scratch = collector.arena.allocator();
        if (collector.folder) |root| collector.folder = try scratch.dupe(u8, root);
        const existing = try service.read(scratch, .{ .owner = collector.matcher.owner });
        for (existing) |marker| {
            const seen = for (collector.resources_to_clean.items) |resource| {
                if (std.mem.eql(u8, resource.path, marker.resource.path)) break true;
            } else false;
            if (!seen) try collector.resources_to_clean.append(scratch, try marker.resource.clone(scratch));
        }
        return collector;
    }

    pub fn deinit(self: *StartStopProblemCollector) void {
        for (self.pending_lines.items) |line| self.owned_allocator.free(line);
        self.pending_lines.clearRetainingCapacity();
        self.matcher.deinit();
        self.arena.deinit();
    }

    pub fn processLine(self: *StartStopProblemCollector, line: []const u8) !void {
        if (self.matcher.background) |*background| {
            if (background.begins.search(line)) |matched| {
                var result = matched;
                result.deinit();
                self.setBackgroundState(true);
            }
            if (background.ends.search(line)) |matched| {
                var result = matched;
                result.deinit();
                self.setBackgroundState(false);
            }
        }
        const a = self.arena.allocator();
        const count = self.matcher.lineCount();
        if (count == 1) {
            const found = (try self.matcher.match(a, line, self.folder)) orelse return;
            return self.record(found);
        }
        try self.pending_lines.append(a, try self.owned_allocator.dupe(u8, line));
        if (self.pending_lines.items.len < count) return;
        const window = self.pending_lines.items[self.pending_lines.items.len - count ..];
        const found = (try self.matcher.matchLines(a, window, self.folder)) orelse {
            if (self.pending_lines.items.len > 0) {
                const removed = self.pending_lines.orderedRemove(0);
                self.owned_allocator.free(removed);
            }
            return;
        };
        for (self.pending_lines.items) |pending| self.owned_allocator.free(pending);
        self.pending_lines.clearRetainingCapacity();
        try self.record(found);
    }

    fn setBackgroundState(self: *StartStopProblemCollector, active: bool) void {
        if (self.background_processing == active) return;
        self.background_processing = active;
        if (self.on_state_change) |callback| callback(self.state_context, active);
    }

    pub fn backgroundActive(self: *const StartStopProblemCollector) bool {
        return self.background_processing;
    }

    fn shouldApply(self: *const StartStopProblemCollector, path: []const u8) bool {
        if (self.apply_to == .all) return true;
        const check = self.resource_open orelse return true;
        const open = check(self.resource_context, path);
        return if (self.apply_to == .open) open else !open;
    }

    fn record(self: *StartStopProblemCollector, found: markers.ResourceMarker) !void {
        if (!self.shouldApply(found.resource.path)) return;
        const a = self.arena.allocator();
        for (self.matches.items) |existing| {
            const left = existing.marker;
            const right = found.marker;
            if (std.mem.eql(u8, existing.resource.path, found.resource.path) and left.severity == right.severity and left.start_line_number == right.start_line_number and left.start_column == right.start_column and left.end_line_number == right.end_line_number and left.end_column == right.end_column and std.mem.eql(u8, left.message, right.message) and std.mem.eql(u8, left.code orelse "", right.code orelse "")) return;
        }
        if (self.current_resource) |resource| {
            if (!std.mem.eql(u8, resource.path, found.resource.path)) try self.deliver(resource);
        }
        self.current_resource = found.resource;
        try self.matches.append(a, found);
    }

    fn deliver(self: *StartStopProblemCollector, resource: markers.Resource) !void {
        var current: std.ArrayList(markers.MarkerData) = .empty;
        const a = self.arena.allocator();
        for (self.matches.items) |item| if (std.mem.eql(u8, item.resource.path, resource.path)) try current.append(a, item.marker);
        try self.marker_service.changeOne(self.matcher.owner, resource, current.items, null);
    }

    pub fn hasErrors(self: *const StartStopProblemCollector) bool {
        for (self.matches.items) |item| {
            if (item.marker.severity == markers.MarkerSeverity.Error) return true;
        }
        return false;
    }

    pub fn numberOfMatches(self: *const StartStopProblemCollector) usize {
        return self.matches.items.len;
    }

    pub fn done(self: *StartStopProblemCollector) !void {
        if (self.current_resource) |resource| try self.deliver(resource);
        // StartStopProblemCollector records existing resources at creation.
        // Clean only those not seen in this run, not new resource markers
        // from another concurrently executing task or another owner.
        for (self.resources_to_clean.items) |resource| {
            const seen = for (self.matches.items) |item| {
                if (std.mem.eql(u8, resource.path, item.resource.path)) break true;
            } else false;
            if (!seen) try self.marker_service.changeOne(self.matcher.owner, resource, &.{}, null);
        }
    }
};
