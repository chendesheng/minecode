// Port of the workbench contribution registration in
// `src/vs/workbench/contrib/scm/browser/quickDiff.contribution.ts`.
// Terminal peek widgets borrow the window's view factory and menu services.
const std = @import("std");
const contributions = @import("../../../common/contributions.zig");
const Controller = @import("quickDiffDecorator.zig").QuickDiffWorkbenchController;

pub const Registration = struct {
    allocator: std.mem.Allocator,
    providers: @import("../common/quickDiff.zig").IQuickDiffService,
    models: *@import("quickDiffModel.zig").QuickDiffModelService,
    editors: @import("../../../services/editor/browser/editorService.zig").EditorService,
    configuration: @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService,
    view_factory: @import("../../../../editor/browser/widget/codeEditor/terminalEditorView.zig").EditorViewFactory,
    quick_input: *@import("../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService,
    menus: *@import("../../../../platform/actions/common/menuService.zig").MenuService,
    context_keys: *const @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService,
    instance: ?Controller = null,

    pub fn register(self: *Registration, registry: *contributions.WorkbenchContributions) !void {
        try registry.registerInstance(.after_restored, self, create);
    }

    fn create(context: *anyopaque) !contributions.WorkbenchContributions.IDisposable {
        const self: *Registration = @ptrCast(@alignCast(context));
        self.instance = Controller.init(self.allocator, self.providers, self.models);
        errdefer self.dispose();
        const controller = &self.instance.?;
        controller.quick_input = self.quick_input;
        controller.view_factory = self.view_factory;
        controller.menu_host = .{ .menus = self.menus, .parent_context = self.context_keys.getContext() };
        try controller.start(self.editors, self.configuration);
        return .from(Registration, self, dispose);
    }

    fn dispose(self: *Registration) void {
        self.instance.?.deinit();
        self.instance = null;
    }
};
