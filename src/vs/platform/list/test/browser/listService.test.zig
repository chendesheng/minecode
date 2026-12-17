// Tests of the port of ListService in src/vs/platform/list/browser/listService.ts.
const std = @import("std");
const ui = @import("ui");
const mod = @import("../../browser/listService.zig");
const contextkey = @import("../../../contextkey/common/contextkey.zig");
const list_mod = @import("../../../../base/browser/ui/list/list.zig");
const list_widget_mod = @import("../../../../base/browser/ui/list/listWidget.zig");
const list_paging = @import("../../../../base/browser/ui/list/listPaging.zig");
const table_mod = @import("../../../../base/browser/ui/table/tableWidget.zig");
const abstract_tree = @import("../../../../base/browser/ui/tree/abstractTree.zig");
const configuration = @import("../../../configuration/common/configuration.zig");
const configuration_service_mod = @import("../../../configuration/common/configurationService.zig");
const configuration_registry = @import("../../../configuration/common/configurationRegistry.zig");

const NoopList = struct {
    selected: bool = false,
    count: usize = 0,
    multiple_selection_support: bool = true,
    selection_navigation: bool = false,
    supports_find: bool = true,
    boundary: mod.ListScrollBoundary = .none,
    focus_row: bool = false,
    sticky_focused: bool = false,
    focus: mod.ListFocus,

    fn init(allocator: std.mem.Allocator, selected: bool) NoopList {
        return .{ .selected = selected, .focus = mod.ListFocus.init(allocator) };
    }

    fn deinit(self: *NoopList) void {
        self.focus.deinit();
    }

    fn run(_: *anyopaque, _: mod.Navigation) !void {}

    fn hasSelection(context: *anyopaque) bool {
        const self: *NoopList = @ptrCast(@alignCast(context));
        return self.selected;
    }

    fn countSelection(context: *anyopaque) usize {
        const self: *NoopList = @ptrCast(@alignCast(context));
        return self.count;
    }

    fn getBoundary(context: *anyopaque) mod.ListScrollBoundary {
        const self: *NoopList = @ptrCast(@alignCast(context));
        return self.boundary;
    }

    fn hasFocus(context: *anyopaque) bool {
        const self: *NoopList = @ptrCast(@alignCast(context));
        return self.focus_row;
    }

    fn hasStickyFocus(context: *anyopaque) bool {
        const self: *NoopList = @ptrCast(@alignCast(context));
        return self.sticky_focused;
    }
};

const HorizontalScrollingConfiguration = struct {
    registry: *configuration_registry.ConfigurationRegistry,
    service: *configuration_service_mod.ConfigurationService,
    api: configuration.IConfigurationService,

    fn init(allocator: std.mem.Allocator) !HorizontalScrollingConfiguration {
        const registry = try configuration_registry.ConfigurationRegistry.init(allocator);
        errdefer registry.deinit();
        try registry.registerConfiguration("_listServiceHorizontalScrollingTest", &.{
            .{
                .key = mod.horizontal_scrolling_setting_key,
                .default = .{ .bool = false },
            },
            .{
                .key = mod.mouse_wheel_scroll_sensitivity_setting_key,
                .default = .{ .integer = 1 },
            },
            .{
                .key = mod.fast_scroll_sensitivity_setting_key,
                .default = .{ .integer = 5 },
            },
            .{
                .key = mod.scroll_by_page_setting_key,
                .default = .{ .bool = false },
            },
            .{
                .key = mod.smooth_scrolling_setting_key,
                .default = .{ .bool = false },
            },
        });
        const service = try configuration_service_mod.ConfigurationService.init(allocator, registry);
        errdefer service.deinit();
        try service.initialize();
        var api = service.interface();
        api.on_did_change_configuration = &service.onDidChange;
        return .{ .registry = registry, .service = service, .api = api };
    }

    fn deinit(self: *HorizontalScrollingConfiguration) void {
        self.service.deinit();
        self.registry.deinit();
    }

    fn set(self: *HorizontalScrollingConfiguration, enabled: bool) !void {
        try self.service.updateValue(mod.horizontal_scrolling_setting_key, .{ .bool = enabled }, .USER);
    }

    fn setMouseWheelScrollSensitivity(self: *HorizontalScrollingConfiguration, value: f64) !void {
        try self.service.updateValue(
            mod.mouse_wheel_scroll_sensitivity_setting_key,
            .{ .float = value },
            .USER,
        );
    }

    fn setFastScrollSensitivity(self: *HorizontalScrollingConfiguration, value: f64) !void {
        try self.service.updateValue(
            mod.fast_scroll_sensitivity_setting_key,
            .{ .float = value },
            .USER,
        );
    }

    fn setScrollByPage(self: *HorizontalScrollingConfiguration, enabled: bool) !void {
        try self.service.updateValue(mod.scroll_by_page_setting_key, .{ .bool = enabled }, .USER);
    }

    fn setSmoothScrolling(self: *HorizontalScrollingConfiguration, enabled: bool) !void {
        try self.service.updateValue(mod.smooth_scrolling_setting_key, .{ .bool = enabled }, .USER);
    }
};

test "ListService remembers last focused list across blur and forgets disposed widget" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = mod.ListFocus.init(std.testing.allocator);
    defer first.deinit();
    var second = mod.ListFocus.init(std.testing.allocator);
    const noop = struct {
        fn run(_: *anyopaque, _: mod.Navigation) !void {}
    }.run;
    try service.register(.{ .context = &first, .focus = &first, .run = noop });
    try service.register(.{ .context = &second, .focus = &second, .run = noop });
    try std.testing.expect(service.lastFocusedList() == null);
    first.setFocused(true);
    first.setFocused(false);
    try std.testing.expect(service.lastFocusedList().?.focus == &first);
    second.setFocused(true);
    try std.testing.expect(service.lastFocusedList().?.focus == &second);
    second.deinit();
    try std.testing.expect(service.lastFocusedList() == null);
}

test "ListService registration stores optional extra context key handles" {
    var keys = contextkey.ContextKeyService.init(std.testing.allocator);
    defer keys.deinit();
    const first_key = try keys.createKey("list.extra.one", .{ .boolean = false });
    const second_key = try keys.createKey("list.extra.two", .{ .boolean = true });
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var list = NoopList.init(std.testing.allocator, false);
    try service.registerWithExtraContextKeys(.{
        .context = &list,
        .focus = &list.focus,
        .run = NoopList.run,
    }, &.{ first_key, second_key });
    try std.testing.expectEqual(@as(usize, 1), service.lists.items.len);
    const stored = service.lists.items[0].widget.extra_context_keys;
    try std.testing.expectEqual(@as(usize, 2), stored.len);
    try std.testing.expect(stored[0].context == first_key.context);
    try std.testing.expect(stored[1].context == second_key.context);
    try std.testing.expectError(error.ListAlreadyRegistered, service.register(.{
        .context = &list,
        .focus = &list.focus,
        .run = NoopList.run,
    }));
    list.deinit();
    try std.testing.expectEqual(@as(usize, 0), service.lists.items.len);
}

test "getSelectionKeyboardEvent carries preserveFocus, pinned and forceEvent metadata" {
    const event = mod.getSelectionKeyboardEvent(false, true);
    try std.testing.expectEqual(ui.Key.enter, event.key);
    try std.testing.expectEqual(@as(?bool, false), event.selectionPreserveFocus());
    try std.testing.expectEqual(@as(?bool, true), event.selectionPinned());
    try std.testing.expect(event.selectionForceEvent());

    const down = mod.getSelectionKeyboardEventWithKey(.down, null, null);
    try std.testing.expectEqual(ui.Key.down, down.key);
    try std.testing.expect(down.selectionPreserveFocus() == null);
    try std.testing.expect(down.selectionPinned() == null);
    try std.testing.expect(down.selectionForceEvent());

    const select_event = (mod.Navigation.select).keyboardEvent(true, false);
    try std.testing.expectEqual(ui.Key.enter, select_event.key);
    try std.testing.expectEqual(@as(?bool, true), select_event.selectionPreserveFocus());
    try std.testing.expectEqual(@as(?bool, false), select_event.selectionPinned());
    try std.testing.expect(select_event.selectionForceEvent());
    const focus_event = (mod.Navigation.focus_next).keyboardEvent(null, null);
    try std.testing.expect(!focus_event.selectionForceEvent());
    try std.testing.expectEqual(ui.Key.down, focus_event.key);
}

test "ListService notifies focus changes for registered list focus handles" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = mod.ListFocus.init(std.testing.allocator);
    defer first.deinit();
    var changes: usize = 0;
    const Counter = struct {
        fn changed(_: void, count: *usize) !void {
            count.* += 1;
        }
    };
    const listener = try service.on_did_change_focus.listen(&changes, Counter.changed);
    defer service.on_did_change_focus.unlisten(listener);
    const noop = struct {
        fn run(_: *anyopaque, _: mod.Navigation) !void {}
    }.run;
    try service.register(.{ .context = &first, .focus = &first, .run = noop });
    first.setFocused(true);
    first.setFocused(true);
    first.setFocused(false);
    try std.testing.expectEqual(@as(usize, 2), changes);
    try std.testing.expect(service.lastFocusedList().?.focus == &first);
}

