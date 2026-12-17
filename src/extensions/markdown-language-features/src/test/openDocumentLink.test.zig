// Port of
// `extensions/markdown-language-features/src/test/openDocumentLink.test.ts`.

const std = @import("std");
const testing = std.testing;
const uri_mod = @import("../util/uri.zig");
const open = @import("../util/openDocumentLink.zig");

fn absoluteUriString(arena: std.mem.Allocator, text: []const u8) !?[]const u8 {
    const uri = (try open.getAbsoluteUri(arena, text)) orelse return null;
    return try uri_mod.formatEncoded(arena, uri);
}

test "Open Markdown document link: recognizes absolute links without treating relative links as URIs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Cases = struct {
        github: ?[]const u8,
        session: ?[]const u8,
        file: ?[]const u8,
        windows_forward_slash: ?[]const u8,
        windows_backslash: ?[]const u8,
        relative: ?[]const u8,
    };
    const actual = Cases{
        .github = try absoluteUriString(arena, "https://github.com/microsoft/vscode/issues/123"),
        .session = try absoluteUriString(arena, "agent-host-session://copilotcli/session-id?chat=chat-id"),
        .file = try absoluteUriString(arena, "file:///workspace/readme.md"),
        .windows_forward_slash = try absoluteUriString(arena, "C:/workspace/readme.md"),
        .windows_backslash = try absoluteUriString(arena, "C:\\workspace\\readme.md"),
        .relative = try absoluteUriString(arena, "./readme.md"),
    };
    const expected = Cases{
        .github = "https://github.com/microsoft/vscode/issues/123",
        .session = "agent-host-session://copilotcli/session-id?chat%3Dchat-id",
        .file = "file:///workspace/readme.md",
        .windows_forward_slash = null,
        .windows_backslash = null,
        .relative = null,
    };
    try testing.expectEqualDeep(expected, actual);
}

fn rangeArray(range: ?open.Range) ?[4]usize {
    const value = range orelse return null;
    return .{ value.start.line, value.start.character, value.end.line, value.end.character };
}

test "Open Markdown document link: converts resolved link positions and ranges to editor selections" {
    const position = open.PositionOrRange{ .position = .{ .line = 3, .character = 4 } };
    const range = open.PositionOrRange{ .range = .{
        .start = .{ .line = 5, .character = 6 },
        .end = .{ .line = 7, .character = 8 },
    } };
    const invalid = open.PositionOrRange{ .position = .{ .line = -1, .character = 0 } };

    const Cases = struct {
        position: ?[4]usize,
        range: ?[4]usize,
        invalid: ?[4]usize,
        missing: ?[4]usize,
    };
    const actual = Cases{
        .position = rangeArray(open.getRangeFromPositionOrRange(position)),
        .range = rangeArray(open.getRangeFromPositionOrRange(range)),
        .invalid = rangeArray(open.getRangeFromPositionOrRange(invalid)),
        .missing = rangeArray(open.getRangeFromPositionOrRange(null)),
    };
    const expected = Cases{
        .position = .{ 3, 4, 3, 4 },
        .range = .{ 5, 6, 7, 8 },
        .invalid = null,
        .missing = null,
    };
    try testing.expectEqualDeep(expected, actual);
}

test "Open Markdown document link: resolves absolute external links without the language server" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const FakeClient = struct {
        calls: *usize,

        fn resolve(context: *const anyopaque, _: std.mem.Allocator, _: []const u8, _: uri_mod.URI) !?open.ResolvedDocumentLinkTarget {
            const self: *const @This() = @ptrCast(@alignCast(context));
            self.calls.* += 1;
            return null;
        }
    };

    var calls: usize = 0;
    var client = FakeClient{ .calls = &calls };
    const opener = open.MdLinkOpener.init(&client, FakeClient.resolve);
    const from_resource = try uri_mod.parse(arena, "file:///workspace/readme.md");

    const target = (try opener.resolveDocumentLink(arena, "https://example.com/docs#section", from_resource)).?;

    try testing.expectEqual(@as(usize, 0), calls);
    try testing.expectEqual(open.TargetKind.external, target.kind);
    try testing.expectEqualStrings("https://example.com/docs#section", try uri_mod.formatEncoded(arena, target.uri));
}

