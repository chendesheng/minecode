// Port of src/vs/workbench/contrib/terminalContrib/suggest/browser/terminal.suggest.contribution.ts.
// Prompt cells and the terminal quick picker replace xterm and the suggest widget.
// The explicit command loads a provider session lazily for the focused terminal.
const std = @import("std");
const api = @import("terminalCompletionService.zig");
const addon = @import("terminalSuggestAddon.zig");
const TerminalInstance = @import("../../../terminal/browser/terminalInstance.zig").TerminalInstance;
const Registry = @import("../../../terminal/browser/terminalExtensions.zig").TerminalContributionRegistry;
const QuickAccessService = @import("../../../quickaccess/browser/quickAccess.zig").QuickAccessService;
const CommandRegistry = @import("../../../../browser/commands.zig").CommandRegistry;
const IDisposable = @import("../../../../../base/common/lifecycle.zig").IDisposable;
const Subscription = @import("../../../../../base/common/event.zig").SignalSubscription;

const keys = @import("../../../../../base/common/keyCodes.zig");
const Expr = @import("../../../../../platform/contextkey/common/contextkey.zig").Expr;
const trigger_when = Expr{ .And = @constCast(&[_]*const Expr{
    &.{ .Defined = "terminalFocus" },
    &.{ .Not = "terminalSuggestWidgetVisible" },
}) };

pub const Registration = struct {
    host: addon.TerminalHost,
    quick_access: *QuickAccessService,
    service: api.TerminalCompletionService,

    pub fn register(self: *Registration, allocator: std.mem.Allocator, registry: *Registry) !void {
        try registry.registerTerminalContribution(allocator, .{ .id = TerminalSuggestContribution.ID, .context = self, .create = TerminalSuggestContribution.create });
    }

    pub fn registerCommand(self: *Registration, commands: *CommandRegistry, instantiation: *@import("../../../../../platform/instantiation/common/instantiationService.zig").InstantiationService) !void {
        // Ctrl-Space is NUL on all supported terminal platforms.
        try commands.registerAction(instantiation, .{
            .command = .{ .id = addon.command, .title = "Trigger Suggest", .category = "Terminal" },
            .f1 = false,
            .keybindings = &.{.{ .id = addon.command, .weight = 201, .when = &trigger_when, .bindings = .{ .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.Space) } }},
            .context = self,
            .run_fn = request,
        });
        // Preserve the previous native command ID for existing keybindings.
        try commands.platform.registerCommandAlias("workbench.action.terminal.requestCompletions", addon.command);
    }

    /// A shell without a known prompt still owns Ctrl-Space. Check the
    /// focused instance at dispatch, including terminals in editor groups.
    pub fn skipsShell(self: *Registration, command_id: []const u8, configuration: ?*@import("../../../../services/configuration/browser/configurationService.zig").ConfigurationService) ?bool {
        if (!std.mem.eql(u8, command_id, addon.command)) return null;
        if (configuration) |config| if (!config.getBool("terminal.integrated.suggest.enabled", true)) return false;
        const instance = self.host.focused(self.host.context) orelse return false;
        return instance.shell_type != null and instance.emulator.isAtShellInput();
    }

    fn request(context: *anyopaque, _: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
        const self: *Registration = @ptrCast(@alignCast(context));
        const instance = self.host.focused(self.host.context) orelse return;
        const contribution = instance.getContribution(TerminalSuggestContribution) orelse return;
        try contribution.requestCompletions();
    }
};

pub const TerminalSuggestContribution = struct {
    pub const ID = "terminal.suggest";
    instance: *TerminalInstance,
    registration: *Registration,
    listener: Subscription,
    suggest_addon: ?addon.TerminalSuggestAddon = null,
    session: IDisposable = .none,

    fn create(context: *anyopaque, instance: *TerminalInstance) !IDisposable {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const self = try instance.allocator.create(TerminalSuggestContribution);
        errdefer instance.allocator.destroy(self);
        self.* = .{ .instance = instance, .registration = registration, .listener = try registration.service.on_did_unregister_provider.listenDisposable(self, providerRemoved) };
        return .{ .context = self, .disposeFn = dispose };
    }

    pub fn requestCompletions(self: *TerminalSuggestContribution) !void {
        const registration = self.registration;
        if (self.suggest_addon == null) {
            const provider = registration.service.provider orelse return;
            const session = try provider.create(provider.context);
            self.session = session.disposable;
            self.suggest_addon = addon.TerminalSuggestAddon.init(self.instance.allocator, self.instance, registration.host, session.service, registration.quick_access);
        }
        try self.suggest_addon.?.requestCompletions();
    }

    fn providerRemoved(_: void, self: *TerminalSuggestContribution) !void {
        self.clear();
    }

    fn clear(self: *TerminalSuggestContribution) void {
        if (self.suggest_addon) |*suggest| suggest.deinit();
        self.suggest_addon = null;
        self.session.dispose();
        self.session = .none;
    }

    fn dispose(ctx: *anyopaque) void {
        const self: *TerminalSuggestContribution = @ptrCast(@alignCast(ctx));
        self.listener.dispose();
        self.clear();
        self.instance.allocator.destroy(self);
    }
};
