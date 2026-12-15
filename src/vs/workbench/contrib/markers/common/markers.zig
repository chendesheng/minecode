// Port of `src/vs/workbench/contrib/markers/common/markers.ts`.
//
// The container id, view id and command ids match upstream: the Problems
// container is registered at `ViewContainerLocation.Panel`, so it opens as a
// bottom-panel tab beside the terminal.

pub const MarkersViewMode = enum { tree, table };

pub const Markers = struct {
    pub const MARKERS_CONTAINER_ID = "workbench.panel.markers";
    pub const MARKERS_VIEW_ID = "workbench.panel.markers.view";
    pub const MARKERS_VIEW_STORAGE_ID = "workbench.panel.markers";
    pub const MARKER_OPEN_ACTION_ID = "problems.action.open";
    pub const MARKER_OPEN_SIDE_ACTION_ID = "problems.action.openToSide";
    pub const MARKER_SHOW_PANEL_ID = "workbench.action.showErrorsWarnings";
    pub const MARKER_SHOW_QUICK_FIX = "problems.action.showQuickFixes";
    pub const TOGGLE_MARKERS_VIEW_ACTION_ID = "workbench.actions.view.toggleProblems";
    pub const SHOW_MARKERS_VIEW_ACTION_ID = "workbench.actions.view.problems";
    pub const MARKERS_VIEW_FOCUS_COMMAND = "workbench.action.problems.focus";
    pub const MARKERS_VIEW_AS_TREE_ACTION_ID = "workbench.actions.table.workbench.panel.markers.view.viewAsTree";
    pub const MARKERS_VIEW_AS_TABLE_ACTION_ID = "workbench.actions.table.workbench.panel.markers.view.viewAsTable";
    pub const MARKERS_VIEW_FOCUS_FILTER = "problems.action.focusFilter";
    pub const MARKERS_VIEW_CLEAR_FILTER_TEXT = "problems.action.clearFilterText";
    pub const FOCUS_PROBLEMS_FROM_FILTER = "problems.action.focusProblemsFromFilter";
    pub const MARKERS_VIEW_TOGGLE_ERRORS_ACTION_ID = "workbench.actions.workbench.panel.markers.view.toggleErrors";
    pub const MARKERS_VIEW_TOGGLE_WARNINGS_ACTION_ID = "workbench.actions.workbench.panel.markers.view.toggleWarnings";
    pub const MARKERS_VIEW_TOGGLE_INFOS_ACTION_ID = "workbench.actions.workbench.panel.markers.view.toggleInfos";
    pub const MARKERS_VIEW_TOGGLE_ACTIVE_FILE_ACTION_ID = "workbench.actions.workbench.panel.markers.view.toggleActiveFile";
    pub const MARKERS_VIEW_TOGGLE_EXCLUDED_FILES_ACTION_ID = "workbench.actions.workbench.panel.markers.view.toggleExcludedFiles";
};

pub const MARKERS_VIEW_MODE_CONTEXT_KEY = "problemsViewMode";
pub const MARKERS_VIEW_MODE_SETTING = "problems.defaultViewMode";
pub const MARKERS_VIEW_FILTER_FOCUS_CONTEXT_KEY = "problemsFilterFocus";
pub const MARKERS_FILTER_ERRORS_CONTEXT_KEY = "problems.filter.errors";
pub const MARKERS_FILTER_WARNINGS_CONTEXT_KEY = "problems.filter.warnings";
pub const MARKERS_FILTER_INFO_CONTEXT_KEY = "problems.filter.info";
pub const MARKERS_FILTER_ACTIVE_FILE_CONTEXT_KEY = "problems.filter.activeFile";
pub const MARKERS_FILTER_EXCLUDED_FILES_CONTEXT_KEY = "problems.filter.excludedFiles";
pub const MARKERS_VISIBILITY_CONTEXT_KEY = "problemsVisibility";

pub const PROBLEMS_TITLE = "Problems";

pub fn parseViewMode(value: []const u8) ?MarkersViewMode {
    if (std.mem.eql(u8, value, "tree")) return .tree;
    if (std.mem.eql(u8, value, "table")) return .table;
    return null;
}

const std = @import("std");

/// Severity mask used by the Problems view. Upstream reads
/// `Error | Warning | Info`; hints are omitted from the list.
pub const problems_severities: u32 =
    @import("../../../../platform/markers/common/markers.zig").MarkerSeverity.Error |
    @import("../../../../platform/markers/common/markers.zig").MarkerSeverity.Warning |
    @import("../../../../platform/markers/common/markers.zig").MarkerSeverity.Info;

test "markers: upstream ids and severity mask" {
    try @import("std").testing.expectEqualStrings("workbench.panel.markers.view", Markers.MARKERS_VIEW_ID);
    try @import("std").testing.expectEqualStrings("workbench.actions.view.toggleProblems", Markers.TOGGLE_MARKERS_VIEW_ACTION_ID);
    try @import("std").testing.expectEqualStrings("workbench.actions.table.workbench.panel.markers.view.viewAsTree", Markers.MARKERS_VIEW_AS_TREE_ACTION_ID);
    try @import("std").testing.expectEqualStrings("workbench.actions.table.workbench.panel.markers.view.viewAsTable", Markers.MARKERS_VIEW_AS_TABLE_ACTION_ID);
    try @import("std").testing.expectEqualStrings("problemsViewMode", MARKERS_VIEW_MODE_CONTEXT_KEY);
    try @import("std").testing.expectEqualStrings("problems.defaultViewMode", MARKERS_VIEW_MODE_SETTING);
    try @import("std").testing.expectEqualStrings("problems.action.focusFilter", Markers.MARKERS_VIEW_FOCUS_FILTER);
    try @import("std").testing.expectEqualStrings("problems.action.clearFilterText", Markers.MARKERS_VIEW_CLEAR_FILTER_TEXT);
    try @import("std").testing.expectEqualStrings("workbench.actions.workbench.panel.markers.view.toggleErrors", Markers.MARKERS_VIEW_TOGGLE_ERRORS_ACTION_ID);
    try @import("std").testing.expectEqualStrings("problems.filter.errors", MARKERS_FILTER_ERRORS_CONTEXT_KEY);
    try @import("std").testing.expectEqualStrings("problems.filter.activeFile", MARKERS_FILTER_ACTIVE_FILE_CONTEXT_KEY);
    try @import("std").testing.expectEqualStrings("problems.filter.excludedFiles", MARKERS_FILTER_EXCLUDED_FILES_CONTEXT_KEY);
    try @import("std").testing.expectEqualStrings("workbench.actions.workbench.panel.markers.view.toggleActiveFile", Markers.MARKERS_VIEW_TOGGLE_ACTIVE_FILE_ACTION_ID);
    try @import("std").testing.expectEqualStrings("problems.action.showQuickFixes", Markers.MARKER_SHOW_QUICK_FIX);
    try @import("std").testing.expectEqualStrings("problemsFilterFocus", MARKERS_VIEW_FILTER_FOCUS_CONTEXT_KEY);
    try @import("std").testing.expectEqual(MarkersViewMode.tree, parseViewMode("tree").?);
    try @import("std").testing.expectEqual(MarkersViewMode.table, parseViewMode("table").?);
    try @import("std").testing.expect(parseViewMode("gallery") == null);
    try @import("std").testing.expectEqual(@as(u32, 8 | 4 | 2), problems_severities);
}