test "ListService binds multiSelectModifier and updates registered ListWidget controllers" {
    const allocator = std.testing.allocator;
    const registry = try configuration_registry.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfiguration("_listServiceTest", &.{
        .{
            .key = mod.multiple_select_modifier_setting_key,
            .default = .{ .string = "ctrlCmd" },
        },
    });
    const config = try configuration_service_mod.ConfigurationService.init(allocator, registry);
    defer config.deinit();
    try config.initialize();
    var config_api = config.interface();
    config_api.on_did_change_configuration = &config.onDidChange;

    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindConfiguration(config_api);

    var widget = list_widget_mod.ListWidget.init(allocator, .{
        .context = @ptrCast(&workbench_paged_delegate_context),
        .get_height = workbenchPagedHeight,
        .get_template_id = workbenchPagedTemplateId,
    });
    defer widget.deinit();
    var focus = mod.ListFocus.init(allocator);
    defer focus.deinit();
    try service.register(.{
        .context = &widget,
        .focus = &focus,
        .run = NoopList.run,
        .list_widget = &widget,
    });
    var controller = widget.multiple_selection_controller orelse return error.MissingMultipleSelectionController;
    try std.testing.expect(controller.context == @as(*anyopaque, @ptrCast(&service.multiple_selection_controller)));

    var alt_event = ui.MouseEvent{ .mods = .{ .alt = true } };
    var ctrl_event = ui.MouseEvent{ .mods = .{ .ctrl = true } };
    try std.testing.expect(!controller.is_selection_single_change_event(controller.context, &alt_event));
    try std.testing.expect(controller.is_selection_single_change_event(controller.context, &ctrl_event));

    try config.updateValue(mod.multiple_select_modifier_setting_key, .{ .string = "alt" }, .USER);
    try std.testing.expect(controller.is_selection_single_change_event(controller.context, &alt_event));
    try std.testing.expect(!controller.is_selection_single_change_event(controller.context, &ctrl_event));

    try config.updateValue(mod.multiple_select_modifier_setting_key, .{ .string = "ctrlCmd" }, .USER);
    try std.testing.expect(!controller.is_selection_single_change_event(controller.context, &alt_event));
    try std.testing.expect(controller.is_selection_single_change_event(controller.context, &ctrl_event));
}

test "ListService re-reads multiSelectModifier after a configuration reset" {
    const allocator = std.testing.allocator;
    const registry = try configuration_registry.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfiguration("_listServiceResetTest", &.{
        .{
            .key = mod.multiple_select_modifier_setting_key,
            .default = .{ .string = "ctrlCmd" },
        },
    });
    const config = try configuration_service_mod.ConfigurationService.init(allocator, registry);
    defer config.deinit();
    try config.initialize();
    var config_api = config.interface();
    config_api.on_did_change_configuration = &config.onDidChange;

    try config.updateValue(mod.multiple_select_modifier_setting_key, .{ .string = "alt" }, .USER);
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindConfiguration(config_api);
    try std.testing.expect(service.multiple_selection_controller.use_alt_as_multiple_selection_modifier);

    // ConfigurationServiceBinding emits a keyless reset whenever the native
    // configuration source is replaced, matching a full settings reload. The
    // reloaded source can have a different value without a per-key change.
    config.user.removeValue(mod.multiple_select_modifier_setting_key);
    config_api.on_did_change_configuration.?.fire(.{ .source = .DEFAULT, .keys = &.{} }) catch {};
    try std.testing.expect(!service.multiple_selection_controller.use_alt_as_multiple_selection_modifier);
}

test "ListService applies horizontalScrolling to registered ListWidgets and tracks configuration" {
    const allocator = std.testing.allocator;
    var config = try HorizontalScrollingConfiguration.init(allocator);
    defer config.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindConfiguration(config.api);

    var widget = list_widget_mod.ListWidget.init(allocator, .{
        .context = @ptrCast(&workbench_paged_delegate_context),
        .get_height = workbenchPagedHeight,
        .get_template_id = workbenchPagedTemplateId,
    });
    defer widget.deinit();
    var focus = mod.ListFocus.init(allocator);
    defer focus.deinit();
    try service.register(.{
        .context = &widget,
        .focus = &focus,
        .run = NoopList.run,
        .list_widget = &widget,
    });
    try std.testing.expect(!widget.view.horizontal_scrolling);

    try config.set(true);
    try std.testing.expect(widget.view.horizontal_scrolling);

    // A keyless reset represents replacing the native configuration service.
    config.service.user.removeValue(mod.horizontal_scrolling_setting_key);
    config.api.on_did_change_configuration.?.fire(.{ .source = .DEFAULT, .keys = &.{} }) catch {};
    try std.testing.expect(!widget.view.horizontal_scrolling);

    try config.set(true);
    var second = list_widget_mod.ListWidget.init(allocator, .{
        .context = @ptrCast(&workbench_paged_delegate_context),
        .get_height = workbenchPagedHeight,
        .get_template_id = workbenchPagedTemplateId,
    });
    defer second.deinit();
    var second_focus = mod.ListFocus.init(allocator);
    defer second_focus.deinit();
    try service.register(.{
        .context = &second,
        .focus = &second_focus,
        .run = NoopList.run,
        .list_widget = &second,
    });
    try std.testing.expect(second.view.horizontal_scrolling);

    try config.set(false);
    try std.testing.expect(!widget.view.horizontal_scrolling);
    try std.testing.expect(!second.view.horizontal_scrolling);
}

test "ListService applies wheel scroll sensitivities to registered ListWidgets and tracks configuration" {
    const allocator = std.testing.allocator;
    var config = try HorizontalScrollingConfiguration.init(allocator);
    defer config.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindConfiguration(config.api);

    var widget = list_widget_mod.ListWidget.init(allocator, .{
        .context = @ptrCast(&workbench_paged_delegate_context),
        .get_height = workbenchPagedHeight,
        .get_template_id = workbenchPagedTemplateId,
    });
    defer widget.deinit();
    var focus = mod.ListFocus.init(allocator);
    defer focus.deinit();
    try service.register(.{
        .context = &widget,
        .focus = &focus,
        .run = NoopList.run,
        .list_widget = &widget,
    });
    try std.testing.expectEqual(@as(f64, 1), widget.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 5), widget.view.fast_scroll_sensitivity);

    try config.setMouseWheelScrollSensitivity(2);
    try std.testing.expectEqual(@as(f64, 2), widget.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 5), widget.view.fast_scroll_sensitivity);
    try config.setFastScrollSensitivity(3);
    try std.testing.expectEqual(@as(f64, 3), widget.view.fast_scroll_sensitivity);

    // Config overrides caller-supplied ListWidget options, matching upstream
    // `toWorkbenchListOptions`, which always writes these two fields.
    var explicit = try list_widget_mod.ListWidget.initWithOptions(
        allocator,
        .{
            .context = @ptrCast(&workbench_paged_delegate_context),
            .get_height = workbenchPagedHeight,
            .get_template_id = workbenchPagedTemplateId,
        },
        .{
            .mouse_wheel_scroll_sensitivity = 7,
            .fast_scroll_sensitivity = 9,
        },
    );
    defer explicit.deinit();
    var explicit_focus = mod.ListFocus.init(allocator);
    defer explicit_focus.deinit();
    try service.register(.{
        .context = &explicit,
        .focus = &explicit_focus,
        .run = NoopList.run,
        .list_widget = &explicit,
    });
    try std.testing.expectEqual(@as(f64, 2), explicit.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 3), explicit.view.fast_scroll_sensitivity);

    // Keyless reset re-reads the defaults when the user values are removed.
    config.service.user.removeValue(mod.mouse_wheel_scroll_sensitivity_setting_key);
    config.service.user.removeValue(mod.fast_scroll_sensitivity_setting_key);
    config.api.on_did_change_configuration.?.fire(.{ .source = .DEFAULT, .keys = &.{} }) catch {};
    try std.testing.expectEqual(@as(f64, 1), widget.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 5), widget.view.fast_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 1), explicit.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 5), explicit.view.fast_scroll_sensitivity);
}

test "ListService applies scrollByPage to registered list widgets and option sinks" {
    const allocator = std.testing.allocator;
    var config = try HorizontalScrollingConfiguration.init(allocator);
    defer config.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindConfiguration(config.api);

    var widget = list_widget_mod.ListWidget.init(allocator, .{
        .context = @ptrCast(&workbench_paged_delegate_context),
        .get_height = workbenchPagedHeight,
        .get_template_id = workbenchPagedTemplateId,
    });
    defer widget.deinit();
    var focus = mod.ListFocus.init(allocator);
    defer focus.deinit();
    try service.register(.{
        .context = &widget,
        .focus = &focus,
        .run = NoopList.run,
        .list_widget = &widget,
    });
    try std.testing.expect(!widget.view.scroll_by_page);

    const OptionsSink = struct {
        scroll_by_page: bool = false,

        fn apply(context: *anyopaque, options: list_widget_mod.OptionsUpdate) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (options.scroll_by_page) |value| self.scroll_by_page = value;
        }
    };
    var sink = OptionsSink{};
    var sink_focus = mod.ListFocus.init(allocator);
    defer sink_focus.deinit();
    try service.register(.{
        .context = &sink,
        .focus = &sink_focus,
        .run = NoopList.run,
        .update_options = OptionsSink.apply,
    });
    try std.testing.expect(!sink.scroll_by_page);

    try config.setScrollByPage(true);
    try std.testing.expect(widget.view.scroll_by_page);
    try std.testing.expect(sink.scroll_by_page);

    config.service.user.removeValue(mod.scroll_by_page_setting_key);
    config.api.on_did_change_configuration.?.fire(.{ .source = .DEFAULT, .keys = &.{} }) catch {};
    try std.testing.expect(!widget.view.scroll_by_page);
    try std.testing.expect(!sink.scroll_by_page);
}

