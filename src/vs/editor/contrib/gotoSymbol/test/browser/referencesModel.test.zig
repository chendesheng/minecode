// Port of `src/vs/editor/contrib/gotoSymbol/test/browser/referencesModel.test.ts`.
const std = @import("std");
const references_model = @import("../../browser/referencesModel.zig");
const ReferencesModel = references_model.ReferencesModel;
const Position = @import("../../../../common/core/position.zig").Position;
const Range = @import("../../../../common/core/range.zig").Range;
const LocationLink = @import("../../../../common/languages.zig").LocationLink;

fn link(uri: []const u8, range: Range) LocationLink {
    return .{
        .uri = uri,
        .range = range,
        .target_selection_range = range,
    };
}

test "references: nearestReference" {
    const links = [_]LocationLink{
        link("file:///out/obj/can", Range.init(1, 1, 1, 1)),
        link("file:///out/obj/can2", Range.init(1, 1, 1, 1)),
        link("file:///src/can", Range.init(1, 1, 1, 1)),
    };
    var model = try ReferencesModel.init(std.testing.allocator, &links, "FOO");
    defer model.deinit();

    try std.testing.expectEqualStrings("file:///src/can", model.nearestReference("file:///src/can", Position.init(1, 1)).?.uri());
    try std.testing.expectEqualStrings("file:///src/can", model.nearestReference("file:///src/someOtherFileInSrc", Position.init(1, 1)).?.uri());
    try std.testing.expectEqualStrings("file:///out/obj/can", model.nearestReference("file:///out/someOtherFile", Position.init(1, 1)).?.uri());
    try std.testing.expectEqualStrings("file:///out/obj/can2", model.nearestReference("file:///out/obj/can2222", Position.init(1, 1)).?.uri());
}

test "references: groups, sort, dedup and provider-first" {
    const links = [_]LocationLink{
        link("file:///b", Range.init(3, 1, 3, 4)),
        link("file:///a", Range.init(2, 1, 2, 4)),
        link("file:///a", Range.init(2, 1, 2, 4)),
        link("file:///a", Range.init(1, 1, 1, 4)),
        link("file:///b", Range.init(1, 1, 1, 4)),
    };
    var model = try ReferencesModel.init(std.testing.allocator, &links, "References");
    defer model.deinit();

    try std.testing.expectEqual(@as(usize, 2), model.groups.len);
    try std.testing.expectEqual(@as(usize, 4), model.references.len);
    try std.testing.expectEqualStrings("file:///a", model.groups[0].uri);
    try std.testing.expectEqual(@as(usize, 2), model.groups[0].children.len);
    try std.testing.expectEqualStrings("file:///b", model.groups[1].uri);
    try std.testing.expectEqual(@as(usize, 2), model.groups[1].children.len);
    try std.testing.expectEqual(@as(usize, 1), model.groups[0].children[0].range().startLineNumber);
    try std.testing.expectEqual(@as(usize, 2), model.groups[0].children[1].range().startLineNumber);

    // The first input link is the provider-first reference even after sorting.
    try std.testing.expectEqualStrings("file:///b", model.firstReference().?.uri());
    try std.testing.expectEqual(@as(usize, 3), model.firstReference().?.range().startLineNumber);
}

test "references: referenceAt and cycling" {
    const links = [_]LocationLink{
        link("file:///a", Range.init(1, 2, 1, 6)),
        link("file:///a", Range.init(2, 2, 2, 6)),
        link("file:///b", Range.init(1, 2, 1, 6)),
    };
    var model = try ReferencesModel.init(std.testing.allocator, &links, "References");
    defer model.deinit();

    try std.testing.expectEqualStrings("file:///a", model.referenceAt("file:///a", Position.init(1, 3)).?.uri());
    try std.testing.expectEqual(@as(?*const references_model.OneReference, null), model.referenceAt("file:///a", Position.init(3, 1)));

    const first = &model.references[0];
    const second = model.nextOrPreviousReference(first, true);
    try std.testing.expectEqualStrings("file:///a", second.uri());
    try std.testing.expectEqual(@as(usize, 2), second.range().startLineNumber);
    const third = model.nextOrPreviousReference(second, true);
    try std.testing.expectEqualStrings("file:///b", third.uri());
    const wrapped = model.nextOrPreviousReference(third, true);
    try std.testing.expectEqualStrings("file:///a", wrapped.uri());
    const previous = model.nextOrPreviousReference(first, false);
    try std.testing.expectEqualStrings("file:///b", previous.uri());
}

