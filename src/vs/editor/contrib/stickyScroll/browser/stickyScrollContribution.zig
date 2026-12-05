// Port of `src/vs/editor/contrib/stickyScroll/browser/stickyScrollContribution.ts`.
// The native model/view binding supplies the constructor context; the
// contribution registry owns the upstream AfterFirstRender policy.
const ViewBinding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const StickyScrollController = @import("stickyScrollController.zig").StickyScrollController;

pub fn register(editor: *Editor, context: *anyopaque, instantiate: *const fn (*anyopaque) anyerror!void) !void {
    try editor.registerContributionFactory(.{ .id = StickyScrollController.ID, .instantiation = .after_first_render, .context = context, .instantiate = instantiate });
}

const View = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
const Queue = @import("../../../../base/common/windowDispatch.zig").Queue;
const StickyScrollHost = @import("stickyScrollHost.zig").StickyScrollHost;

pub fn install(editor: *Editor) !void {
    const id = try (try ViewBinding.ensure(editor)).changed.listen(editor, onView);
    errdefer ViewBinding.get(editor).?.changed.unlisten(id);
    const window_id = try editor.on_did_change_window.listen(editor, onWindow);
    errdefer editor.on_did_change_window.unlisten(window_id);
    try onView(ViewBinding.currentView(editor), editor);
}

fn onWindow(window: *Queue, editor: *Editor) !void {
    if (editor.getInstantiatedContribution(StickyScrollController)) |controller| controller.attachWindow(window);
}

fn onView(view: ?*View, editor: *Editor) !void {
    editor.unregisterContributionFactory(StickyScrollController, editor);
    if (editor.getInstantiatedContribution(StickyScrollController)) |controller| {
        controller.unmount();
        if (view != null) try mount(editor);
    } else if (view != null) try register(editor, editor, mount);
}

fn mount(context: *anyopaque) !void {
    const editor: *Editor = @ptrCast(@alignCast(context));
    const view = ViewBinding.currentView(editor) orelse return;
    const host: *StickyScrollHost = @ptrCast(@alignCast(view.stickyScrollHost()));
    const controller = try StickyScrollController.getOrCreate(editor, host.interface());
    errdefer controller.unbindHost();
    host.attach(controller);
    errdefer host.controller = null;
    if (editor.window_queue) |window| controller.attachWindow(window);
    try view.addConfigurationListener(.{ .context = controller, .notify = configurationChanged });
    errdefer view.removeConfigurationListener(.{ .context = controller, .notify = configurationChanged });
    try view.addOverlayWidget(controller.widget.interface());
    controller.mounted_view = view;
}

pub fn configurationChanged(context: *anyopaque, _: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent) void {
    const controller: *StickyScrollController = @ptrCast(@alignCast(context));
    controller.onConfigurationChanged();
}