test "ListService stores smoothScrolling option state on registered list views" {
    const allocator = std.testing.allocator;
    var config = try HorizontalScrollingConfiguration.init(allocator);
    defer config.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindConfiguration(config.api);
    var widget = list_widget_mod.ListWidget.init(allocator, .{
        .context = @ptrCast(&workbench_paged_delegate_context),
        .get_height = workbenchPagedHeight,
        .get_template_id = workbenchPagedTemplateId,
    });
    defer widget.deinit();
    var focus = mod.ListFocus.init(allocator);
    defer focus.deinit();
    try service.register(.{
        .context = &widget,
        .focus = &focus,
        .run = NoopList.run,
        .list_widget = &widget,
    });
    try std.testing.expect(!widget.view.smooth_scrolling);
    try config.setSmoothScrolling(true);
    try std.testing.expect(widget.view.smooth_scrolling);
    config.service.user.removeValue(mod.smooth_scrolling_setting_key);
    config.api.on_did_change_configuration.?.fire(.{ .source = .DEFAULT, .keys = &.{} }) catch {};
    try std.testing.expect(!widget.view.smooth_scrolling);
}

test "ListService applies shared workbench.tree settings and keeps explicit overrides" {
    const allocator = std.testing.allocator;
    const registry = try configuration_registry.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfiguration("_listServiceTreeTest", &.{
        .{ .key = mod.tree_indent_setting_key, .default = .{ .integer = 2 } },
        .{ .key = mod.tree_render_indent_guides_setting_key, .default = .{ .string = "onHover" } },
        .{ .key = mod.tree_expand_mode_setting_key, .default = .{ .string = "singleClick" } },
        .{ .key = mod.tree_enable_sticky_scroll_setting_key, .default = .{ .bool = true } },
    });
    const config = try configuration_service_mod.ConfigurationService.init(allocator, registry);
    defer config.deinit();
    try config.initialize();
    var config_api = config.interface();
    config_api.on_did_change_configuration = &config.onDidChange;

    const Sink = struct {
        update: abstract_tree.OptionsUpdate = .{},
        fn apply(context: *anyopaque, update: abstract_tree.OptionsUpdate) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.update = update;
        }
    };
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindConfiguration(config_api);
    var sink = Sink{};
    var focus = mod.ListFocus.init(allocator);
    defer focus.deinit();
    try service.register(.{
        .context = &sink,
        .focus = &focus,
        .run = NoopList.run,
        .update_tree_options = Sink.apply,
    });
    try std.testing.expectEqual(@as(?usize, 2), sink.update.indent);
    try std.testing.expectEqual(abstract_tree.RenderIndentGuides.on_hover, sink.update.render_indent_guides.?);
    try std.testing.expectEqual(@as(?bool, false), sink.update.expand_only_on_twistie_click);
    try std.testing.expectEqual(@as(?bool, true), sink.update.enable_sticky_scroll);

    try config.updateValue(mod.tree_indent_setting_key, .{ .integer = 4 }, .USER);
    try config.updateValue(mod.tree_render_indent_guides_setting_key, .{ .string = "always" }, .USER);
    try config.updateValue(mod.tree_expand_mode_setting_key, .{ .string = "doubleClick" }, .USER);
    try config.updateValue(mod.tree_enable_sticky_scroll_setting_key, .{ .bool = false }, .USER);
    try std.testing.expectEqual(@as(?usize, 4), sink.update.indent);
    try std.testing.expectEqual(abstract_tree.RenderIndentGuides.always, sink.update.render_indent_guides.?);
    try std.testing.expectEqual(@as(?bool, true), sink.update.expand_only_on_twistie_click);
    try std.testing.expectEqual(@as(?bool, false), sink.update.enable_sticky_scroll);

    var explicit_sink = Sink{};
    var explicit_focus = mod.ListFocus.init(allocator);
    defer explicit_focus.deinit();
    try service.register(.{
        .context = &explicit_sink,
        .focus = &explicit_focus,
        .run = NoopList.run,
        .update_tree_options = Sink.apply,
        .tree_options_overrides = .{
            .indent = true,
            .render_indent_guides = true,
            .expand_only_on_twistie_click = true,
            .enable_sticky_scroll = true,
        },
    });
    try std.testing.expect(explicit_sink.update.indent == null);
    try std.testing.expect(explicit_sink.update.render_indent_guides == null);
    try std.testing.expect(explicit_sink.update.expand_only_on_twistie_click == null);
    try std.testing.expect(explicit_sink.update.enable_sticky_scroll == null);

    config.user.removeValue(mod.tree_indent_setting_key);
    config.user.removeValue(mod.tree_render_indent_guides_setting_key);
    config.user.removeValue(mod.tree_expand_mode_setting_key);
    config.user.removeValue(mod.tree_enable_sticky_scroll_setting_key);
    config_api.on_did_change_configuration.?.fire(.{ .source = .DEFAULT, .keys = &.{} }) catch {};
    try std.testing.expectEqual(@as(?usize, 2), sink.update.indent);
    try std.testing.expectEqual(abstract_tree.RenderIndentGuides.on_hover, sink.update.render_indent_guides.?);
    try std.testing.expectEqual(@as(?bool, false), sink.update.expand_only_on_twistie_click);
    try std.testing.expectEqual(@as(?bool, true), sink.update.enable_sticky_scroll);
}

test "ListService clearSelection clears or collapses the focused ListWidget" {
    const allocator = std.testing.allocator;
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    var items: [8]PagedTestItem = undefined;
    var elements: [8]list_mod.Element = undefined;
    for (&items, &elements, 0..) |*item, *element, index| {
        item.* = .{ .label = @intCast('a' + index) };
        element.* = @ptrCast(item);
    }

    var clear_widget = list_widget_mod.ListWidget.init(allocator, workbenchPagedDelegate());
    defer clear_widget.deinit();
    var clear_focus = mod.ListFocus.init(allocator);
    defer clear_focus.deinit();
    try clear_widget.splice(0, 0, &elements);
    try service.register(.{
        .context = &clear_widget,
        .focus = &clear_focus,
        .run = NoopList.run,
        .list_widget = &clear_widget,
    });
    clear_focus.setFocused(true);
    clear_widget.setSelectionArray(&.{ 1, 3, 5 });
    clear_widget.anchor = 3;
    service.clearSelection();
    try std.testing.expectEqualSlices(usize, &.{}, clear_widget.getSelection());
    try std.testing.expect(clear_widget.anchor == null);

    var nav_widget = list_widget_mod.ListWidget.init(allocator, workbenchPagedDelegate());
    defer nav_widget.deinit();
    var nav_focus = mod.ListFocus.init(allocator);
    defer nav_focus.deinit();
    try nav_widget.splice(0, 0, &elements);
    try service.register(.{
        .context = &nav_widget,
        .focus = &nav_focus,
        .run = NoopList.run,
        .list_widget = &nav_widget,
        .selection_navigation = true,
    });
    nav_focus.setFocused(true);
    nav_widget.setSelectionArray(&.{ 1, 3, 5 });
    nav_widget.anchor = 3;
    service.clearSelection();
    try std.testing.expectEqualSlices(usize, &.{1}, nav_widget.getSelection());
    try std.testing.expect(nav_widget.anchor == null);
}

test "WorkbenchList evaluates listHasSelectionOrFocus from selection and focus" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = NoopList.init(std.testing.allocator, false);
    defer first.deinit();
    var second = NoopList.init(std.testing.allocator, true);
    defer second.deinit();
    try service.register(.{
        .context = &first,
        .focus = &first.focus,
        .run = NoopList.run,
        .has_selection = NoopList.hasSelection,
        .has_focus = NoopList.hasFocus,
    });
    try service.register(.{
        .context = &second,
        .focus = &second.focus,
        .run = NoopList.run,
        .has_selection = NoopList.hasSelection,
        .has_focus = NoopList.hasFocus,
    });

    try std.testing.expect(!service.hasSelectionOrFocus());
    first.focus.setFocused(true);
    try std.testing.expect(!service.hasSelectionOrFocus());
    first.focus_row = true;
    try std.testing.expect(service.hasSelectionOrFocus());
    first.focus_row = false;
    first.focus.setFocused(false);
    try std.testing.expect(!service.hasSelectionOrFocus());

    first.selected = true;
    try std.testing.expect(service.hasSelectionOrFocus());
    second.focus.setFocused(true);
    second.selected = false;
    try std.testing.expect(!service.hasSelectionOrFocus());
    second.focus_row = true;
    try std.testing.expect(service.hasSelectionOrFocus());
    second.focus_row = false;
    second.focus.setFocused(false);
    try std.testing.expect(!service.hasSelectionOrFocus());
    first.focus.setFocused(true);
    first.focus.setFocused(false);
    try std.testing.expect(service.hasSelectionOrFocus());
}

