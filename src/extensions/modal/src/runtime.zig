// Shared enable/disable runtime for toggleable native modal extensions.
//
// Registers Enable/Disable commands on the window's `BuiltinExtensionHost`
// even while the extension is disabled, and activates/unregisters the
// extension directly on that host rather than cloning a child host.
const std = @import("std");
const Allocator = std.mem.Allocator;
const extension_api = @import("../../../vs/workbench/api/common/extensionApi.zig");
const IDisposable = extension_api.IDisposable;
const IBuiltinExtension = extension_api.IBuiltinExtension;
const BuiltinExtensionHost = @import("../../../vs/workbench/api/browser/builtinExtensionHost.zig").BuiltinExtensionHost;

pub const EnableListener = struct {
    context: *anyopaque,
    on_enable: *const fn (context: *anyopaque) void,
};

pub const Config = struct {
    extension_id: []const u8,
    display_name: []const u8,
    setting_key: []const u8,
    enable_command_id: []const u8,
    disable_command_id: []const u8,
    create_extension: *const fn (Allocator) anyerror!IBuiltinExtension,
};

pub fn ModalRuntime(comptime config: Config) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        parent: *BuiltinExtensionHost,
        enable_command: IDisposable = .none,
        disable_command: IDisposable = .none,
        enabled: bool = false,
        on_enable: ?EnableListener = null,

        pub fn init(allocator: Allocator, parent: *BuiltinExtensionHost) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{ .allocator = allocator, .parent = parent };
            try self.registerCommands();
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.disable();
            self.disable_command.dispose();
            self.enable_command.dispose();
            self.allocator.destroy(self);
        }

        pub fn setOnEnable(self: *Self, listener: ?EnableListener) void {
            self.on_enable = listener;
        }

        pub fn enable(self: *Self) !void {
            if (self.enabled) return;
            // Disable any mutually exclusive peer before activating this
            // extension so shared context keys and single-slot registrations
            // never overlap during a switch.
            if (self.on_enable) |listener| listener.on_enable(listener.context);
            try self.parent.registerAndActivateBuiltin(try config.create_extension(self.allocator));
            self.enabled = true;
            self.setMessage(config.display_name ++ " enabled");
        }

        pub fn disable(self: *Self) void {
            if (!self.enabled) return;
            _ = self.parent.unregisterBuiltin(config.extension_id);
            self.enabled = false;
            self.setMessage(config.display_name ++ " disabled");
        }

        pub fn disableOnPeerEnable(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.isEnabled()) self.setEnabledPersistent(false) catch {};
        }

        pub fn isEnabled(self: *const Self) bool {
            return self.enabled;
        }

        /// Enables or disables the extension for this session and writes the
        /// choice to the terminal's user settings file.
        pub fn setEnabledPersistent(self: *Self, enabled: bool) !void {
            if (enabled) try self.enable() else self.disable();
            const value = std.json.Value{ .bool = enabled };
            self.parent.context.workspace.updateUserConfiguration(config.setting_key, value) catch |err| {
                var buffer: [256]u8 = undefined;
                self.setMessage(std.fmt.bufPrint(&buffer, "Unable to persist " ++ config.setting_key ++ ": {s}", .{@errorName(err)}) catch "Unable to persist " ++ config.setting_key);
            };
        }

        fn setMessage(self: *Self, text: []const u8) void {
            if (self.parent.context.editors.activeTextEditor()) |editor| editor.setMessage(text);
        }

        fn registerCommands(self: *Self) !void {
            const commands = self.parent.context.commands;
            self.enable_command = try commands.register(config.enable_command_id, "Enable", .{ .category = config.display_name, .context = self, .run = enableCommand });
            errdefer self.enable_command.dispose();
            self.disable_command = try commands.register(config.disable_command_id, "Disable", .{ .category = config.display_name, .context = self, .run = disableCommand });
        }

        fn enableCommand(context: *anyopaque) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            try self.setEnabledPersistent(true);
        }

        fn disableCommand(context: *anyopaque) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            try self.setEnabledPersistent(false);
        }
    };
}
