// Port of src/vs/workbench/browser/actions/workspaceActions.ts.
// The terminal file dialog uses Quick Input for directory navigation and paths.
const action = @import("../../../platform/actions/common/actions.zig").paletteAction;
const Accessor = @import("../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const actions = @import("../../../platform/actions/common/actions.zig");
const keys = @import("../../../base/common/keyCodes.zig");
const dialogs = @import("../../services/dialogs/browser/abstractFileDialogService.zig");
const open = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyO);
const folder = keys.KeyChord(keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyK), open);
const mac = @import("builtin").os.tag == .macos;
pub const descriptors = [_]actions.Action2{
    action("File", "workbench.action.files.openFile", "Open File...", pick(.file), null, if (mac) null else .{ .primary = open }),
    action("File", "workbench.action.files.openFolder", "Open Folder...", pick(.folder), null, .{ .linux = .{ .primary = folder }, .win = .{ .primary = folder } }),
    action("File", "workbench.action.openWorkspace", "Open Workspace from File...", pick(.workspace), null, null),
} ++ if (mac) [_]actions.Action2{action("File", "workbench.action.files.openFileFolder", "Open...", pick(.either), null, .{ .primary = open })} else [_]actions.Action2{};

fn pick(comptime kind: dialogs.OpenKind) actions.ActionRun {
    return struct {
        fn run(_: *anyopaque, accessor: Accessor) !void {
            try dialogs.pickAndOpen(accessor, kind);
        }
    }.run;
}
