// Port of src/vs/editor/browser/widget/codeEditor/embeddedCodeEditorWidget.ts.
// The terminal uses composition for the parent relationship. The embedded
// code editor has its own cursors, context keys and contribution lifetimes.
const widget = @import("codeEditorWidgetTerminal.zig");
const Editor = widget.Editor;

pub const EmbeddedCodeEditorWidget = struct {
    editor: *Editor,
    configuration: usize,

    pub fn init(parent: *Editor, width: usize, height: usize) !@This() {
        const child = try Editor.createDetached(parent.allocator, parent.clockIo(), width, height, .{
            .embedded_parent = parent,
            .window = parent.window_queue,
            .contributions = if (parent.install_contributions) |installer| .{ .custom = installer } else .registered,
        });
        errdefer {
            child.deinit();
            parent.allocator.destroy(child);
        }
        child.contribution_options = parent.contribution_options;
        child.read_only = true;
        const listener = try parent.on_did_change_configuration.listen(child, configurationChanged);
        return .{ .editor = child, .configuration = listener };
    }

    fn configurationChanged(e: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent, child: *Editor) !void {
        child.contribution_options = child.embedded_parent.?.contribution_options;
        try child.on_did_change_configuration.fire(e);
    }

    pub fn getParentEditor(self: @This()) *Editor {
        return self.editor.embedded_parent.?;
    }

    pub fn deinit(self: @This()) void {
        self.getParentEditor().on_did_change_configuration.unlisten(self.configuration);
        const allocator = self.editor.allocator;
        self.editor.deinit();
        allocator.destroy(self.editor);
    }
};
