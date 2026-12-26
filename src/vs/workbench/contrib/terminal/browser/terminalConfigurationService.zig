// Port of src/vs/workbench/contrib/terminal/browser/terminalConfigurationService.ts.
// Keyboard and terminal image settings follow configuration changes. Font
// metrics and browser font normalization do not apply to a host terminal's fixed cell grid.
const std = @import("std");
const terminal = @import("../common/terminal.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;

pub const TerminalConfigurationService = struct {
    configuration_service: ?*ConfigurationService = null,
    listener: ?usize = null,
    allow_chords: bool = true,
    send_keybindings_to_shell: bool = false,
    enable_images: ?bool = null,
    commands: ?Commands = null,
    images_listener: ?ImagesListener = null,

    pub const ImagesListener = struct {
        context: *anyopaque,
        changed: *const fn (*anyopaque, ?bool) void,
    };

    const Commands = struct {
        arena: std.heap.ArenaAllocator,
        skip: std.StringHashMapUnmanaged(void) = .empty,

        fn init(service: *ConfigurationService) !Commands {
            var result = Commands{ .arena = .init(service.allocator) };
            errdefer result.arena.deinit();
            const allocator = result.arena.allocator();
            try result.skip.ensureTotalCapacity(allocator, terminal.DEFAULT_COMMANDS_TO_SKIP_SHELL.len);
            for (terminal.DEFAULT_COMMANDS_TO_SKIP_SHELL) |id| result.skip.putAssumeCapacity(id, {});
            const overrides = service.getValue("terminal.integrated.commandsToSkipShell", .{}) orelse return result;
            if (overrides.* == .array) for (overrides.array.items) |value| {
                if (value != .string) continue;
                const id = value.string;
                if (std.mem.startsWith(u8, id, "-")) {
                    _ = result.skip.remove(id[1..]);
                } else {
                    try result.skip.put(allocator, try allocator.dupe(u8, id), {});
                }
            };
            return result;
        }
    };

    pub fn attach(self: *TerminalConfigurationService, service: *ConfigurationService) !void {
        self.detach();
        self.configuration_service = service;
        errdefer self.detach();
        self.listener = try service.listenConfigurationChange(self, onConfigurationChanged);
        try self.updateConfig();
    }

    pub fn detach(self: *TerminalConfigurationService) void {
        if (self.listener) |id| self.configuration_service.?.unlistenConfigurationChange(id);
        if (self.commands) |*commands| commands.arena.deinit();
        self.* = .{};
    }

    fn onConfigurationChanged(change: configuration.Change, self: *TerminalConfigurationService) !void {
        if (configuration.affectsConfiguration(change, "terminal")) try self.updateConfig();
    }

    fn updateConfig(self: *TerminalConfigurationService) !void {
        const service = self.configuration_service.?;
        const next = try Commands.init(service);
        if (self.commands) |*commands| commands.arena.deinit();
        self.commands = next;
        self.allow_chords = service.getBool("terminal.integrated.allowChords", true);
        self.send_keybindings_to_shell = service.getBool("terminal.integrated.sendKeybindingsToShell", false);
        const enable_images: ?bool = blk: {
            const found = service.getValue("terminal.integrated.enableImages", .{}) orelse break :blk null;
            break :blk if (found.* == .bool) found.bool else null;
        };
        if (enable_images != self.enable_images) {
            self.enable_images = enable_images;
            if (self.images_listener) |listener| listener.changed(listener.context, enable_images);
        }
    }

    pub fn shouldCommandSkipShell(self: *const TerminalConfigurationService, id: []const u8) bool {
        return if (self.commands) |*commands| commands.skip.contains(id) else terminal.skipsShell(id);
    }
};
