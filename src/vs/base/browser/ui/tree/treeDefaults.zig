// Port of `src/vs/base/browser/ui/tree/treeDefaults.ts`.
//
// Terminal adaptation: `Action` is adapted to a lightweight struct invoking
// `collapseAll`, clearing selection, and clearing focus on any tree viewer
// exposing those operations.

pub const collapse_all_id = "vs.tree.collapse";
pub const collapse_all_label = "Collapse All";
pub const collapse_all_class = "collapse-all";

pub fn CollapseAllAction(comptime Viewer: type) type {
    return struct {
        pub const id = collapse_all_id;
        pub const label = collapse_all_label;
        pub const css_class = collapse_all_class;

        viewer: *Viewer,
        enabled: bool = true,

        pub fn init(viewer: *Viewer, enabled: bool) @This() {
            return .{ .viewer = viewer, .enabled = enabled };
        }

        pub fn run(self: *@This()) void {
            if (!self.enabled) return;
            self.viewer.collapseAll();
            if (@hasDecl(Viewer, "setSelection")) {
                self.viewer.setSelection(&.{});
            } else if (@hasDecl(Viewer, "setSelectionElement")) {
                self.viewer.setSelectionElement(null);
            }
            if (@hasDecl(Viewer, "setFocusElements")) {
                self.viewer.setFocusElements(&.{});
            } else if (@hasDecl(Viewer, "setFocusNode")) {
                self.viewer.setFocusNode(null);
            }
        }
    };
}
