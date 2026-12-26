// Port of src/vs/editor/contrib/inlineCompletions/browser/inlineCompletions.contribution.ts.
const commands = @import("controller/commands.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");

pub const InlineCompletionsController = @import("controller/inlineCompletionsController.zig").InlineCompletionsController;
pub const editor_actions = [_]actions.Action2{ commands.trigger, commands.accept, commands.accept_alternative, commands.hide, commands.jump };