test "Open Markdown document link: computes fragment selection and view column data" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = open.ResolvedDocumentLinkTarget{
        .kind = .file,
        .uri = try uri_mod.parse(arena, "file:///workspace/readme.md"),
    };
    const request = (try open.prepareOpenRequest(arena, "readme.md#L2,3-L4,5", target, null, 7)).?;
    switch (request) {
        .open => |payload| {
            try testing.expectEqual(@as(?i64, 7), payload.view_column);
            try testing.expectEqualStrings("file:///workspace/readme.md#L2,3-L4,5", try uri_mod.format(arena, payload.uri));
            const selection = payload.selection.?;
            try testing.expectEqual(@as(usize, 1), selection.start.line);
            try testing.expectEqual(@as(usize, 2), selection.start.character);
            try testing.expectEqual(@as(usize, 3), selection.end.line);
            try testing.expectEqual(@as(usize, 4), selection.end.character);
        },
        else => return error.TestUnexpectedResult,
    }
}

const Io = std.Io;
const outline_mod = @import("../../../../vs/workbench/services/outline/browser/outline.zig");
const OutlineEditor = @import("../../../../vs/workbench/services/outline/browser/outline.zig").OutlineEditor;
const time_compat = @import("../../../../vs/base/common/timeCompat.zig");
const std_uri = @import("../../../../vs/base/common/stdUri.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../vs/workbench/test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const eventuallyContributions = TestWindow.eventuallyContributions;
    return struct {
        test "Workbench: markdown document links navigate with the open link command" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(
                allocator,
                io,
                &tmp,
                "links.md",
                "# Guide\n\n[requirements](#requirements)\n\n## Requirements\n\nbody\n",
            );
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try eventuallyContributions(workbench);
            try workbench.language_extensions.enable();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            try std.testing.expectEqualStrings("markdown", tab.editor.languageId());

            const pane = OutlineEditor{
                .context = tab,
                .control = tab.editor,
                .resource = path,
                .language_id = tab.editor.languageId(),
            };
            const outlines = try workbench.instantiation.invokeFunction(outline_mod.getOutlineService, .{});
            const outline = (try outlines.createOutline(pane, .OutlinePane)).?;
            defer outline.dispose();

            const deadline = time_compat.milliTimestamp(io) + 10000;
            var roots: []const outline_mod.TreeElement = &.{};
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                if (outline.config.tree_data_source) |data_source| {
                    roots = data_source.get_roots(data_source.context);
                }
                if (roots.len > 0) break;
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expect(roots.len > 0);

            try tab.editor.setPosition(.{ .lineNumber = 3, .column = 18 });
            try workbench.commands.execute("editor.action.openLink");

            const navigation_deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < navigation_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                const selection = tab.editor.getSelection();
                if (selection.positionLineNumber == 5) break;
                time_compat.sleepMillis(io, 1);
            }
            const selection = tab.editor.getSelection();
            try std.testing.expectEqual(@as(usize, 5), selection.positionLineNumber);
        }

        test "Workbench: markdown links open beside when configured" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const seeded_source = try seedFile(allocator, io, &tmp, "source.md", "# Source\n\n[target](target.md)\n");
            defer allocator.free(seeded_source);
            const seeded_target = try seedFile(allocator, io, &tmp, "target.md", "# Target\n\nbody\n");
            defer allocator.free(seeded_target);
            const source_path = try tmp.dir.realPathFileAlloc(io, "source.md", allocator);
            defer allocator.free(source_path);
            const target_path = try tmp.dir.realPathFileAlloc(io, "target.md", allocator);
            defer allocator.free(target_path);
            const root = std.fs.path.dirname(source_path).?;

            const workbench_window = try TestWindow.init(allocator, io, &.{source_path}, 100, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setWorkspaceFolders(&.{root});
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"markdown.links.openLocation\": \"beside\"}\n" });
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_length = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            try workbench.setUserSettingsPaths(&.{settings_buffer[0..settings_length]});
            const configuration = @import("../../../../vs/platform/configuration/common/configuration.zig");
            try workbench.configuration_api.updateValue("markdown.links.openLocation", .{ .string = "beside" }, configuration.ConfigurationTarget.USER);
            try workbench.language_extensions.enable();

            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            try tab.editor.setPosition(.{ .lineNumber = 3, .column = 12 });

            const initial_groups = workbench.groupCount();
            const target_uri = try std_uri.resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = target_path });
            defer allocator.free(target_uri);
            try workbench.commands.execute("editor.action.openLink");
            const deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                if (workbench.groupCount() > initial_groups and workbench.activeTab() != null) {
                    const active_uri = try std_uri.resourceKey(allocator, workbench.activeTab().?.editor.model.uri());
                    defer allocator.free(active_uri);
                    if (std.mem.eql(u8, active_uri, target_uri)) break;
                }
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expect(workbench.groupCount() > initial_groups);
            const active_uri = try std_uri.resourceKey(allocator, workbench.activeTab().?.editor.model.uri());
            defer allocator.free(active_uri);
            try std.testing.expectEqualStrings(target_uri, active_uri);
        }
    };
}
