// Port of the selection subset of
// `src/vs/editor/browser/observableCodeEditor.ts`.
//
// The upstream facade memoizes one observer per editor. The terminal passes an
// explicitly owned instance to the feature that consumes it, avoiding hidden
// global state while preserving the observable selection contract.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Editor = @import("widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Selection = @import("../common/core/selection.zig").Selection;
const SelectionEvent = @import("../common/cursorEvents.zig").ICursorSelectionChangedEvent;
const observableModule = @import("../../base/common/observableInternal/observables/observableValue.zig");
const base = @import("../../base/common/observableInternal/base.zig");
const DebugNameData = @import("../../base/common/observableInternal/debugName.zig").DebugNameData;

fn selectionsEqual(a: []Selection, b: []Selection) bool {
    if (a.len != b.len) return false;
    for (a, b) |*sa, *sb| {
        if (!sa.equalsSelection(sb)) return false;
    }
    return true;
}

const ListenerContext = struct {
    allocator: Allocator,
    editor: *Editor,
    observable: *observableModule.ObservableValue([]Selection, void),

    fn changed(_: SelectionEvent, context: *ListenerContext) !void {
        const selections = try context.editor.getSelections();
        context.observable.set(selections, null, null);
    }
};

pub const ObservableCodeEditor = struct {
    allocator: Allocator,
    editor: *Editor,
    context: *ListenerContext,
    selections_observable: *observableModule.ObservableValue([]Selection, void),
    selection_listener: usize,

    pub fn init(allocator: Allocator, editor: *Editor) !*ObservableCodeEditor {
        const self = try allocator.create(ObservableCodeEditor);
        errdefer allocator.destroy(self);
        const context = try allocator.create(ListenerContext);
        errdefer allocator.destroy(context);
        const initial = try editor.getSelections();
        var initial_owned = true;
        errdefer if (initial_owned) allocator.free(initial);
        const observable = try observableModule.ObservableValue([]Selection, void).init(
            allocator,
            DebugNameData.init(null, "ObservableCodeEditor.selections", null),
            initial,
            selectionsEqual,
            null,
        );
        observable.dispose_value = disposeSelections;
        initial_owned = false;
        errdefer observable.destroy();
        context.* = .{ .allocator = allocator, .editor = editor, .observable = observable };
        const listener = try editor.on_did_change_cursor_selection.listen(context, ListenerContext.changed);
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .context = context,
            .selections_observable = observable,
            .selection_listener = listener,
        };
        return self;
    }

    fn disposeSelections(_: ?*anyopaque, allocator: Allocator, value: []Selection) void {
        if (value.len > 0) allocator.free(value);
    }

    pub fn selections(self: *const ObservableCodeEditor) []Selection {
        return self.selections_observable.get();
    }

    pub fn selectionsObservable(self: *ObservableCodeEditor) base.Observable([]Selection) {
        return self.selections_observable.observable();
    }

    pub fn cursorSelection(self: *const ObservableCodeEditor) ?Selection {
        const values = self.selections();
        return if (values.len > 0) values[0] else null;
    }

    pub fn deinit(self: *ObservableCodeEditor) void {
        self.editor.on_did_change_cursor_selection.unlisten(self.selection_listener);
        self.selections_observable.destroy();
        self.allocator.destroy(self.context);
        self.allocator.destroy(self);
    }
};

const view = @import("widget/codeEditor/terminalEditorView.zig");
const browser = @import("editorBrowser.zig");
const ui = @import("ui");

/// An observable overlay retains its editor identity through view changes.
/// Terminal DOM nodes belong to the attached view's document.
pub const OverlayWidget = struct {
    editor: *Editor,
    widget: browser.IOverlayWidget,
    attached: ?*view.IEditorView = null,
    listener: ?usize = null,
    visible: bool = false,

    pub fn createOverlayWidget(self: *@This(), editor: *Editor, owner: anytype) !void {
        const T = @typeInfo(@TypeOf(owner)).pointer.child;
        const Adapter = struct {
            fn get(ctx: *anyopaque) *T {
                return @ptrCast(@alignCast(ctx));
            }
            fn id(_: *anyopaque) []const u8 {
                return T.widget_id;
            }
            fn preference(_: *anyopaque) browser.OverlayWidgetPositionPreference {
                return if (@hasDecl(T, "preference")) T.preference else .top_left_corner;
            }
            fn position(ctx: *anyopaque, cols: usize, rows: usize, w: usize, h: usize) ?browser.OverlayWidgetCoordinates {
                return get(ctx).coordinates(cols, rows, w, h);
            }
            fn width(ctx: *anyopaque, cols: usize) usize {
                return get(ctx).width(cols);
            }
            fn height(ctx: *anyopaque) usize {
                return if (@hasDecl(T, "height")) get(ctx).height() else 1;
            }
            fn build(ctx: *anyopaque, doc: *ui.Document) !*ui.Node {
                return get(ctx).build(doc);
            }
            fn update(ctx: *anyopaque, doc: *ui.Document, node: *ui.Node) !bool {
                return get(ctx).updateNode(doc, node);
            }
            fn focus(_: *anyopaque) ?*ui.Node {
                return null;
            }
            fn focused(_: *anyopaque) bool {
                return false;
            }
        };
        self.* = .{ .editor = editor, .widget = .{ .context = owner, .get_id = Adapter.id, .get_position = Adapter.preference, .get_position_coordinates = if (@hasDecl(T, "coordinates")) Adapter.position else null, .width = Adapter.width, .height = Adapter.height, .build = Adapter.build, .update = if (@hasDecl(T, "updateNode")) Adapter.update else null, .focus_node = Adapter.focus, .is_focused = Adapter.focused } };
        self.listener = try (try view.ViewBinding.ensure(editor)).changed.listen(self, viewChanged);
    }
    fn viewChanged(v: ?*view.IEditorView, self: *@This()) !void {
        const target = if (self.visible) v else null;
        if (self.attached != target) {
            if (self.attached) |old| try old.removeOverlayWidget(self.widget.get_id(self.widget.context));
            self.attached = null;
            if (target) |next| try next.addOverlayWidget(self.widget);
            self.attached = target;
        }
        if (target) |next| next.layoutOverlayWidget(self.widget);
    }
    pub fn setVisible(self: *@This(), value: bool) !void {
        self.visible = value;
        try viewChanged(view.ViewBinding.currentView(self.editor), self);
    }
    pub fn dispose(self: *@This()) void {
        if (self.listener) |id| if (view.ViewBinding.get(self.editor)) |binding| binding.changed.unlisten(id);
        viewChanged(null, self) catch {};
    }
};
