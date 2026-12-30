// Product wiring for the native Vim built-in extension.
//
// The runtime is owned by the composition root. It registers Enable/Disable
// commands even while Vim is disabled. The commands persist `vim.enabled` in
// the user settings file, so the choice survives a restart. The workbench core
// still knows only the generic built-in extension and key-input contracts.
const modal_runtime = @import("../../modal/src/runtime.zig");
const vim_extension = @import("vimExtension.zig");

pub const EnableListener = modal_runtime.EnableListener;

pub const VimRuntime = modal_runtime.ModalRuntime(.{
    .extension_id = "minecode.vim",
    .display_name = "Vim",
    .setting_key = "vim.enabled",
    .enable_command_id = "vim.enable",
    .disable_command_id = "vim.disable",
    .create_extension = vim_extension.create,
});