test "ListService stickyScrollFocused reads the last focused widget predicate" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = NoopList.init(std.testing.allocator, false);
    defer first.deinit();
    var second = NoopList.init(std.testing.allocator, false);
    defer second.deinit();
    try service.register(.{
        .context = &first,
        .focus = &first.focus,
        .run = NoopList.run,
        .sticky_scroll_focused = NoopList.hasStickyFocus,
    });
    try service.register(.{
        .context = &second,
        .focus = &second.focus,
        .run = NoopList.run,
        .sticky_scroll_focused = NoopList.hasStickyFocus,
    });

    try std.testing.expect(!service.stickyScrollFocused());
    first.focus.setFocused(true);
    first.sticky_focused = true;
    try std.testing.expect(service.stickyScrollFocused());
    second.focus.setFocused(true);
    try std.testing.expect(!service.stickyScrollFocused());
    second.sticky_focused = true;
    try std.testing.expect(service.stickyScrollFocused());
    first.focus.setFocused(false);
    first.focus.setFocused(true);
    try std.testing.expect(service.stickyScrollFocused());
    first.sticky_focused = false;
    try std.testing.expect(!service.stickyScrollFocused());
}

test "WorkbenchList selection changes notify the list service" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var list = NoopList.init(std.testing.allocator, false);
    defer list.deinit();
    var changes: usize = 0;
    const Counter = struct {
        fn changed(_: void, count: *usize) !void {
            count.* += 1;
        }
    };
    const listener = try service.on_did_change_selection.listen(&changes, Counter.changed);
    defer service.on_did_change_selection.unlisten(listener);
    try service.register(.{
        .context = &list,
        .focus = &list.focus,
        .run = NoopList.run,
        .has_selection = NoopList.hasSelection,
        .has_focus = NoopList.hasFocus,
    });
    try std.testing.expect(!service.hasSelectionOrFocus());
    list.focus.setFocused(true);
    try std.testing.expect(!service.hasSelectionOrFocus());
    try std.testing.expectEqual(@as(usize, 0), changes);
    list.selected = true;
    list.focus.notifySelectionChanged();
    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expect(service.hasSelectionOrFocus());
    list.focus.setFocused(false);
    try std.testing.expect(service.hasSelectionOrFocus());
    list.selected = false;
    list.focus.notifySelectionChanged();
    try std.testing.expectEqual(@as(usize, 2), changes);
    try std.testing.expect(!service.hasSelectionOrFocus());
}

test "WorkbenchList exposes double and multi selection state plus list options" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    try std.testing.expectEqual(@as(usize, 0), service.selectionCount());
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(!service.hasMultiSelection());
    try std.testing.expect(service.supportsMultiselect());
    try std.testing.expect(!service.selectionNavigation());

    var list = NoopList.init(std.testing.allocator, false);
    defer list.deinit();
    list.multiple_selection_support = true;
    list.selection_navigation = true;
    try service.register(.{
        .context = &list,
        .focus = &list.focus,
        .run = NoopList.run,
        .selection_count = NoopList.countSelection,
        .multiple_selection_support = list.multiple_selection_support,
        .selection_navigation = list.selection_navigation,
    });
    list.focus.setFocused(true);
    try std.testing.expectEqual(@as(usize, 0), service.selectionCount());
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(!service.hasMultiSelection());
    try std.testing.expect(service.supportsMultiselect());
    try std.testing.expect(service.selectionNavigation());

    list.count = 1;
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(!service.hasMultiSelection());
    list.count = 2;
    try std.testing.expect(service.hasDoubleSelection());
    try std.testing.expect(service.hasMultiSelection());
    try std.testing.expect(service.hasSelectionOrFocus());
    list.count = 3;
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(service.hasMultiSelection());

    var single = NoopList.init(std.testing.allocator, false);
    defer single.deinit();
    single.count = 1;
    single.multiple_selection_support = false;
    single.selection_navigation = false;
    try service.register(.{
        .context = &single,
        .focus = &single.focus,
        .run = NoopList.run,
        .selection_count = NoopList.countSelection,
        .multiple_selection_support = single.multiple_selection_support,
        .selection_navigation = single.selection_navigation,
    });
    single.focus.setFocused(true);
    try std.testing.expectEqual(@as(usize, 1), service.selectionCount());
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(!service.hasMultiSelection());
    try std.testing.expect(!service.supportsMultiselect());
    try std.testing.expect(!service.selectionNavigation());
}

test "WorkbenchList scroll boundary metrics match the scroll observer threshold" {
    try std.testing.expectEqual(mod.ListScrollBoundary.both, mod.scrollBoundaryFor(0, 10, 10));
    try std.testing.expectEqual(mod.ListScrollBoundary.top, mod.scrollBoundaryFor(0, 10, 4));
    try std.testing.expectEqual(mod.ListScrollBoundary.bottom, mod.scrollBoundaryFor(6, 10, 4));
    try std.testing.expectEqual(mod.ListScrollBoundary.none, mod.scrollBoundaryFor(2, 10, 4));
    try std.testing.expectEqual(mod.ListScrollBoundary.both, mod.scrollBoundaryFor(0, 0, 4));
    try std.testing.expectEqual(mod.ListScrollBoundary.none, mod.scrollBoundaryFor(0.5, 10, 4));
}

test "WorkbenchList exposes scroll boundary and find support from the focused list" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var list = NoopList.init(std.testing.allocator, false);
    defer list.deinit();
    list.boundary = .top;
    list.supports_find = false;
    try service.register(.{
        .context = &list,
        .focus = &list.focus,
        .run = NoopList.run,
        .scroll_boundary = NoopList.getBoundary,
        .supports_find = list.supports_find,
    });
    try std.testing.expectEqual(mod.ListScrollBoundary.none, service.scrollAtBoundary());
    try std.testing.expect(service.supportsFind());
    list.focus.setFocused(true);
    try std.testing.expectEqual(mod.ListScrollBoundary.top, service.scrollAtBoundary());
    try std.testing.expect(!service.supportsFind());
    list.boundary = .bottom;
    list.focus.notifyScrollChanged();
    try std.testing.expectEqual(mod.ListScrollBoundary.bottom, service.scrollAtBoundary());

    var keys = contextkey.ContextKeyService.init(std.testing.allocator);
    defer keys.deinit();
    const at = try keys.createKey("listScrollAtBoundary", .{ .string = "top" });
    try std.testing.expect(keys.contextMatchesRules(&mod.scroll_at_top_context_key));
    try std.testing.expect(!keys.contextMatchesRules(&mod.scroll_at_bottom_context_key));
    at.set(.{ .string = "both" });
    try std.testing.expect(keys.contextMatchesRules(&mod.scroll_at_top_context_key));
    try std.testing.expect(keys.contextMatchesRules(&mod.scroll_at_bottom_context_key));
    at.set(.{ .string = "none" });
    try std.testing.expect(!keys.contextMatchesRules(&mod.scroll_at_top_context_key));
    try std.testing.expect(!keys.contextMatchesRules(&mod.scroll_at_bottom_context_key));
}

var workbench_table_project_context: u8 = 0;
var workbench_table_template_context: u8 = 0;
var workbench_table_template_stub: u8 = 0;
var workbench_table_delegate_context: u8 = 0;
var workbench_paged_template_context: u8 = 0;
var workbench_paged_template_stub: u8 = 0;
var workbench_paged_delegate_context: u8 = 0;

const PagedTestItem = struct {
    label: u8,
};

const PagedTestModel = struct {
    items: [3]PagedTestItem = .{
        .{ .label = 'a' },
        .{ .label = 'b' },
        .{ .label = 'c' },
    },

    fn interface(self: *PagedTestModel) list_paging.IPagedModel(*PagedTestItem) {
        return .{
            .context = @ptrCast(self),
            .length = length,
            .is_resolved = isResolved,
            .get = get,
            .resolve = resolve,
        };
    }

    fn length(_: *anyopaque) usize {
        return 3;
    }

    fn isResolved(_: *anyopaque, _: usize) bool {
        return true;
    }

    fn get(context: *anyopaque, index: usize) *PagedTestItem {
        const self: *PagedTestModel = @ptrCast(@alignCast(context));
        return &self.items[index];
    }

    fn resolve(
        _: *anyopaque,
        _: usize,
        _: list_paging.CancellationToken,
        _: list_paging.ResolveCompletion(*PagedTestItem),
    ) anyerror!void {}
};

fn workbenchPagedTemplate(_: *anyopaque, _: *ui.Node) anyerror!*anyopaque {
    return @ptrCast(&workbench_paged_template_stub);
}

fn workbenchPagedElement(
    _: *anyopaque,
    _: *PagedTestItem,
    _: usize,
    _: *anyopaque,
    _: ui.RowDetails,
) anyerror!void {}

fn workbenchPagedPlaceholder(_: *anyopaque, _: usize, _: *anyopaque) anyerror!void {}

fn workbenchPagedHeight(_: *anyopaque, _: list_mod.Element) f64 {
    return 1;
}

