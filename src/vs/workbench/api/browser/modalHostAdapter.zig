// Workbench adapters from the built-in extension host interfaces to the
// narrow editor-owned modal host contracts.
const extension_api = @import("../common/extensionApi.zig");
const modal_host = @import("../../../editor/contrib/modal/common/modalHost.zig");

pub fn window(service: extension_api.IWindowService) modal_host.IWindowService {
    return .{
        .context = service.context,
        .set_message_fn = service.set_message_fn,
        .close_active_group_fn = service.close_active_group_fn,
        .force_close_active_group_fn = service.force_close_active_group_fn,
        .open_path_fn = service.open_path_fn,
        .switch_tab_fn = service.switch_tab_fn,
        .start_word_hints_fn = service.start_word_hints_fn,
    };
}

pub fn commands(service: extension_api.ICommandService) modal_host.ICommandService {
    return .{ .context = service.context, .execute_fn = service.execute_fn };
}

pub fn history(service: extension_api.IHistoryService) modal_host.IHistoryService {
    return .{
        .context = service.context,
        .record_navigation_fn = service.record_navigation_fn,
        .go_back_fn = service.go_back_fn,
        .go_forward_fn = service.go_forward_fn,
    };
}
