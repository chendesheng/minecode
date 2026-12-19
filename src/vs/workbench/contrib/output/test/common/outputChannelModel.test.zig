// Single-file channel behavior from
// `src/vs/workbench/contrib/output/test/common/outputChannelModel.test.ts`.
const std = @import("std");
const OutputService = @import("../../browser/outputServices.zig").OutputService;
const file_service = @import("../../../../../platform/files/common/fileService.zig");
const disk = @import("../../../../../platform/files/node/diskFileSystemProvider.zig");
const FileLoggerService = @import("../../../../../platform/log/common/fileLog.zig").FileLoggerService;

test "Output: file-backed channel append, clear, replace and selected-channel lifetime" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "channel.log" });
    defer a.free(path);
    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = path } };
    var provider = disk.DiskFileSystemProvider.init(a, io);
    defer provider.deinit();
    var files = file_service.ProviderFileService.init(a);
    defer files.deinit();
    const registration = try files.registerProvider("file", provider.interface());
    defer registration.dispose();
    var loggers = FileLoggerService.init(a, std.testing.io, files.interface());
    defer loggers.deinit();
    var output = OutputService.init(a, io, files.interface(), &loggers);
    defer output.deinit();
    try output.attach();
    try files.writeFileUri(uri, "firsté\n", .{ .create = true, .overwrite = true });
    const channel = try output.registerChannel(.{ .id = "first", .label = "First", .source = uri });
    _ = try output.registerChannel(.{ .id = "second", .label = "Second", .source = uri });
    try std.testing.expect(try output.setActiveChannel("first"));
    output.setVisible(true);
    try std.testing.expectEqualStrings("firsté\n", channel.model.content);
    try output.update("first", .Clear, "firsté\n".len);
    try std.testing.expectEqualStrings("", channel.model.content);
    try files.writeFileUri(uri, "second\n", .{ .create = true, .overwrite = true, .append = true });
    // The active visible channel is updated by the file service event.
    try std.testing.expectEqualStrings("second\n", channel.model.content);
    try files.writeFileUri(uri, "replacement", .{ .create = true, .overwrite = true, .append = true });
    try output.update("first", .Replace, "firsté\nsecond\n".len);
    try std.testing.expectEqualStrings("replacement", channel.model.content);
    try output.cycleChannels(false);
    try std.testing.expectEqualStrings("second", output.active.?.descriptor.id);
    output.removeChannel("second");
    try std.testing.expectEqual(channel, output.active.?);
    output.removeChannel("first");
    try std.testing.expect(output.active == null);
}

test "Output: source-less channels keep append/replace/clear content in memory" {
    const a = std.testing.allocator;
    var provider = disk.DiskFileSystemProvider.init(a, std.testing.io);
    defer provider.deinit();
    var files = file_service.ProviderFileService.init(a);
    defer files.deinit();
    const registration = try files.registerProvider("file", provider.interface());
    defer registration.dispose();
    var loggers = FileLoggerService.init(a, std.testing.io, files.interface());
    defer loggers.deinit();
    var output = OutputService.init(a, std.testing.io, files.interface(), &loggers);
    defer output.deinit();
    try output.attach();

    const tasks = try output.registerChannel(.{ .id = "tasks", .label = "Tasks" });
    try std.testing.expect(tasks.descriptor.source == null);
    try std.testing.expect(try output.setActiveChannel("tasks"));
    try output.append("tasks", "build started\n");
    try std.testing.expectEqualStrings("build started\n", tasks.model.content);
    try output.append("tasks", "build failed\n");
    try std.testing.expectEqualStrings("build started\nbuild failed\n", tasks.model.content);
    try output.replace("tasks", "replacement");
    try std.testing.expectEqualStrings("replacement", tasks.model.content);
    try output.update("tasks", .Clear, null);
    try std.testing.expectEqualStrings("", tasks.model.content);
    const descriptors = try output.getChannelDescriptors(a);
    defer a.free(descriptors);
    try std.testing.expectEqualStrings("Tasks", descriptors[0].label);
}

test "Output: channel documents mirror content and resolve output language ids" {
    const a = std.testing.allocator;
    var provider = disk.DiskFileSystemProvider.init(a, std.testing.io);
    defer provider.deinit();
    var files = file_service.ProviderFileService.init(a);
    defer files.deinit();
    const registration = try files.registerProvider("file", provider.interface());
    defer registration.dispose();
    var loggers = FileLoggerService.init(a, std.testing.io, files.interface());
    defer loggers.deinit();
    var output = OutputService.init(a, std.testing.io, files.interface(), &loggers);
    defer output.deinit();
    try output.attach();

    const channel = try output.registerChannel(.{ .id = "plain", .label = "Plain" });
    try std.testing.expectEqualStrings("Log", channel.document.model.getLanguageId());
    const log_channel = try output.registerChannel(.{ .id = "log", .label = "Log", .log = true });
    try std.testing.expectEqualStrings("log", log_channel.document.model.getLanguageId());
    const custom = try output.registerChannel(.{ .id = "custom", .label = "Custom", .language_id = "json" });
    try std.testing.expectEqualStrings("json", custom.document.model.getLanguageId());

    try output.append("plain", "first\n");
    var value = try channel.document.model.getValue(.TextDefined, true);
    defer value.deinit();
    try std.testing.expectEqualStrings("first\n", value.items);
    try output.append("plain", "second\n");
    var value2 = try channel.document.model.getValue(.TextDefined, true);
    defer value2.deinit();
    try std.testing.expectEqualStrings("first\nsecond\n", value2.items);
    try output.replace("plain", "replacement");
    var value3 = try channel.document.model.getValue(.TextDefined, true);
    defer value3.deinit();
    try std.testing.expectEqualStrings("replacement", value3.items);
    try output.update("plain", .Clear, null);
    var value4 = try channel.document.model.getValue(.TextDefined, true);
    defer value4.deinit();
    try std.testing.expectEqualStrings("", value4.items);
    try std.testing.expect(!channel.document.isDirty());
}