fn workbenchPagedTemplateId(_: *anyopaque, _: list_mod.Element) usize {
    return 1;
}

fn workbenchPagedRenderer() list_paging.IPagedRenderer(*PagedTestItem) {
    return .{
        .context = @ptrCast(&workbench_paged_template_context),
        .template_id = 1,
        .render_template = workbenchPagedTemplate,
        .render_element = workbenchPagedElement,
        .render_placeholder = workbenchPagedPlaceholder,
    };
}

fn workbenchTableProject(_: *anyopaque, row: table_mod.Element) table_mod.Element {
    return row;
}

fn workbenchTableHeight(_: *anyopaque, _: table_mod.Element) f64 {
    return 1;
}

fn workbenchTableCellTemplate(_: *anyopaque, _: *ui.Node) anyerror!*anyopaque {
    return @ptrCast(&workbench_table_template_stub);
}

fn workbenchTableCellElement(
    _: *anyopaque,
    _: table_mod.Element,
    _: usize,
    _: *anyopaque,
    _: ui.RowDetails,
) anyerror!void {}

fn workbenchTableColumn() table_mod.TableColumn {
    return .{
        .label = "Row",
        .template_id = 7,
        .project_context = @ptrCast(&workbench_table_project_context),
        .project = workbenchTableProject,
        .minimum_width = 1,
        .weight = 1,
    };
}

test "WorkbenchTable registers focus, selection and navigation with ListService" {
    const allocator = std.testing.allocator;
    var service = mod.ListService.init(allocator);
    defer service.deinit();

    var table: *mod.WorkbenchTable = undefined;
    {
        const columns = [_]table_mod.TableColumn{workbenchTableColumn()};
        const renderers = [_]table_mod.TableRenderer{.{
            .context = @ptrCast(&workbench_table_template_context),
            .template_id = 7,
            .render_template = workbenchTableCellTemplate,
            .render_element = workbenchTableCellElement,
        }};
        table = try mod.WorkbenchTable.init(
            allocator,
            .{
                .context = @ptrCast(&workbench_table_delegate_context),
                .get_height = workbenchTableHeight,
                .header_row_height = 1,
            },
            &columns,
            &renderers,
            .{},
        );
        defer table.deinit();

        var rows = [_]u8{ 1, 2, 3 };
        const elements = [_]table_mod.Element{
            @ptrCast(&rows[0]),
            @ptrCast(&rows[1]),
            @ptrCast(&rows[2]),
        };
        try table.table.splice(0, 0, &elements);
        try table.attachList(&service);
        try std.testing.expect(table.table.list.multiple_selection_controller != null);

        var selection_changes: usize = 0;
        const Counter = struct {
            fn changed(_: void, count: *usize) !void {
                count.* += 1;
            }
        };
        const listener = try service.on_did_change_selection.listen(&selection_changes, Counter.changed);
        defer service.on_did_change_selection.unlisten(listener);

        table.domFocus();
        try std.testing.expect(service.lastFocusedList().?.focus == &table.focus);
        try std.testing.expect(!service.hasSelectionOrFocus());
        try std.testing.expect(service.supportsMultiselect());
        try std.testing.expect(!service.selectionNavigation());

        table.table.setSelection(&.{ 0, 2 });
        try std.testing.expectEqual(@as(usize, 1), selection_changes);
        try std.testing.expectEqual(@as(usize, 2), service.selectionCount());
        try std.testing.expect(service.hasDoubleSelection());
        try std.testing.expect(service.hasMultiSelection());

        var widget = table.workbenchWidget();
        try widget.run(widget.context, .focus_next);
        try std.testing.expectEqualSlices(usize, &.{1}, table.table.getSelection());

        try table.updateOptions(.{ .multiple_selection_support = false });
        try std.testing.expect(!service.supportsMultiselect());
        try std.testing.expect(!table.table.list.multiple_selection_support);
    }
    try std.testing.expect(service.lastFocusedList() == null);
}

test "WorkbenchTable selection navigation option is exposed at registration" {
    const allocator = std.testing.allocator;
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    const columns = [_]table_mod.TableColumn{workbenchTableColumn()};
    const renderers = [_]table_mod.TableRenderer{.{
        .context = @ptrCast(&workbench_table_template_context),
        .template_id = 7,
        .render_template = workbenchTableCellTemplate,
        .render_element = workbenchTableCellElement,
    }};
    var table = try mod.WorkbenchTable.init(
        allocator,
        .{
            .context = @ptrCast(&workbench_table_delegate_context),
            .get_height = workbenchTableHeight,
            .header_row_height = 1,
        },
        &columns,
        &renderers,
        .{ .selection_navigation = true, .table = .{ .multiple_selection_support = false } },
    );
    defer table.deinit();
    try table.attachList(&service);
    table.domFocus();
    try std.testing.expect(service.selectionNavigation());
    try std.testing.expect(!service.supportsMultiselect());

    var rows = [_]u8{ 1, 2, 3 };
    const elements = [_]table_mod.Element{
        @ptrCast(&rows[0]),
        @ptrCast(&rows[1]),
        @ptrCast(&rows[2]),
    };
    try table.table.splice(0, 0, &elements);
    table.table.list.setFocusIndices(&.{0});
    table.table.list.setSelectionArray(&.{0});
    try service.navigate(.focus_next);
    try std.testing.expectEqualSlices(usize, &.{1}, table.table.list.getFocus());
    try std.testing.expectEqualSlices(usize, &.{1}, table.table.list.getSelection());

    table.table.list.setFocusIndices(&.{1});
    table.table.list.setSelectionArray(&.{ 0, 2 });
    try service.navigate(.focus_next);
    try std.testing.expectEqualSlices(usize, &.{2}, table.table.list.getFocus());
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, table.table.list.getSelection());
}

test "WorkbenchTable horizontalScrolling follows configuration unless explicitly set" {
    const allocator = std.testing.allocator;
    var config = try HorizontalScrollingConfiguration.init(allocator);
    defer config.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindConfiguration(config.api);
    const columns = [_]table_mod.TableColumn{workbenchTableColumn()};
    const renderers = [_]table_mod.TableRenderer{.{
        .context = @ptrCast(&workbench_table_template_context),
        .template_id = 7,
        .render_template = workbenchTableCellTemplate,
        .render_element = workbenchTableCellElement,
    }};
    const delegate = table_mod.TableVirtualDelegate{
        .context = @ptrCast(&workbench_table_delegate_context),
        .get_height = workbenchTableHeight,
        .header_row_height = 1,
    };

    const default_table = try mod.WorkbenchTable.init(allocator, delegate, &columns, &renderers, .{});
    defer default_table.deinit();
    const disabled_table = try mod.WorkbenchTable.init(allocator, delegate, &columns, &renderers, .{
        .table = .{ .horizontal_scrolling = false },
    });
    defer disabled_table.deinit();
    const enabled_table = try mod.WorkbenchTable.init(allocator, delegate, &columns, &renderers, .{
        .table = .{ .horizontal_scrolling = true },
    });
    defer enabled_table.deinit();
    try default_table.attachList(&service);
    try disabled_table.attachList(&service);
    try enabled_table.attachList(&service);
    try std.testing.expect(!default_table.table.list.view.horizontal_scrolling);
    try std.testing.expect(!disabled_table.table.list.view.horizontal_scrolling);
    try std.testing.expect(enabled_table.table.list.view.horizontal_scrolling);

    try config.set(true);
    try std.testing.expect(default_table.table.list.view.horizontal_scrolling);
    try std.testing.expect(!disabled_table.table.list.view.horizontal_scrolling);
    try std.testing.expect(enabled_table.table.list.view.horizontal_scrolling);

    try config.set(false);
    try std.testing.expect(!default_table.table.list.view.horizontal_scrolling);
    try std.testing.expect(!disabled_table.table.list.view.horizontal_scrolling);
    try std.testing.expect(enabled_table.table.list.view.horizontal_scrolling);

    try config.setMouseWheelScrollSensitivity(2);
    try config.setFastScrollSensitivity(3);
    try std.testing.expectEqual(@as(f64, 2), default_table.table.list.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 3), default_table.table.list.view.fast_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 2), disabled_table.table.list.view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 3), enabled_table.table.list.view.fast_scroll_sensitivity);

    try config.setScrollByPage(true);
    try std.testing.expect(default_table.table.list.view.scroll_by_page);
    try std.testing.expect(disabled_table.table.list.view.scroll_by_page);
    try std.testing.expect(enabled_table.table.list.view.scroll_by_page);
}

fn workbenchPagedDelegate() list_mod.VirtualDelegate {
    return .{
        .context = @ptrCast(&workbench_paged_delegate_context),
        .get_height = workbenchPagedHeight,
        .get_template_id = workbenchPagedTemplateId,
    };
}

