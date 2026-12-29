// VSCodeVim-compatible list navigation defaults.
//
// VS Code core has no h/j/k/l list bindings. VSCodeVim contributes these from
// its package.json `contributes.keybindings` with
// `when: "listFocus && !inputFocus"`. The terminal ships the same defaults,
// including when neither modal extension is enabled. Helix replaces G with
// its own ge chord while active.
//
// The extra view-focus disjunction keeps the bindings off lists that do not
// register with IListService: `listFocus` is currently derived from side bar
// focus, so without it an unregistered view (Extensions, Timeline) could move
// a stale last-focused list. The anchored breadcrumb pickers register with
// IListService like the Explorer tree, but they are not in the side bar, so
// they name their own focus key. Explorer owns / for list type navigation
// and Minecode's zz chord for centering the selected row.
//
// The Explorer file operation keys (`a`, `r`, `d`) mirror the common
// VSCodeVim Explorer mappings to VS Code core commands (`explorer.newFile`,
// `renameFile`, `deleteFile`) and use the upstream Explorer focus/resource
// preconditions.
const std = @import("std");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const SignalSubscription = @import("../../../../base/common/event.zig").SignalSubscription;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const keybinding_registry = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const lists = @import("../../../../platform/list/browser/listService.zig");

/// Minecode's modal extensions share the workbench type-navigation override.
/// During a switch the new extension activates before the old one disposes.
pub const ModalListNavigation = struct {
    allocator: std.mem.Allocator,
    keys: contextkey.IContextKeyService,
    settings: configuration.IConfigurationService,
    listener: usize,
    settings_listener: ?SignalSubscription = null,
    mode: ?contextkey.IContextKey = null,

    pub fn init(allocator: std.mem.Allocator, keys: contextkey.IContextKeyService, settings: configuration.IConfigurationService) !*ModalListNavigation {
        const self = try allocator.create(ModalListNavigation);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .keys = keys,
            .settings = settings,
            .listener = try keys.listen(.{ .context = self, .callback = onContextChanged }),
        };
        errdefer keys.unlisten(self.listener);
        if (settings.on_did_change_configuration) |changes| {
            self.settings_listener = try changes.listenDisposable(self, onConfigurationChanged);
        }
        errdefer if (self.settings_listener) |listener| listener.dispose();
        try self.update();
        return self;
    }

    pub fn deinit(self: *ModalListNavigation) void {
        self.keys.unlisten(self.listener);
        if (self.settings_listener) |listener| listener.dispose();
        self.release();
        self.allocator.destroy(self);
    }

    fn onContextChanged(event: contextkey.ContextKeyChangeEvent, context: *anyopaque) !void {
        if (!event.affectsSome(&.{ "vim.active", "helix.active" })) return;
        const self: *ModalListNavigation = @ptrCast(@alignCast(context));
        try self.update();
    }

    fn onConfigurationChanged(change: configuration.Change, self: *ModalListNavigation) !void {
        if (change.keys.len == 0 or configuration.affectsConfiguration(change, lists.type_navigation_mode_setting_key)) try self.update();
    }

    fn update(self: *ModalListNavigation) !void {
        if (!self.keys.contextMatchesRules(&.{ .Defined = "vim.active" }) and
            !self.keys.contextMatchesRules(&.{ .Defined = "helix.active" })) return self.release();

        // An explicit "automatic" has the same value as the schema default.
        const setting = self.settings.inspect(lists.type_navigation_mode_setting_key, .{});
        if (setting.user != null or setting.workspace != null or setting.policy != null) return self.release();
        if (self.mode != null) return;
        const current = self.keys.getContextKeyValue(lists.list_type_navigation_mode_context_key);
        if (current == .string and current.string.len != 0) return;
        self.mode = try self.keys.createKey(lists.list_type_navigation_mode_context_key, .{ .string = "" });
        self.mode.?.set(.{ .string = "trigger" });
    }

    fn release(self: *ModalListNavigation) void {
        const mode = self.mode orelse return;
        self.mode = null;
        const current = mode.get();
        if (current == .string and std.mem.eql(u8, current.string, "trigger")) mode.reset();
        mode.dispose();
    }
};

