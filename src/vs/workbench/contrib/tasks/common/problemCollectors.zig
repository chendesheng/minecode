// Port of `src/vs/workbench/contrib/tasks/common/problemCollectors.ts`'s
// StartStopProblemCollector for the built-in single-line matcher. Terminal
// logical-line events feed the matcher; the shared MarkerService owns markers.
const std = @import("std");
const markers = @import("../../../../platform/markers/common/markers.zig");
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const ProblemMatcher = @import("problemMatcher.zig").ProblemMatcher;
const tasks = @import("tasks.zig");

pub const StartStopProblemCollector = struct {
    arena: std.heap.ArenaAllocator,
    matcher: ProblemMatcher,
    marker_service: *MarkerService,
    matches: std.ArrayList(markers.ResourceMarker) = .empty,
    current_resource: ?markers.Resource = null,
    resources_to_clean: std.ArrayList(markers.Resource) = .empty,

    pub fn forTask(a: std.mem.Allocator, service: *MarkerService, task: std.json.Value) !?StartStopProblemCollector {
        const problem_matchers = tasks.field(task, "problemMatchers");
        if (problem_matchers != .array) return null;
        for (problem_matchers.array.items) |matcher| {
            if (matcher != .string or !std.mem.eql(u8, matcher.string, "$msCompile")) continue;
            var collector: StartStopProblemCollector = .{
                .arena = .init(a),
                .matcher = try ProblemMatcher.microsoftCompiler(),
                .marker_service = service,
            };
            errdefer collector.deinit();
            const scratch = collector.arena.allocator();
            const existing = try service.read(scratch, .{ .owner = collector.matcher.owner });
            for (existing) |marker| {
                const seen = for (collector.resources_to_clean.items) |resource| {
                    if (std.mem.eql(u8, resource.path, marker.resource.path)) break true;
                } else false;
                if (!seen) try collector.resources_to_clean.append(scratch, try marker.resource.clone(scratch));
            }
            return collector;
        }
        return null;
    }

    pub fn deinit(self: *StartStopProblemCollector) void {
        self.matcher.deinit();
        self.arena.deinit();
    }

    pub fn processLine(self: *StartStopProblemCollector, line: []const u8) !void {
        const a = self.arena.allocator();
        const found = (try self.matcher.match(a, line)) orelse return;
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
