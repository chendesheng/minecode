// Port of `src/vs/editor/contrib/colorPicker/browser/colorPickerContribution.ts`.
// Like other native model commands, the caller supplies the resolved model and result arena.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const color = @import("color.zig");
const languages = @import("../../../common/languages.zig");
const Model = @import("../../../common/model/textModel.zig").TextModel;
const actions = @import("../../../../platform/actions/common/actions.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Argument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;
const Mode = @import("../../../common/config/editorOptions.zig").DefaultColorDecorators;
pub fn register(editor: *Editor) !void {
    try editor.registerEditorContribution(@import("hoverColorPicker/hoverColorPickerContribution.zig").HoverColorPickerContribution, .before_first_interaction);
    try editor.registerEditorContribution(@import("standaloneColorPicker/standaloneColorPickerController.zig").StandaloneColorPickerController, .after_first_render);
    try editor.registerEditorContribution(@import("colorDetector.zig").ColorDetector, .after_first_render);
}
pub fn registerActions(registrar: actions.ActionRegistrar) !void {
    const picker = @import("standaloneColorPicker/standaloneColorPickerActions.zig").editor_actions;
    try registrar.registerEditorAction(picker[1]);
    try registrar.registerEditorAction(picker[2]);
    try registrar.registerAction(picker[0]);
    try registrar.registerAction(providerCommand(color.IExtColorData, "_executeDocumentColorProvider", "Execute Document Color Provider"));
    try registrar.registerAction(providerCommand(languages.IColorPresentation, "_executeColorPresentationProvider", "Execute Color Presentation Provider"));
}
pub const DocumentColorArgs = struct {
    arena: std.mem.Allocator,
    model: *Model,
    result: *[]const color.IExtColorData,
};
pub const ColorPresentationArgs = struct {
    arena: std.mem.Allocator,
    model: *Model,
    info: languages.IColorInformation,
    result: *[]const languages.IColorPresentation,
};
fn providerCommand(comptime T: type, comptime id: []const u8, comptime title: []const u8) actions.Action2 {
    const Args = if (T == color.IExtColorData) DocumentColorArgs else ColorPresentationArgs;
    return .{ .command = .{ .id = id, .title = title }, .context = @constCast(&{}), .run_fn = struct {
        fn run(_: *anyopaque, _: Accessor) !void {
            return error.InvalidArgument;
        }
    }.run, .run_with_argument_fn = struct {
        fn run(_: *anyopaque, accessor: Accessor, arg: Argument) !void {
            const args = arg.as(Args) orelse return error.InvalidArgument;
            const features = try accessor.get(@import("../../../common/services/languageFeatures.zig").language_features_service_id);
            const config = try accessor.get(@import("../../../common/services/textResourceConfiguration.zig").text_resource_configuration_service_id);
            const v = config.getValue(args.model, "editor.defaultColorDecorators");
            const mode: Mode = if (v != null and v.?.* == .string) std.meta.stringToEnum(Mode, v.?.string) orelse .auto else .auto;
            args.result.* = try color.findColorData(T, args.arena, features.color_provider, args.model, .None, mode, if (T == color.IExtColorData) null else args.info);
        }
    }.run };
}