const list_focus = contextkey.Expr{ .Defined = "listFocus" };
const no_input_focus = contextkey.Expr{ .Not = "inputFocus" };
const explorer_focus = contextkey.Expr{ .Defined = "explorerViewletFocus" };
const search_focus = contextkey.Expr{ .Defined = "searchViewFocus" };
const scm_focus = contextkey.Expr{ .Defined = "scmViewFocus" };
const multi_diff_focus = contextkey.Expr{ .Defined = "multiDiffEditorFileListFocus" };
const breadcrumbs_picker_focus = contextkey.Expr{ .Defined = "breadcrumbsPickerFocus" };
const list_view_focus = contextkey.Expr{ .Or = @constCast(&[_]*const contextkey.Expr{
    &explorer_focus,
    &search_focus,
    &scm_focus,
    &multi_diff_focus,
    &breadcrumbs_picker_focus,
}) };
const when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{
    &list_focus,
    &no_input_focus,
    &list_view_focus,
}) };
const vim_last = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &when, &.{ .Not = "helix.active" } }) };
const helix_last = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &when, &.{ .Defined = "helix.active" } }) };
const slash_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{
    &when,
    &explorer_focus,
}) };
const center_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{
    &list_focus,
    &no_input_focus,
    &.{ .Defined = "filesExplorerFocus" },
}) };
const not_explorer_root = contextkey.Expr{ .Not = "explorerResourceIsRoot" };
const not_explorer_readonly = contextkey.Expr{ .Not = "explorerResourceReadonly" };
const not_moveable_to_trash = contextkey.Expr{ .Not = "explorerResourceMoveableToTrash" };
const explorer_new_file_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{
    &when,
    &explorer_focus,
}) };
const explorer_rename_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{
    &when,
    &explorer_focus,
    &not_explorer_root,
    &not_explorer_readonly,
}) };
const explorer_delete_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{
    &when,
    &explorer_focus,
    &not_moveable_to_trash,
}) };

const weight = @backingInt(keybinding_registry.KeybindingWeight.BuiltinExtension);

pub const rules = [_]keybinding_registry.IKeybindingRule{
    .{ .id = "list.focusDown", .weight = weight, .when = &when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.KeyJ) } },
    .{ .id = "list.focusUp", .weight = weight, .when = &when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.KeyK) } },
    .{ .id = "list.collapse", .weight = weight, .when = &when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.KeyH) } },
    .{ .id = "list.select", .weight = weight, .when = &when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.KeyL) } },
    .{ .id = "list.toggleExpand", .weight = weight, .when = &when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.KeyO) } },
    .{ .id = "list.focusFirst", .weight = weight, .when = &when, .bindings = .{ .primary = key_codes.KeyChord(@backingInt(key_codes.KeyCode.KeyG), @backingInt(key_codes.KeyCode.KeyG)) } },
    .{ .id = "explorer.centerSelection", .weight = weight, .when = &center_when, .bindings = .{ .primary = key_codes.KeyChord(@backingInt(key_codes.KeyCode.KeyZ), @backingInt(key_codes.KeyCode.KeyZ)) } },
    .{ .id = "list.focusLast", .weight = weight, .when = &helix_last, .bindings = .{ .primary = key_codes.KeyChord(@backingInt(key_codes.KeyCode.KeyG), @backingInt(key_codes.KeyCode.KeyE)) } },
    .{ .id = "list.focusLast", .weight = weight, .when = &vim_last, .bindings = .{ .primary = key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyG) } },
    .{ .id = "list.focusPageDown", .weight = weight, .when = &when, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyD) } },
    .{ .id = "list.focusPageUp", .weight = weight, .when = &when, .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyU) } },
    .{ .id = "list.triggerTypeNavigation", .weight = weight, .when = &slash_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Slash) } },
    .{ .id = "explorer.newFile", .weight = weight, .when = &explorer_new_file_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.KeyA) } },
    .{ .id = "renameFile", .weight = weight, .when = &explorer_rename_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.KeyR) } },
    .{ .id = "deleteFile", .weight = weight, .when = &explorer_delete_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.KeyD) } },
};
