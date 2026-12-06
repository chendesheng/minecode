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
