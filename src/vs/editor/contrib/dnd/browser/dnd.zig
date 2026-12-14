// Port of `src/vs/editor/contrib/dnd/browser/dnd.ts`.
// Terminal mouse packets supply the copy modifier at drop. A one-cell dotted
// overlay represents the zero-width border at the insertion point.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const ui = @import("ui");
const MouseEvent = @import("../../../browser/editorBrowser.zig").EditorMouseEvent;
const Selection = @import("../../../common/core/selection.zig").Selection;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const DragAndDropCommand = @import("dragAndDropCommand.zig").DragAndDropCommand;
const OverlayWidget = @import("../../../browser/observableCodeEditor.zig").OverlayWidget;
const ViewBinding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;

pub const DragAndDropController = struct {
    pub const ID = "editor.contrib.dragAndDrop";
    pub const widget_id = "dnd-target";
    editor: *Editor,
    listeners: [5]?Subscription = @splat(null),
    mouse_down: ?Selection = null,
    drag_selection: ?Selection = null,
    overlay: OverlayWidget = undefined,
    target: ?Position = null,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor };
        try self.overlay.createOverlayWidget(editor, self);
        errdefer self.release();
        self.listeners[0] = try editor.on_did_mouse_event.listenDisposable(self, mouse);
        self.listeners[1] = try editor.on_will_change_model.listenSignal(self, cancel);
        self.listeners[2] = try editor.on_did_change_text_focus.listenDisposable(self, focus);
        self.listeners[3] = try editor.on_did_key_down.listenDisposable(self, key);
        self.listeners[4] = try editor.on_did_change_view_focus.listenDisposable(self, focus);
        return self;
    }
    fn focus(focused: bool, self: *@This()) !void {
        if (!focused) try self.cancel();
    }
    fn key(event: *ui.KeyEvent, self: *@This()) !void {
        if (event.key == .escape and self.mouse_down != null) {
            try self.cancel();
            event.preventDefault();
        }
    }
    fn cancel(self: *@This()) !void {
        self.mouse_down = null;
        self.drag_selection = null;
        self.target = null;
        if (self.overlay.visible) try self.overlay.setVisible(false);
    }
    fn contains(s: Selection, p: Position) bool {
        return Range.init(s.startLineNumber, s.startColumn, s.endLineNumber, s.endColumn).containsPosition(&p);
    }
    fn mouse(e: MouseEvent, self: *@This()) !void {
        const editor = self.editor;
        const event = e.event;
        if (event.default_prevented or !editor.hasModel()) return;
        if (event.kind == .down) {
            try self.cancel();
            if (event.button != .left or event.mods.alt or event.detail >= 2 or e.target.type != .content_text or editor.read_only or !editor.contribution_options.drag_and_drop or editor.contribution_options.column_selection) return;
            const p = e.target.position orelse return;
            const selection = editor.getSelection();
            if (selection.isEmpty() or !contains(selection, p)) return;
            self.mouse_down = selection;
            event.preventDefault();
            return;
        }
        const selection = self.mouse_down orelse return;
        if (event.kind == .move) {
            event.preventDefault();
            self.drag_selection = selection;
            if (e.target.position) |p| {
                if (contains(selection, p)) {
                    self.target = null;
                    try self.overlay.setVisible(false);
                } else try self.showAt(p);
            }
        } else if (event.kind == .up) {
            defer self.cancel() catch {};
            event.preventDefault();
            switch (e.target.type) {
                .content_text, .content_empty, .gutter_glyph_margin, .gutter_line_numbers, .gutter_line_decorations => {},
                else => return,
            }
            const p = e.target.position orelse return;
            if (self.drag_selection == null) {
                if (event.mods.shift) return editor.setMouseSelection(selection.getSelectionStart(), p);
                const selections = try editor.getSelections();
                defer editor.allocator.free(selections);
                for (selections) |*s| if (contains(s.*, p)) {
                    s.* = Selection.fromPositions(p, null);
                };
                return editor.updateSelectionsWithReason(selections, .Explicit);
            }
            const copy = if (@import("builtin").os.tag == .macos) event.mods.alt else event.mods.ctrl;
            if (contains(selection, p) and !(copy and (p.equals(selection.getStartPosition()) or p.equals(selection.getEndPosition())))) return;
            var command = DragAndDropCommand{ .selection = selection, .target_position = p, .copy = copy };
            editor.pushUndoStop();
            defer editor.pushUndoStop();
            try editor.executeCommand(command.interface());
        }
    }
    pub fn showAt(self: *@This(), p: Position) !void {
        self.target = p;
        _ = self.editor.revealRange(Range.init(p.lineNumber, p.column, p.lineNumber, p.column), .Simple);
        try self.overlay.setVisible(true);
    }
    pub fn coordinates(self: *@This(), _: usize, _: usize, _: usize, _: usize) ?@import("../../../browser/editorBrowser.zig").OverlayWidgetCoordinates {
        const view = ViewBinding.currentView(self.editor) orelse return null;
        const cell = view.cellForModelPosition(self.target orelse return null) orelse return null;
        return .{ .left = cell.col, .top = cell.row };
    }
    pub fn width(_: *@This(), _: usize) usize {
        return 1;
    }
    pub fn build(_: *@This(), doc: *ui.Document) !*ui.Node {
        const node = try doc.createElement(.div);
        try node.addClass(@import("dnd_css.zig").Class.dnd_target);
        _ = try node.appendChild(try doc.createText("┊"));
        return node;
    }
    fn release(self: *@This()) void {
        self.overlay.dispose();
        for (self.listeners) |l| if (l) |sub| sub.dispose();
    }
    pub fn dispose(self: *@This()) void {
        self.release();
        self.editor.allocator.destroy(self);
    }
};
