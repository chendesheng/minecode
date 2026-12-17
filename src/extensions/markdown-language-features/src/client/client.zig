// Port of extensions/markdown-language-features/src/client/client.ts.
// The embedded server passes an encoded URI and zero-based UTF-16 position.
// The extension API normally revives URI components and converts the position
// to one-based editor coordinates before forwarding the command.
const std = @import("std");
const commands = @import("../../../../vs/platform/commands/common/commands.zig");
const RenameAction = @import("../../../../vs/editor/contrib/rename/browser/rename.zig").RenameAction;
const uri = @import("../../../../vs/base/common/stdUri.zig");

const rename_id = "vscodeMarkdownLanguageservice.rename";

pub fn registerCommands(registry: *commands.CommandRegistry) !void {
    try registry.register(.{
        .id = rename_id,
        .context = registry,
        .run = missingArguments,
        .run_with_argument = rename,
    });
}

pub fn unregisterCommands(registry: *commands.CommandRegistry) void {
    const command = registry.get(rename_id) orelse return;
    if (command.run_with_argument == rename and command.context == @as(*anyopaque, @ptrCast(registry))) registry.unregister(rename_id);
}

fn missingArguments(_: *anyopaque) !void {
    return error.InvalidArguments;
}

fn coordinate(position: std.json.ObjectMap, key: []const u8) !usize {
    const value = position.get(key) orelse return error.InvalidArguments;
    if (value != .integer) return error.InvalidArguments;
    const offset = std.math.cast(usize, value.integer) orelse return error.InvalidArguments;
    return std.math.add(usize, offset, 1) catch return error.InvalidArguments;
}

fn rename(context: *anyopaque, argument: commands.CommandArgument) !void {
    const registry: *commands.CommandRegistry = @ptrCast(@alignCast(context));
    const value = argument.as(std.json.Value) orelse return error.InvalidArguments;
    if (value.* != .array or value.array.items.len < 2) return error.InvalidArguments;
    const args = value.array.items;
    if (args[1] != .object) return error.InvalidArguments;
    var scratch = std.heap.ArenaAllocator.init(registry.allocator);
    defer scratch.deinit();
    const encoded = switch (args[0]) {
        .string => |text| text,
        .object => try uri.encodedResourceFromJson(scratch.allocator(), args[0]),
        else => return error.InvalidArguments,
    };
    const target = RenameAction.Args{
        .resource = std.Uri.parse(encoded) catch return error.InvalidArguments,
        .position = .init(try coordinate(args[1].object, "line"), try coordinate(args[1].object, "character")),
    };
    _ = try registry.executeWithArgument(RenameAction.id, commands.CommandArgument.from(RenameAction.Args, &target));
}