test "references: empty model" {
    const links = [_]LocationLink{};
    var model = try ReferencesModel.init(std.testing.allocator, &links, "References");
    defer model.deinit();
    try std.testing.expect(model.isEmpty());
    try std.testing.expectEqual(@as(?*const references_model.OneReference, null), model.firstReference());
    try std.testing.expectEqual(@as(?*const references_model.OneReference, null), model.nearestReference("file:///a", Position.init(1, 1)));
}

// A foreign resource can have two distinct UTF-16 locations whose temporary
// byte-range projection was clamped by the originating model.
test "references: preserve distinct foreign UTF-16 locations" {
    var first = link("file:///a", Range.init(1, 2, 1, 2));
    var second = first;
    first.range_utf16 = Range.init(1, 3, 1, 4);
    second.range_utf16 = Range.init(1, 5, 1, 6);
    var model = try ReferencesModel.init(std.testing.allocator, &.{ second, first, first }, "References");
    defer model.deinit();
    try std.testing.expectEqual(@as(usize, 2), model.references.len);
    try std.testing.expectEqual(@as(usize, 3), model.references[0].link.range_utf16.?.startColumn);
    try std.testing.expectEqual(@as(usize, 5), model.references[1].link.range_utf16.?.startColumn);
}

const ITextModel = @import("../../../../common/model.zig").ITextModel;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const languages = @import("../../../../common/languages.zig");
const CancellationToken = @import("../../../../../base/common/cancellation.zig").CancellationToken;
const std_uri = @import("../../../../../base/common/stdUri.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type, comptime window_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const frameText = native.frameText;
    const seedFile = window_fixture.seedFile;
    return struct {
        test "Workbench: symbol navigation anchor resolves another document without changing the source cursor" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source = try seedFile(a, io, &tmp, "source.txt", "one\nsecond");
            defer a.free(source);
            const seeded = try seedFile(a, io, &tmp, "anchor.txt", "first\n😀 target");
            defer a.free(seeded);
            const target = try tmp.dir.realPathFileAlloc(io, "anchor.txt", a);
            defer a.free(target);
            const uri = try std_uri.resourceKeyFromComponents(a, .{ .scheme = "file", .path = target });
            defer a.free(uri);
            const window = try TestWindow.init(a, io, &.{source}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const Probe = struct {
                calls: usize = 0,
                position: Position = .init(1, 1),
                fn definition(ctx: *anyopaque, alloc: Allocator, model: ITextModel, position: Position, _: CancellationToken) ![]languages.LocationLink {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.calls += 1;
                    self.position = position;
                    const links = try alloc.alloc(languages.LocationLink, 1);
                    const range = Range.init(2, 6, 2, 12);
                    links[0] = .{ .uri = try std_uri.resourceKey(alloc, model.uri()), .range = range, .target_selection_range = range };
                    return links;
                }
            };
            var probe = Probe{};
            const registration = try wb.language_extensions.features.?.definition_provider.register(.{ .language = "*" }, .{ .context = &probe, .provide_definition = Probe.definition });
            defer registration.dispose();
            const editor = wb.activeTab().?.editor;
            try editor.setCursorPosition(.init(1, 2));
            const action = @import("../../browser/goToCommands.zig").peek_definition;
            const controller = editor.getContribution(@import("../../browser/peek/referencesController.zig").ReferencesController).?;
            // A second request supersedes the first before delivery.
            for ([_]usize{ 1, 4 }) |column| {
                try wb.symbol_navigation.runAtLocation(editor, action, wb.text_model_api, .{ .uri = uri, .range = .init(2, column, 2, column) }, .init(2, 1));
            }
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while (controller.peek == null and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expectEqual(1, probe.calls);
            try std.testing.expectEqual(Position.init(2, "😀 ".len + 1), probe.position);
            try std.testing.expect(controller.peek != null);
            try std.testing.expect(std.mem.endsWith(u8, controller.peek.?.entries[0].link.uri, "anchor.txt"));
            try std.testing.expectEqual(Position.init(1, 2), editor.modelCursorPosition());
            try std.testing.expect(wb.activeTab().?.editor == editor);
        }

        test "Workbench: symbol navigation showReferences resumes after opening the requested file" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const seeded = try seedFile(allocator, io, &tmp, "unopened.txt", "first\n😀 target");
            defer allocator.free(seeded);
            const path = try tmp.dir.realPathFileAlloc(io, "unopened.txt", allocator);
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            {
                const Args = @import("../../browser/goToCommands.zig").GenericLocationsArgs;
                const uri = try std_uri.resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = path });
                defer allocator.free(uri);
                const range = @import("../../../../common/core/range.zig").Range.init(2, 4, 2, 10);
                const args = Args{
                    .resource = uri,
                    .position = .init(2, 4),
                    .locations = &.{.{ .uri = uri, .range = range, .target_selection_range = range, .target_selection_range_utf16 = range }},
                };
                try std.testing.expect(try wb.commands.platform.executeWithArgument("editor.action.showReferences", @import("../../../../../platform/commands/common/commands.zig").CommandArgument.from(Args, &args)));
            }
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while (wb.symbol_navigation.pending_references == null and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            const references = wb.symbol_navigation.pending_references orelse return error.TestExpectedReferences;
            try std.testing.expectEqual(1, references.references.len);
            try std.testing.expect(std.mem.endsWith(u8, references.references[0].uri(), "unopened.txt"));
            const editor = wb.activeTab().?.editor;
            try std.testing.expectEqual(2, editor.modelCursorPosition().lineNumber);
            try std.testing.expectEqual("😀 ".len + 1, editor.modelCursorPosition().column);
        }

        test "Workbench: showReferences accepts JSON location arguments from extension hosts" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const seeded = try seedFile(allocator, io, &tmp, "json-refs.txt", "first\nsecond");
            defer allocator.free(seeded);
            const path = try tmp.dir.realPathFileAlloc(io, "json-refs.txt", allocator);
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const uri_components = try std_uri.jsonComponents(arena, try std.Uri.parse(try std_uri.resourceKeyFromComponents(arena, .{ .scheme = "file", .path = path })));
            var range: std.json.ObjectMap = .empty;
            try range.put(arena, "startLineNumber", .{ .integer = 2 });
            try range.put(arena, "startColumn", .{ .integer = 2 });
            try range.put(arena, "endLineNumber", .{ .integer = 2 });
            try range.put(arena, "endColumn", .{ .integer = 5 });
            var location: std.json.ObjectMap = .empty;
            try location.put(arena, "uri", uri_components);
            try location.put(arena, "range", .{ .object = range });
            var location_array = std.json.Array.init(arena);
            try location_array.append(.{ .object = location });
            var position: std.json.ObjectMap = .empty;
            try position.put(arena, "lineNumber", .{ .integer = 2 });
            try position.put(arena, "column", .{ .integer = 2 });
            var arguments = std.json.Array.init(arena);
            try arguments.append(uri_components);
            try arguments.append(.{ .object = position });
            try arguments.append(.{ .array = location_array });
            try arguments.append(.{ .string = "goto" });
            var arguments_value: std.json.Value = .{ .array = arguments };
            try std.testing.expect(try wb.commands.platform.executeWithArgument("editor.action.showReferences", @import("../../../../../platform/commands/common/commands.zig").CommandArgument.from(std.json.Value, &arguments_value)));
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while ((wb.symbol_navigation.pending_locations != null or wb.activeTab() == null) and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            const editor = wb.activeTab().?.editor;
            try std.testing.expect(std.mem.endsWith(u8, editor.model.uri().path.raw, "json-refs.txt"));
            try std.testing.expectEqual(Position.init(2, 2), editor.modelCursorPosition());
        }

        test "Workbench: definitions peek lists targets with source previews" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "peek.txt", "first line\nsecond line\n");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            const uri = try std_uri.resourceKey(allocator, tab.editor.model.uri());
            defer allocator.free(uri);
            const links = [_]languages.LocationLink{
                .{ .uri = uri, .range = Range.init(1, 1, 1, 6), .target_selection_range = Range.init(1, 1, 1, 6) },
                .{ .uri = uri, .range = Range.init(2, 1, 2, 7), .target_selection_range = Range.init(2, 1, 2, 7) },
            };
            const references = tab.editor.getContribution(@import("../../browser/peek/referencesController.zig").ReferencesController).?;
            references.show(&links, Position.init(1, 1), "Definitions");
            defer references.dismiss();
            try std.testing.expect(references.peek != null);
            const preview = references.peek.?.preview.editor;
            try std.testing.expect(preview.in_reference_search_editor);
            try std.testing.expect(!tab.editor.in_reference_search_editor);
            try std.testing.expect(preview.model == tab.editor.model);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const text = try frameText(allocator, wb.ui_window.grid());
            defer allocator.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "peek.txt:1:1") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "peek.txt:2:1") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "first line") != null);
        }

        test "Remaining commands: symbol peek and open to side use provider targets" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "symbol.txt", "definition\nreference\ncall");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const Fake = struct {
                fn definition(_: *anyopaque, a: Allocator, model: ITextModel, _: Position, _: CancellationToken) ![]languages.LocationLink {
                    const links = try a.alloc(languages.LocationLink, 1);
                    const range = Range.init(1, 1, 1, 11);
                    links[0] = .{ .uri = try std_uri.resourceKey(a, model.uri()), .range = range, .target_selection_range = range };
                    return links;
                }
            };
            var context: usize = 0;
            const registration = try wb.language_extensions.features.?.definition_provider.register(.{ .language = "*" }, .{ .context = &context, .provide_definition = Fake.definition });
            defer registration.dispose();
            const editor = wb.activeTab().?.editor;
            const keys = &wb.context_keys;
            const sticky = editor.getContribution(@import("../../../stickyScroll/browser/stickyScrollController.zig").StickyScrollController).?;
            try editor.setCursorPosition(.init(3, 1));
            sticky.onMouseClick(.{ .model_line = 2, .position = .init(2, 1), .end_line = 3, .folding_icon = false, .mods = .{ .ctrl = true }, .button = .left });
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
            const References = @import("../../browser/peek/referencesController.zig").ReferencesController;
            const references = editor.getContribution(References).?;
            try editor.setCursorPosition(Position.init(3, 1));
            try wb.commands.execute("editor.action.peekDefinition");
            try std.testing.expect(references.peek != null);
            try std.testing.expect(keys.getValue("referenceSearchVisible").boolean);
            try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
            try wb.commands.execute("openReference");
            try std.testing.expect(references.peek == null);
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
            try std.testing.expect(!keys.getValue("referenceSearchVisible").boolean);
            try wb.commands.execute("editor.action.peekDefinition");
            try wb.commands.execute("closeReferenceSearch");
            try std.testing.expect(references.peek == null);
            try std.testing.expect(!keys.getValue("referenceSearchVisible").boolean);
            try editor.setCursorPosition(Position.init(3, 1));
            try wb.commands.execute("editor.action.revealDefinitionAside");
            try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
            try std.testing.expect(wb.activeTab().?.editor != editor);
            try std.testing.expectEqual(@as(usize, 1), wb.activeTab().?.editor.modelCursorPosition().lineNumber);
            try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
            try wb.commands.execute("editor.action.peekDefinition");
            const other = wb.activeTab().?.editor.getContribution(References).?;
            try std.testing.expect(other != references);
            try std.testing.expect(other.peek != null);
            try std.testing.expect(references.peek == null);
            const preview = other.peek.?.preview.editor;
            var disposed = false;
            _ = try preview.on_will_dispose.listen(&disposed, struct {
                fn closed(_: void, flag: *bool) !void {
                    flag.* = true;
                }
            }.closed);
            try wb.commands.execute("workbench.action.closeActiveEditor");
            try std.testing.expect(disposed);
            try std.testing.expect(references.peek == null);
        }
    };
}
