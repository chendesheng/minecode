// Port of src/vs/workbench/contrib/markers/browser/markersViewActions.ts.
// Each setter changes one context key. The Zig event names that field
// directly instead of allocating an object with one property set to true.
const std = @import("std");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const markers = @import("../common/markers.zig");

pub const MarkersFilters = struct {
    pub const Change = enum { excluded_files, active_file, show_warnings, show_infos, show_errors };

    keys: std.EnumArray(Change, contextkey.IContextKey),
    on_did_change: Emitter(Change),

    pub fn init(allocator: std.mem.Allocator, service: contextkey.IContextKeyService) !MarkersFilters {
        const keys = std.EnumArray(Change, contextkey.IContextKey).init(.{
            .excluded_files = try service.createKey(markers.MARKERS_FILTER_EXCLUDED_FILES_CONTEXT_KEY, .{ .boolean = true }),
            .active_file = try service.createKey(markers.MARKERS_FILTER_ACTIVE_FILE_CONTEXT_KEY, .{ .boolean = false }),
            .show_warnings = try service.createKey(markers.MARKERS_FILTER_WARNINGS_CONTEXT_KEY, .{ .boolean = true }),
            .show_infos = try service.createKey(markers.MARKERS_FILTER_INFO_CONTEXT_KEY, .{ .boolean = true }),
            .show_errors = try service.createKey(markers.MARKERS_FILTER_ERRORS_CONTEXT_KEY, .{ .boolean = true }),
        });
        // The persisted option defaults to false even though the raw key
        // defaults to true. MarkersViewState applies restored options next.
        keys.get(.excluded_files).set(.{ .boolean = false });
        return .{ .keys = keys, .on_did_change = .init(allocator) };
    }

    pub fn deinit(self: *MarkersFilters) void {
        self.on_did_change.deinit();
        for (self.keys.values) |key| {
            key.reset();
            key.dispose();
        }
    }

    pub fn get(self: *const MarkersFilters, field: Change) bool {
        const value = self.keys.get(field).get();
        return value == .boolean and value.boolean;
    }

    pub fn set(self: *MarkersFilters, field: Change, enabled: bool) !void {
        if (self.get(field) == enabled) return;
        self.keys.get(field).set(.{ .boolean = enabled });
        try self.on_did_change.fire(field);
    }

    pub fn toggle(self: *MarkersFilters, field: Change) !void {
        try self.set(field, !self.get(field));
    }
};

/// Portable quick-fix/action state for a marker row. Code-action discovery is
/// a language-feature service concern and remains outside this model.
pub const QuickFixAction = struct {
    const Marker = @import("../../../../platform/markers/common/markers.zig").Marker;

    marker: *const Marker,
    on_show_quick_fixes: Emitter(*const Marker),
    quick_fixes: []const []const u8 = &.{},
    enabled: bool = false,
    auto_fixable: bool = false,

    pub fn init(allocator: std.mem.Allocator, marker: *const Marker) QuickFixAction {
        return .{ .marker = marker, .on_show_quick_fixes = .init(allocator) };
    }

    pub fn deinit(self: *QuickFixAction) void {
        self.on_show_quick_fixes.deinit();
    }

    pub fn run(self: *QuickFixAction) void {
        self.on_show_quick_fixes.fire(self.marker) catch {};
    }

    pub fn setQuickFixes(self: *QuickFixAction, quick_fixes: []const []const u8) void {
        self.quick_fixes = quick_fixes;
        self.enabled = quick_fixes.len > 0;
    }

    pub fn autoFixable(self: *QuickFixAction, auto_fixable: bool) void {
        self.auto_fixable = auto_fixable;
    }
};