test "WorkbenchPagedList registers focus, selection, scroll and navigation with ListService" {
    const allocator = std.testing.allocator;
    var keys = contextkey.ContextKeyService.init(allocator);
    defer keys.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    var model = PagedTestModel{};
    const renderers = [_]list_paging.IPagedRenderer(*PagedTestItem){workbenchPagedRenderer()};

    {
        const paged = try mod.WorkbenchPagedList(*PagedTestItem).init(
            allocator,
            workbenchPagedDelegate(),
            &renderers,
            model.interface(),
            .{},
        );
        defer paged.deinit();
        try service.bindContextKeyService(&keys);
        try paged.attachList(&service);
        try std.testing.expect(paged.paged.widget().multiple_selection_controller != null);

        var selection_changes: usize = 0;
        var scroll_changes: usize = 0;
        const Counter = struct {
            fn selection(_: void, count: *usize) !void {
                count.* += 1;
            }
            fn scroll(_: void, count: *usize) !void {
                count.* += 1;
            }
        };
        const selection_listener = try service.on_did_change_selection.listen(&selection_changes, Counter.selection);
        defer service.on_did_change_selection.unlisten(selection_listener);
        const scroll_listener = try service.on_did_change_scroll.listen(&scroll_changes, Counter.scroll);
        defer service.on_did_change_scroll.unlisten(scroll_listener);

        paged.domFocus();
        try std.testing.expect(service.lastFocusedList().?.focus == &paged.focus);
        try std.testing.expect(!service.hasSelectionOrFocus());
        try std.testing.expect(service.supportsMultiselect());
        try std.testing.expect(!service.selectionNavigation());
        try std.testing.expect(paged.paged.widget().focused);

        paged.paged.widget().setSelectionArray(&.{ 0, 2 });
        try std.testing.expectEqual(@as(usize, 1), selection_changes);
        try std.testing.expectEqual(@as(usize, 2), service.selectionCount());
        try std.testing.expect(service.hasDoubleSelection());
        try std.testing.expect(service.hasMultiSelection());
        try std.testing.expectEqual(mod.ListScrollBoundary.top, service.scrollAtBoundary());

        paged.paged.widget().view.setViewportHeight(1);
        const scroll_changes_before = scroll_changes;
        paged.paged.widget().view.setScrollTop(2);
        try std.testing.expect(scroll_changes > scroll_changes_before);
        try std.testing.expectEqual(mod.ListScrollBoundary.bottom, service.scrollAtBoundary());

        const widget = paged.workbenchWidget();
        try widget.run(widget.context, .focus_next);
        try std.testing.expectEqualSlices(usize, &.{1}, paged.paged.widget().getSelection());

        try paged.updateOptions(.{ .multiple_selection_support = false });
        try std.testing.expect(!service.supportsMultiselect());
        try std.testing.expect(!paged.paged.widget().multiple_selection_support);
        try std.testing.expect(!keys.getValue("listSupportsMultiselect").boolean);

        try paged.updateOptions(.{ .padding_bottom = 2 });
        try std.testing.expectEqual(@as(f64, 2), paged.paged.widget().view.padding_bottom);
    }
    try std.testing.expect(service.lastFocusedList() == null);
}

test "WorkbenchPagedList applies options and exposes selection navigation at registration" {
    const allocator = std.testing.allocator;
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    var model = PagedTestModel{};
    const renderers = [_]list_paging.IPagedRenderer(*PagedTestItem){workbenchPagedRenderer()};
    const paged = try mod.WorkbenchPagedList(*PagedTestItem).init(
        allocator,
        workbenchPagedDelegate(),
        &renderers,
        model.interface(),
        .{
            .selection_navigation = true,
            .paged = .{
                .horizontal_scrolling = true,
                .padding_bottom = 1.5,
                .multiple_selection_support = false,
                .scroll_by_page = true,
                .mouse_wheel_scroll_sensitivity = 2.5,
                .fast_scroll_sensitivity = 4,
            },
        },
    );
    defer paged.deinit();
    try paged.attachList(&service);
    paged.domFocus();
    try std.testing.expect(service.selectionNavigation());
    try std.testing.expect(!service.supportsMultiselect());
    try std.testing.expect(paged.paged.widget().view.horizontal_scrolling);
    try std.testing.expectEqual(@as(f64, 1.5), paged.paged.widget().view.padding_bottom);
    try std.testing.expect(!paged.paged.widget().multiple_selection_support);
    try std.testing.expect(paged.paged.widget().view.scroll_by_page);
    try std.testing.expectEqual(@as(f64, 2.5), paged.paged.widget().view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 4), paged.paged.widget().view.fast_scroll_sensitivity);
}

test "WorkbenchPagedList horizontalScrolling follows configuration unless explicitly set" {
    const allocator = std.testing.allocator;
    var config = try HorizontalScrollingConfiguration.init(allocator);
    defer config.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindConfiguration(config.api);
    const renderers = [_]list_paging.IPagedRenderer(*PagedTestItem){workbenchPagedRenderer()};
    var default_model = PagedTestModel{};
    var disabled_model = PagedTestModel{};
    var enabled_model = PagedTestModel{};
    const default_paged = try mod.WorkbenchPagedList(*PagedTestItem).init(
        allocator,
        workbenchPagedDelegate(),
        &renderers,
        default_model.interface(),
        .{},
    );
    defer default_paged.deinit();
    const disabled_paged = try mod.WorkbenchPagedList(*PagedTestItem).init(
        allocator,
        workbenchPagedDelegate(),
        &renderers,
        disabled_model.interface(),
        .{ .paged = .{ .horizontal_scrolling = false } },
    );
    defer disabled_paged.deinit();
    const enabled_paged = try mod.WorkbenchPagedList(*PagedTestItem).init(
        allocator,
        workbenchPagedDelegate(),
        &renderers,
        enabled_model.interface(),
        .{ .paged = .{ .horizontal_scrolling = true } },
    );
    defer enabled_paged.deinit();
    try default_paged.attachList(&service);
    try disabled_paged.attachList(&service);
    try enabled_paged.attachList(&service);
    try std.testing.expect(!default_paged.paged.widget().view.horizontal_scrolling);
    try std.testing.expect(!disabled_paged.paged.widget().view.horizontal_scrolling);
    try std.testing.expect(enabled_paged.paged.widget().view.horizontal_scrolling);

    try config.set(true);
    try std.testing.expect(default_paged.paged.widget().view.horizontal_scrolling);
    try std.testing.expect(!disabled_paged.paged.widget().view.horizontal_scrolling);
    try std.testing.expect(enabled_paged.paged.widget().view.horizontal_scrolling);

    try config.set(false);
    try std.testing.expect(!default_paged.paged.widget().view.horizontal_scrolling);
    try std.testing.expect(!disabled_paged.paged.widget().view.horizontal_scrolling);
    try std.testing.expect(enabled_paged.paged.widget().view.horizontal_scrolling);

    try config.setMouseWheelScrollSensitivity(2);
    try config.setFastScrollSensitivity(3);
    try std.testing.expectEqual(@as(f64, 2), default_paged.paged.widget().view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 3), default_paged.paged.widget().view.fast_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 2), disabled_paged.paged.widget().view.mouse_wheel_scroll_sensitivity);
    try std.testing.expectEqual(@as(f64, 3), enabled_paged.paged.widget().view.fast_scroll_sensitivity);

    try config.setScrollByPage(true);
    try std.testing.expect(default_paged.paged.widget().view.scroll_by_page);
    try std.testing.expect(disabled_paged.paged.widget().view.scroll_by_page);
    try std.testing.expect(enabled_paged.paged.widget().view.scroll_by_page);
}

