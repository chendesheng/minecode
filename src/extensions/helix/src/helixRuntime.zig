// Product wiring for the native Helix built-in extension.
//
// The runtime is owned by the composition root. It registers Enable/Disable
// commands even while Helix is disabled. The commands persist `helix.enabled`
// in the user settings file, so the choice survives a restart. The workbench
// core still knows only the generic built-in extension and key-input contracts.
const modal_runtime = @import("../../modal/src/runtime.zig");
const helix_extension = @import("helixExtension.zig");

pub const EnableListener = modal_runtime.EnableListener;

pub const HelixRuntime = modal_runtime.ModalRuntime(.{
    .extension_id = "minecode.helix",
    .display_name = "Helix",
    .setting_key = "helix.enabled",
    .enable_command_id = "helix.enable",
    .disable_command_id = "helix.disable",
    .create_extension = helix_extension.create,
});