test "ListService navigate follows focus under selection navigation" {
    const NavigationList = struct {
        selection: [4]usize = .{ 0, 0, 0, 0 },
        selection_len: usize = 0,
        focus_index: ?usize = null,
        focus: mod.ListFocus,

        fn init(allocator: std.mem.Allocator) @This() {
            return .{ .focus = mod.ListFocus.init(allocator) };
        }
        fn deinit(self: *@This()) void {
            self.focus.deinit();
        }
        fn setSelection(self: *@This(), indices: []const usize) void {
            self.selection_len = @min(indices.len, self.selection.len);
            @memcpy(self.selection[0..self.selection_len], indices[0..self.selection_len]);
        }
        fn selectionIndices(context: *anyopaque) []const usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.selection[0..self.selection_len];
        }
        fn setSelectionHook(context: *anyopaque, indices: []const usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.setSelection(indices);
        }
        fn focusIndex(context: *anyopaque) ?usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.focus_index;
        }
        fn run(context: *anyopaque, operation: mod.Navigation) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (operation) {
                .focus_previous => {
                    if (self.focus_index) |index| self.focus_index = index -| 1;
                },
                .focus_next => {
                    if (self.focus_index) |index| self.focus_index = @min(index + 1, 3);
                },
                .focus_first, .focus_previous_page => self.focus_index = 0,
                .focus_last, .focus_next_page => self.focus_index = 3,
                else => {},
            }
        }
    };

    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var list = NavigationList.init(std.testing.allocator);
    defer list.deinit();
    try service.register(.{
        .context = &list,
        .focus = &list.focus,
        .run = NavigationList.run,
        .selection_navigation = true,
        .focus_index = NavigationList.focusIndex,
        .selection_indices = NavigationList.selectionIndices,
        .set_selection_indices = NavigationList.setSelectionHook,
    });
    list.focus.setFocused(true);

    list.setSelection(&.{0});
    list.focus_index = 0;
    try service.navigate(.focus_next);
    try std.testing.expectEqual(@as(?usize, 1), list.focus_index);
    try std.testing.expectEqualSlices(usize, &.{1}, NavigationList.selectionIndices(&list));

    list.setSelection(&.{2});
    list.focus_index = 2;
    try service.navigate(.focus_previous);
    try std.testing.expectEqual(@as(?usize, 1), list.focus_index);
    try std.testing.expectEqualSlices(usize, &.{1}, NavigationList.selectionIndices(&list));

    list.setSelection(&.{3});
    list.focus_index = 3;
    try service.navigate(.focus_first);
    try std.testing.expectEqual(@as(?usize, 0), list.focus_index);
    try std.testing.expectEqualSlices(usize, &.{0}, NavigationList.selectionIndices(&list));

    list.setSelection(&.{0});
    list.focus_index = 0;
    try service.navigate(.focus_last);
    try std.testing.expectEqual(@as(?usize, 3), list.focus_index);
    try std.testing.expectEqualSlices(usize, &.{3}, NavigationList.selectionIndices(&list));

    list.setSelection(&.{2});
    list.focus_index = 2;
    try service.navigate(.focus_previous_page);
    try std.testing.expectEqual(@as(?usize, 0), list.focus_index);
    try std.testing.expectEqualSlices(usize, &.{0}, NavigationList.selectionIndices(&list));

    // Multi-selection and a selection that differs from the old focus keep
    // their original rows while focus still moves.
    list.setSelection(&.{ 0, 1 });
    list.focus_index = 1;
    try service.navigate(.focus_next);
    try std.testing.expectEqual(@as(?usize, 2), list.focus_index);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, NavigationList.selectionIndices(&list));

    list.setSelection(&.{2});
    list.focus_index = 0;
    try service.navigate(.focus_next);
    try std.testing.expectEqual(@as(?usize, 1), list.focus_index);
    try std.testing.expectEqualSlices(usize, &.{2}, NavigationList.selectionIndices(&list));

    // Disabled selection navigation runs the focus operation without the
    // updateFocus selection follow.
    service.lists.items[0].widget.selection_navigation = false;
    list.setSelection(&.{0});
    list.focus_index = 0;
    try service.navigate(.focus_next);
    try std.testing.expectEqual(@as(?usize, 1), list.focus_index);
    try std.testing.expectEqualSlices(usize, &.{0}, NavigationList.selectionIndices(&list));
}

test "ListResourceNavigator opens keyboard and pointer selections with metadata" {
    const allocator = std.testing.allocator;
    var widget = list_widget_mod.ListWidget.init(allocator, .{
        .context = @ptrCast(&workbench_paged_delegate_context),
        .get_height = workbenchPagedHeight,
        .get_template_id = workbenchPagedTemplateId,
    });
    defer widget.deinit();

    const Item = struct { label: u8 };
    var items = [_]Item{ .{ .label = 'a' }, .{ .label = 'b' }, .{ .label = 'c' } };
    var elements: [items.len]list_mod.Element = undefined;
    for (&items, &elements) |*item, *element| element.* = @ptrCast(item);
    try widget.splice(0, 0, &elements);
    widget.prepareRender(ui.Rect.fromFloats(0, 0, 10, 3));

    const ElementSource = struct {
        items: []Item,
        fn get(context: *anyopaque, index: usize) ?*Item {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (index >= self.items.len) return null;
            return &self.items[index];
        }
    };
    var source: ElementSource = .{ .items = &items };
    const navigator = try mod.ListResourceNavigator(*Item).init(
        allocator,
        &widget,
        @ptrCast(&source),
        ElementSource.get,
        .{ .open_on_single_click = true },
    );
    var disposed = false;
    defer if (!disposed) navigator.dispose();

    const Capture = struct {
        opened: usize = 0,
        element: ?*Item = null,
        preserve_focus: bool = false,
        pinned: bool = false,
        side_by_side: bool = false,
        browser_key: ?ui.Key = null,
        browser_mouse_detail: ?usize = null,

        fn onOpen(event: mod.OpenEvent(*Item), self: *@This()) !void {
            self.opened += 1;
            self.element = event.element;
            self.preserve_focus = event.editor_options.preserve_focus;
            self.pinned = event.editor_options.pinned;
            self.side_by_side = event.side_by_side;
            self.browser_key = switch (event.browser_event.?) {
                .keyboard => |key| key.key,
                .mouse => null,
            };
            self.browser_mouse_detail = switch (event.browser_event.?) {
                .keyboard => null,
                .mouse => |mouse| mouse.detail,
            };
        }
    };
    var capture: Capture = .{};
    const listener = try navigator.navigator.on_did_open.listen(&capture, Capture.onOpen);
    _ = listener;

    widget.focused = true;
    widget.setSelection(0);
    widget.setFocusIndices(&.{0});
    var key = ui.KeyEvent{ .key = .down };
    try std.testing.expect(widget.handleKey(&key));
    try std.testing.expectEqual(@as(usize, 1), capture.opened);
    try std.testing.expect(capture.element == &items[1]);
    try std.testing.expect(capture.preserve_focus);
    try std.testing.expect(!capture.pinned);
    try std.testing.expect(!capture.side_by_side);
    try std.testing.expectEqual(@as(?ui.Key, .down), capture.browser_key);

    capture = .{};
    widget.setSelection(0);
    widget.setFocusIndices(&.{0});
    var pinned_key = mod.getSelectionKeyboardEventWithKey(.down, false, true);
    try std.testing.expect(widget.handleKey(&pinned_key));
    try std.testing.expectEqual(@as(usize, 1), capture.opened);
    try std.testing.expect(!capture.preserve_focus);
    try std.testing.expect(capture.pinned);

    // Selection events without exactly one selected element do not open.
    capture = .{};
    widget.setSelectionArray(&.{ 0, 1 });
    navigator.navigator.onSelectionFromKeyboard(&pinned_key);
    try std.testing.expectEqual(@as(usize, 0), capture.opened);

    capture = .{};
    var click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left, .detail = 1 };
    try std.testing.expect(widget.handleMouse(&click));
    try std.testing.expectEqual(@as(usize, 1), capture.opened);
    try std.testing.expect(capture.element == &items[1]);
    try std.testing.expect(capture.preserve_focus);
    try std.testing.expect(!capture.pinned);
    try std.testing.expect(!capture.side_by_side);
    try std.testing.expectEqual(@as(?usize, 1), capture.browser_mouse_detail);

    capture = .{};
    var ctrl_click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left, .detail = 1, .mods = .{ .ctrl = true } };
    try std.testing.expect(widget.handleMouse(&ctrl_click));
    try std.testing.expectEqual(@as(usize, 0), capture.opened);

    capture = .{};
    var double_click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left, .detail = 2 };
    try std.testing.expect(widget.handleMouse(&double_click));
    try std.testing.expectEqual(@as(usize, 1), capture.opened);
    try std.testing.expect(!capture.preserve_focus);
    try std.testing.expect(capture.pinned);
    try std.testing.expectEqual(@as(?usize, 2), capture.browser_mouse_detail);

    capture = .{};
    var alt_click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 1, .button = .left, .detail = 1, .mods = .{ .alt = true } };
    try std.testing.expect(widget.handleMouse(&alt_click));
    try std.testing.expectEqual(@as(usize, 1), capture.opened);
    try std.testing.expect(capture.side_by_side);

    navigator.navigator.open_on_single_click = false;
    capture = .{};
    try std.testing.expect(widget.handleMouse(&click));
    try std.testing.expectEqual(@as(usize, 0), capture.opened);
    try std.testing.expect(widget.handleMouse(&double_click));
    try std.testing.expectEqual(@as(usize, 1), capture.opened);

    navigator.dispose();
    disposed = true;
    try std.testing.expect(widget.resource_navigator == null);
}

test "ListService scopes context keys per registration and follows focused scope" {
    const allocator = std.testing.allocator;
    var keys = contextkey.ContextKeyService.init(allocator);
    defer keys.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindContextKeyService(&keys);
    _ = try keys.createKey("listSelectionNavigation", .{ .boolean = false });
    _ = try keys.createKey("listHasSelectionOrFocus", .{ .boolean = false });

    const WidgetState = struct {
        count: usize,
        tree: ?mod.TreeElementState = null,
        fn treeElement(context: *anyopaque) ?mod.TreeElementState {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.tree;
        }
        fn selectionCount(context: *anyopaque) usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.count;
        }
    };
    var state_a = WidgetState{ .count = 1, .tree = .{ .can_collapse = true, .has_child = true } };
    var state_b = WidgetState{ .count = 3 };
    var focus_a = mod.ListFocus.init(allocator);
    defer focus_a.deinit();
    var focus_b = mod.ListFocus.init(allocator);
    var focus_b_disposed = false;
    defer if (!focus_b_disposed) focus_b.deinit();
    try service.register(.{
        .context = &state_a,
        .focus = &focus_a,
        .tree_element_state = WidgetState.treeElement,
        .focus_context_keys = &.{ "firstList", "firstTree" },
        .run = NoopList.run,
        .selection_count = WidgetState.selectionCount,
        .selection_navigation = true,
        .supports_find = false,
    });
    try service.register(.{
        .context = &state_b,
        .focus = &focus_b,
        .run = NoopList.run,
        .selection_count = WidgetState.selectionCount,
        .selection_navigation = false,
        .supports_find = true,
    });
    try std.testing.expect(service.lists.items[0].widget.context_scope != null);
    try std.testing.expect(service.lists.items[1].widget.context_scope != null);
    const scope_a = service.lists.items[0].widget.context_scope.?;
    const scope_b = service.lists.items[1].widget.context_scope.?;

    try std.testing.expect(scope_a.getValue("listSelectionNavigation").boolean);
    try std.testing.expect(!scope_b.getValue("listSelectionNavigation").boolean);
    try std.testing.expect(!scope_a.getValue("listMultiSelection").boolean);
    try std.testing.expect(scope_b.getValue("listMultiSelection").boolean);
    try std.testing.expect(!scope_a.getValue("listSupportsFind").boolean);
    try std.testing.expect(scope_b.getValue("listSupportsFind").boolean);
    try std.testing.expect(!keys.getValue("listSelectionNavigation").boolean);

    focus_a.setFocused(true);
    try std.testing.expect(keys.activeScope() == scope_a);
    try std.testing.expect(keys.getValue("firstList").boolean);
    try std.testing.expect(keys.getValue("firstTree").boolean);
    try std.testing.expect(!scope_b.getValue("firstList").boolean);
    try std.testing.expect(keys.getValue("listSelectionNavigation").boolean);
    try std.testing.expect(keys.getValue("listHasSelectionOrFocus").boolean);
    try std.testing.expect(!keys.getValue("listSupportsFind").boolean);

    try std.testing.expect(keys.getValue("treeElementCanCollapse").boolean);
    try std.testing.expect(keys.getValue("treeElementHasChild").boolean);
    state_a.tree = .{ .can_expand = true, .has_parent = true };
    state_a.count = 2;
    focus_a.notifyScrollChanged();
    try std.testing.expect(!scope_a.getValue("listDoubleSelection").boolean);
    focus_a.notifySelectionChanged();
    try std.testing.expect(!keys.getValue("treeElementCanCollapse").boolean);
    try std.testing.expect(keys.getValue("treeElementCanExpand").boolean);
    try std.testing.expect(keys.getValue("treeElementHasParent").boolean);
    try std.testing.expect(scope_a.getValue("listDoubleSelection").boolean);
    try std.testing.expect(scope_b.getValue("listMultiSelection").boolean);

    focus_a.setFocused(false);
    try std.testing.expect(!keys.getValue("treeElementCanExpand").boolean);
    try std.testing.expect(!keys.getValue("treeElementHasParent").boolean);
    try std.testing.expect(scope_a.getValue("treeElementCanExpand").boolean);
    // Terminal list commands can still target the last selection after blur.
    try std.testing.expect(keys.getValue("listHasSelectionOrFocus").boolean);
    try std.testing.expect(keys.getValue("listDoubleSelection").boolean);
    state_a.count = 0;
    focus_a.notifySelectionChanged();
    try std.testing.expect(!keys.getValue("listHasSelectionOrFocus").boolean);
    try std.testing.expect(!keys.getValue("listDoubleSelection").boolean);
    focus_b.setFocused(true);
    try std.testing.expect(keys.activeScope() == scope_b);
    try std.testing.expect(!keys.getValue("listSelectionNavigation").boolean);
    try std.testing.expect(keys.getValue("listHasSelectionOrFocus").boolean);
    try std.testing.expect(keys.getValue("listMultiSelection").boolean);
    try std.testing.expect(keys.getValue("listSupportsFind").boolean);

    focus_b.deinit();
    focus_b_disposed = true;
    try std.testing.expect(keys.activeScope() == null);
    try std.testing.expect(!keys.getValue("listMultiSelection").boolean);
    try std.testing.expectEqual(@as(usize, 1), service.lists.items.len);
}

test "ListService releases focused scopes when the context service changes" {
    const allocator = std.testing.allocator;
    var first = contextkey.ContextKeyService.init(allocator);
    defer first.deinit();
    var second = contextkey.ContextKeyService.init(allocator);
    defer second.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    var item = NoopList.init(allocator, false);
    defer item.deinit();
    item.focus.setFocused(true);
    try service.register(.{ .context = &item, .focus = &item.focus, .run = NoopList.run });
    try service.bindContextKeyService(&first);
    try std.testing.expect(first.activeScope().?.parent == &first);
    try service.bindContextKeyService(&second);
    try std.testing.expect(first.activeScope() == null);
    try std.testing.expect(second.activeScope().?.parent == &second);
    try std.testing.expect(second.getValue("listFocus").boolean);
}

test "WorkbenchTable exposes row events, focus/selection facade and bound context scope" {
    const allocator = std.testing.allocator;
    var keys = contextkey.ContextKeyService.init(allocator);
    defer keys.deinit();
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    try service.bindContextKeyService(&keys);

    const columns = [_]table_mod.TableColumn{workbenchTableColumn()};
    const renderers = [_]table_mod.TableRenderer{.{
        .context = @ptrCast(&workbench_table_template_context),
        .template_id = 7,
        .render_template = workbenchTableCellTemplate,
        .render_element = workbenchTableCellElement,
    }};
    var table = try mod.WorkbenchTable.init(
        allocator,
        .{
            .context = @ptrCast(&workbench_table_delegate_context),
            .get_height = workbenchTableHeight,
            .header_row_height = 1,
        },
        &columns,
        &renderers,
        .{},
    );
    defer table.deinit();
    var rows: [10]u8 = undefined;
    var elements: [10]table_mod.Element = undefined;
    for (&rows, &elements) |*row, *element| element.* = @ptrCast(row);
    try table.table.splice(0, 0, &elements);
    try table.attachList(&service);
    try std.testing.expect(table.context_key_service != null);
    try std.testing.expect(table.context_key_service.?.getValue("listSupportsMultiselect").boolean);

    const Observed = struct {
        selection_events: usize = 0,
        focus_events: usize = 0,
        open_events: usize = 0,
        context_events: usize = 0,
        context_index: ?usize = null,
        fn selection(_: table_mod.TableEvent, state: *@This()) !void {
            state.selection_events += 1;
        }
        fn focus(_: table_mod.TableEvent, state: *@This()) !void {
            state.focus_events += 1;
        }
        fn open(_: mod.OpenEvent(?list_mod.Element), state: *@This()) !void {
            state.open_events += 1;
        }
        fn context(event: table_mod.TableContextMenuEvent, state: *@This()) !void {
            state.context_events += 1;
            state.context_index = event.index;
        }
    };
    var observed: Observed = .{};
    const selection_listener = try table.on_did_change_selection.listen(&observed, Observed.selection);
    defer table.on_did_change_selection.unlisten(selection_listener);
    const focus_listener = try table.on_did_change_focus.listen(&observed, Observed.focus);
    defer table.on_did_change_focus.unlisten(focus_listener);
    const open_listener = try table.on_did_open.listen(&observed, Observed.open);
    defer table.on_did_open.unlisten(open_listener);
    const context_listener = try table.on_context_menu.listen(&observed, Observed.context);
    defer table.on_context_menu.unlisten(context_listener);

    table.domFocus();
    table.setSelection(&.{ 1, 3 });
    table.setSelection(&.{ 1, 3 });
    try std.testing.expectEqual(@as(usize, 1), observed.selection_events);
    try std.testing.expectEqualSlices(usize, &.{ 1, 3 }, table.getSelection());
    const selected = try table.getSelectedElements();
    defer allocator.free(selected);
    try std.testing.expectEqual(@as(usize, 2), selected.len);
    try std.testing.expect(selected[0] == elements[1] and selected[1] == elements[3]);

    table.setFocus(&.{4});
    try std.testing.expectEqual(@as(usize, 1), observed.focus_events);
    try std.testing.expectEqualSlices(usize, &.{4}, table.getFocus());
    const focused = try table.getFocusedElements();
    defer allocator.free(focused);
    try std.testing.expect(focused.len == 1 and focused[0] == elements[4]);
    try std.testing.expect(table.row(4) == elements[4]);
    try std.testing.expectEqual(@as(?usize, 4), table.indexOf(elements[4]));

    table.focusFirst();
    try std.testing.expectEqualSlices(usize, &.{0}, table.getFocus());
    try std.testing.expectEqual(@as(usize, 2), observed.focus_events);
    try std.testing.expectEqualSlices(usize, &.{ 1, 3 }, table.getSelection());

    const enter = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(table.handleKey(&enter));
    try std.testing.expectEqual(@as(usize, 1), observed.open_events);

    table.table.list.prepareRender(ui.Rect.fromFloats(0, 0, 40, 10));
    var right_click = ui.MouseEvent{ .kind = .down, .button = .right, .x = 1, .y = 1 };
    try std.testing.expect(table.handleMouse(&right_click));
    try std.testing.expectEqual(@as(usize, 1), observed.context_events);
    try std.testing.expect(observed.context_index != null);

    try table.rerender();
    try table.updateOptions(.{ .multiple_selection_support = false });
    try std.testing.expect(!table.context_key_service.?.getValue("listSupportsMultiselect").boolean);
    try std.testing.expect(!keys.getValue("listSupportsMultiselect").boolean);

    try table.table.layout(4, 20);
    table.reveal(9, null);
    try std.testing.expect(table.table.scrollTop() > 0);
}
