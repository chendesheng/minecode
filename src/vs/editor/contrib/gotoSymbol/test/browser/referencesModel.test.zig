// Port of `src/vs/editor/contrib/gotoSymbol/test/browser/referencesModel.test.ts`.
const std = @import("std");
const ui = @import("ui");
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

test "references: ranges are sorted and deduplicated in UTF-8 columns" {
    const first = link("file:///a", Range.init(1, 3, 1, 4));
    const second = link("file:///a", Range.init(1, 5, 1, 6));
    var model = try ReferencesModel.init(std.testing.allocator, &.{ second, first, first }, "References");
    defer model.deinit();
    try std.testing.expectEqual(@as(usize, 2), model.references.len);
    try std.testing.expectEqual(@as(usize, 3), model.references[0].range().startColumn);
    try std.testing.expectEqual(@as(usize, 5), model.references[1].range().startColumn);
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
            while (controller.widget == null and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expectEqual(1, probe.calls);
            try std.testing.expectEqual(Position.init(2, "😀 ".len + 1), probe.position);
            try std.testing.expect(controller.widget != null);
            try std.testing.expect(std.mem.endsWith(u8, controller.model.?.references[0].link.uri, "anchor.txt"));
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
            const PeekController = @import("../../browser/peek/referencesController.zig").ReferencesController;
            while ((wb.activeTab() == null or wb.activeTab().?.editor.getContribution(PeekController) == null or wb.activeTab().?.editor.getContribution(PeekController).?.widget == null) and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            const editor = wb.activeTab().?.editor;
            const controller = editor.getContribution(PeekController) orelse return error.TestExpectedReferences;
            const references = controller.model orelse return error.TestExpectedReferences;
            try std.testing.expectEqual(1, references.references.len);
            try std.testing.expect(std.mem.endsWith(u8, references.references[0].uri(), "unopened.txt"));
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

        test "Workbench: showReferences resolves UTF-16 ranges for unopened unicode targets" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source_path = try seedFile(allocator, io, &tmp, "source.txt", "{\n}\n");
            defer allocator.free(source_path);
            try tmp.dir.writeFile(io, .{ .sub_path = "unicode-target.txt", .data = "é😀x\n" });
            const target_path = try tmp.dir.realPathFileAlloc(io, "unicode-target.txt", allocator);
            defer allocator.free(target_path);
            const window = try TestWindow.init(allocator, io, &.{source_path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const source_components = try std_uri.jsonComponents(arena, wb.activeTab().?.editor.model.uri());
            const target_key = try std_uri.resourceKeyFromComponents(arena, .{ .scheme = "file", .path = target_path });
            const target_components = try std_uri.jsonComponents(arena, try std.Uri.parse(target_key));
            var range: std.json.ObjectMap = .empty;
            try range.put(arena, "startLineNumber", .{ .integer = 1 });
            try range.put(arena, "startColumn", .{ .integer = 4 });
            try range.put(arena, "endLineNumber", .{ .integer = 1 });
            try range.put(arena, "endColumn", .{ .integer = 5 });
            var location: std.json.ObjectMap = .empty;
            try location.put(arena, "uri", target_components);
            try location.put(arena, "range", .{ .object = range });
            var locations = std.json.Array.init(arena);
            try locations.append(.{ .object = location });
            var position: std.json.ObjectMap = .empty;
            try position.put(arena, "lineNumber", .{ .integer = 1 });
            try position.put(arena, "column", .{ .integer = 1 });
            var arguments = std.json.Array.init(arena);
            try arguments.append(source_components);
            try arguments.append(.{ .object = position });
            try arguments.append(.{ .array = locations });
            var arguments_value: std.json.Value = .{ .array = arguments };
            try std.testing.expect(try wb.commands.platform.executeWithArgument("editor.action.showReferences", @import("../../../../../platform/commands/common/commands.zig").CommandArgument.from(std.json.Value, &arguments_value)));
            const References = @import("../../browser/peek/referencesController.zig").ReferencesController;
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.symbol_navigation.pending_locations == null) {
                    if (wb.activeTab().?.editor.getContribution(References)) |controller| {
                        if (controller.widget != null and controller.model != null) break;
                    }
                }
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expect(wb.symbol_navigation.pending_locations == null);
            const editor = wb.activeTab().?.editor;
            const controller = editor.getContribution(References) orelse return error.TestExpectedReferences;
            const model = controller.model orelse return error.TestExpectedReferences;
            var target_reference: ?*const references_model.OneReference = null;
            for (model.references) |*reference| {
                if (std.mem.endsWith(u8, reference.uri(), "/unicode-target.txt")) target_reference = reference;
            }
            const reference = target_reference orelse return error.ReferenceTargetMissing;
            const reference_range = reference.range();
            try std.testing.expectEqual(@as(usize, 1), reference_range.startLineNumber);
            try std.testing.expectEqual(@as(usize, 7), reference_range.startColumn);
            try std.testing.expectEqual(@as(usize, 8), reference_range.endColumn);
            controller.goToNextOrPreviousReference(true);
            const open_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < open_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.activeTab()) |tab| {
                    if (std.mem.endsWith(u8, tab.editor.path, "unicode-target.txt")) break;
                }
                time_compat.sleepMillis(io, 1);
            }
            const target_editor = wb.activeTab().?.editor;
            try std.testing.expect(std.mem.endsWith(u8, target_editor.path, "unicode-target.txt"));
            try std.testing.expectEqual(Position.init(1, 7), target_editor.modelCursorPosition());
            const selection = try target_editor.getModelSelections();
            defer allocator.free(selection);
            try std.testing.expect(selection[0].isEmpty());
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
            try std.testing.expect(references.widget != null);
            const preview = references.widget.?.preview.editor;
            try std.testing.expect(preview.in_reference_search_editor);
            try std.testing.expect(!tab.editor.in_reference_search_editor);
            try std.testing.expect(preview.model == tab.editor.model);
            const settle_deadline = time_compat.milliTimestamp(io) + 5000;
            while (references.model.?.groups[0].preview == null and time_compat.milliTimestamp(io) < settle_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expect(references.model.?.groups[0].preview != null);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const text = try frameText(allocator, wb.ui_window.grid());
            defer allocator.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "first line") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "second line") != null);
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
                fn references(_: *anyopaque, a: Allocator, model: ITextModel, _: Position, _: languages.ReferenceContext, _: CancellationToken) ![]languages.Location {
                    const locations = try a.alloc(languages.Location, 2);
                    locations[0] = .{ .uri = try std_uri.resourceKey(a, model.uri()), .range = Range.init(1, 1, 1, 11) };
                    locations[1] = .{ .uri = try std_uri.resourceKey(a, model.uri()), .range = Range.init(2, 1, 2, 10) };
                    return locations;
                }
            };
            var context: usize = 0;
            const registration = try wb.language_extensions.features.?.definition_provider.register(.{ .language = "*" }, .{ .context = &context, .provide_definition = Fake.definition });
            defer registration.dispose();
            const reference_registration = try wb.language_extensions.features.?.reference_provider.register(.{ .language = "*" }, .{ .context = &context, .provide_references = Fake.references });
            defer reference_registration.dispose();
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
            try std.testing.expect(references.widget != null);
            try std.testing.expect(keys.getValue("referenceSearchVisible").boolean);
            try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
            try wb.commands.execute("openReference");
            try std.testing.expect(references.widget == null);
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
            try std.testing.expect(!keys.getValue("referenceSearchVisible").boolean);
            try wb.commands.execute("editor.action.peekDefinition");
            try wb.commands.execute("closeReferenceSearch");
            try std.testing.expect(references.widget == null);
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
            try std.testing.expect(other.widget != null);
            try std.testing.expect(references.widget == null);
            const preview = other.widget.?.preview.editor;
            var disposed = false;
            _ = try preview.on_will_dispose.listen(&disposed, struct {
                fn closed(_: void, flag: *bool) !void {
                    flag.* = true;
                }
            }.closed);
            try wb.commands.execute("workbench.action.closeActiveEditor");
            try std.testing.expect(disposed);
            try std.testing.expect(references.widget == null);
        }

        test "Workbench: reference peek widget renders title, preview, decorations and tree" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source_path = try seedFile(allocator, io, &tmp, "src/app.ts", "const value = 1;\nvalue;\nvalue;\n");
            defer allocator.free(source_path);
            const other_path = try seedFile(allocator, io, &tmp, "lib/other.ts", "const value = 2;\n");
            defer allocator.free(other_path);
            const other_absolute = try tmp.dir.realPathFileAlloc(io, "lib/other.ts", allocator);
            defer allocator.free(other_absolute);
            const window = try TestWindow.init(allocator, io, &.{source_path}, 140, 30);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            const source_uri = try std_uri.resourceKey(allocator, tab.editor.model.uri());
            defer allocator.free(source_uri);
            const other_uri = try std_uri.resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = other_absolute });
            defer allocator.free(other_uri);
            const links = [_]languages.LocationLink{
                .{ .uri = source_uri, .range = Range.init(2, 1, 2, 6), .target_selection_range = Range.init(2, 1, 2, 6) },
                .{ .uri = source_uri, .range = Range.init(3, 1, 3, 6), .target_selection_range = Range.init(3, 1, 3, 6) },
                .{ .uri = other_uri, .range = Range.init(1, 1, 1, 6), .target_selection_range = Range.init(1, 1, 1, 6) },
            };
            const References = @import("../../browser/peek/referencesController.zig").ReferencesController;
            const controller = tab.editor.getContribution(References).?;
            controller.show(&links, Position.init(2, 1), "References");
            defer controller.dismiss();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while ((controller.widget == null or controller.widget.?.tree == null or controller.widget.?.tree.?.count() < 4) and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            const widget = controller.widget.?;
            try std.testing.expect(widget.preview_width > 0);
            try std.testing.expect(widget.tree_width > 0);
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqual(@as(usize, 2), controller.model.?.groups.len);
            try std.testing.expectEqual(@as(usize, 3), controller.model.?.references.len);
            try std.testing.expectEqualStrings("app.ts", widget.peek.title);
            try std.testing.expect(std.mem.endsWith(u8, widget.peek.detail, "src"));
            try std.testing.expectEqualStrings("References (3)", widget.peek.meta);
            try std.testing.expect(widget.preview_width > widget.tree_width);
            try std.testing.expect(widget.preview.isMounted());
            try std.testing.expect(widget.hasTreeFocus());
            try std.testing.expect(!widget.isPreviewEditorFocused());
            const keys = &wb.context_keys;
            try std.testing.expect(keys.getValue("referenceSearchVisible").boolean);
            try std.testing.expect(!keys.getValue("inReferenceSearchEditor").boolean);
            try std.testing.expectEqual(@as(usize, 2), controller.getFocusedReference().?.range().startLineNumber);
            const preview = widget.preview.editor;
            const preview_model = preview.getModel().?;
            try std.testing.expect(preview_model == tab.editor.getModel().?);
            var preview_text = try preview_model.getValue(.LF, false);
            defer preview_text.deinit();
            try std.testing.expect(std.mem.indexOf(u8, preview_text.items, "const value = 1;") != null);
            const decorations_manager = widget.decorations orelse return error.MissingDecorations;
            const decorations = try preview_model.getAllDecorations(decorations_manager.owner_id, false);
            defer allocator.free(decorations);
            var reference_decoration_count: usize = 0;
            for (decorations) |decoration| {
                const class_name = decoration.options.className orelse continue;
                if (!std.mem.eql(u8, class_name, "reference-decoration")) continue;
                reference_decoration_count += 1;
                if (reference_decoration_count == 1) try std.testing.expectEqual(@as(usize, 2), decoration.range.startLineNumber);
                if (reference_decoration_count == 2) try std.testing.expectEqual(@as(usize, 3), decoration.range.startLineNumber);
            }
            try std.testing.expectEqual(@as(usize, 2), reference_decoration_count);

            // Focus commands switch between the tree and the preview editor.
            try wb.commands.execute("togglePeekWidgetFocus");
            try std.testing.expect(widget.isPreviewEditorFocused());
            try std.testing.expect(!widget.hasTreeFocus());
            try std.testing.expect(keys.getValue("inReferenceSearchEditor").boolean);
            try wb.commands.execute("togglePeekWidgetFocus");
            try std.testing.expect(!widget.isPreviewEditorFocused());
            try std.testing.expect(widget.hasTreeFocus());
            try std.testing.expect(!keys.getValue("inReferenceSearchEditor").boolean);

            // Decorations follow same-length edits before a reference and are
            // dropped with the reference ignored when its length changes.
            try preview.setCursorPosition(Position.init(2, 1));
            try preview.insertText("x");
            try std.testing.expectEqual(Range.init(2, 2, 2, 7), controller.model.?.references[1].range());
            try preview.setCursorPosition(Position.init(2, 3));
            try preview.insertText("y");
            try std.testing.expectEqual(Range.init(2, 2, 2, 7), controller.model.?.references[1].range());
            const after_edit_decorations = try preview_model.getAllDecorations(decorations_manager.owner_id, false);
            defer allocator.free(after_edit_decorations);
            var after_edit_count: usize = 0;
            for (after_edit_decorations) |decoration| {
                if (decoration.options.className) |class_name| {
                    if (std.mem.eql(u8, class_name, "reference-decoration")) after_edit_count += 1;
                }
            }
            try std.testing.expectEqual(@as(usize, 1), after_edit_count);

            const text = try frameText(allocator, wb.ui_window.grid());
            defer allocator.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "app.ts") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "References (3)") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "const value = 1;") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "value;") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "other.ts") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "×") != null);

            // Selecting a reference in the other (unopened) file resolves its
            // preview asynchronously and updates the title.
            var other_reference: ?*const references_model.OneReference = null;
            for (controller.model.?.references) |*reference| {
                if (std.mem.endsWith(u8, reference.uri(), "other.ts")) other_reference = reference;
            }
            const other = other_reference orelse return error.MissingOtherReference;
            widget.setSelection(other);
            const other_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < other_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (widget.preview.editor.getModel()) |model| {
                    var value = model.getValue(.LF, false) catch continue;
                    defer value.deinit();
                    if (std.mem.indexOf(u8, value.items, "const value = 2;") != null) break;
                }
                time_compat.sleepMillis(io, 1);
            }
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqualStrings("other.ts", widget.peek.title);
            try std.testing.expectEqual(@as(usize, 1), controller.getFocusedReference().?.range().startLineNumber);
            try std.testing.expect(std.mem.endsWith(u8, widget.peek.detail, "lib"));
            const other_preview = widget.preview.editor.getModel().?;
            var other_text = try other_preview.getValue(.LF, false);
            defer other_text.deinit();
            try std.testing.expect(std.mem.indexOf(u8, other_text.items, "const value = 2;") != null);
            const other_decorations = try other_preview.getAllDecorations(decorations_manager.owner_id, false);
            defer allocator.free(other_decorations);
            var other_decoration_count: usize = 0;
            for (other_decorations) |decoration| {
                if (decoration.options.className) |class_name| {
                    if (std.mem.eql(u8, class_name, "reference-decoration") and decoration.range.startLineNumber == 1) other_decoration_count += 1;
                }
            }
            try std.testing.expectEqual(@as(usize, 1), other_decoration_count);
            const other_frame = try frameText(allocator, wb.ui_window.grid());
            defer allocator.free(other_frame);
            try std.testing.expect(std.mem.indexOf(u8, other_frame, "const value = 2;") != null);
        }

        test "Workbench: reference peek widget keys, open commands and preview mouse" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "keys.ts", "value;\nvalue;\nvalue;\n");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            const editor = tab.editor;
            const uri = try std_uri.resourceKey(allocator, editor.model.uri());
            defer allocator.free(uri);
            const links = [_]languages.LocationLink{
                .{ .uri = uri, .range = Range.init(1, 1, 1, 6), .target_selection_range = Range.init(1, 1, 1, 6) },
                .{ .uri = uri, .range = Range.init(2, 1, 2, 6), .target_selection_range = Range.init(2, 1, 2, 6) },
                .{ .uri = uri, .range = Range.init(3, 1, 3, 6), .target_selection_range = Range.init(3, 1, 3, 6) },
            };
            const References = @import("../../browser/peek/referencesController.zig").ReferencesController;
            const controller = editor.getContribution(References).?;
            const keys = &wb.context_keys;
            controller.show(&links, Position.init(1, 1), "References");
            defer controller.dismiss();
            try std.testing.expectEqual(@as(usize, 1), controller.getFocusedReference().?.range().startLineNumber);

            var f4 = ui.KeyEvent{ .key = .f4 };
            try editor.on_did_key_down.fire(&f4);
            try std.testing.expect(f4.default_prevented);
            try std.testing.expect(controller.widget != null);
            try std.testing.expectEqual(@as(usize, 2), controller.widget.?.position().?.lineNumber);
            try std.testing.expectEqual(@as(usize, 2), controller.getFocusedReference().?.range().startLineNumber);
            try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);

            var shift_f4 = ui.KeyEvent{ .key = .f4, .mods = .{ .shift = true } };
            try editor.on_did_key_down.fire(&shift_f4);
            try std.testing.expectEqual(@as(usize, 1), controller.widget.?.position().?.lineNumber);
            try std.testing.expectEqual(@as(usize, 1), controller.getFocusedReference().?.range().startLineNumber);
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);

            try wb.commands.execute("goToNextReferenceFromEmbeddedEditor");
            try std.testing.expectEqual(@as(usize, 2), controller.widget.?.position().?.lineNumber);
            try wb.commands.execute("goToPreviousReferenceFromEmbeddedEditor");
            try std.testing.expectEqual(@as(usize, 1), controller.widget.?.position().?.lineNumber);

            var escape = ui.KeyEvent{ .key = .escape };
            try editor.on_did_key_down.fire(&escape);
            try std.testing.expect(escape.default_prevented);
            try std.testing.expect(controller.widget == null);
            try std.testing.expect(!keys.getValue("referenceSearchVisible").boolean);
            try std.testing.expect(editor.hasTextFocus());

            // The openReference command opens the focused reference in the editor.
            controller.show(&links, Position.init(1, 1), "References");
            try wb.commands.execute("openReference");
            try std.testing.expect(controller.widget == null);
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);

            controller.show(&links, Position.init(1, 1), "References");
            try wb.commands.execute("closeReferenceSearchEditor");
            try std.testing.expect(controller.widget == null);

            // Double-clicking inside the preview opens the clicked location and
            // marks the event handled.
            controller.show(&links, Position.init(1, 1), "References");
            const widget = controller.widget.?;
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while (widget.preview.editor.getModel() == null and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            var double_click = ui.MouseEvent{ .kind = .down, .button = .left, .detail = 2 };
            try widget.preview.editor.on_did_mouse_event.fire(.{
                .target = .{ .type = .content_text, .position = Position.init(3, 2), .range = Range.init(3, 1, 3, 6) },
                .event = &double_click,
            });
            try std.testing.expect(double_click.default_prevented);
            try std.testing.expect(controller.widget == null);
            try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);

            // Clicking the title opens the focused reference.
            controller.show(&links, Position.init(1, 1), "References");
            const titled = controller.widget.?;
            const title_deadline = time_compat.milliTimestamp(io) + 5000;
            while (titled.preview.editor.getModel() == null and time_compat.milliTimestamp(io) < title_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            titled.setSelection(&controller.model.?.references[1]);
            var title_click = ui.MouseEvent{ .kind = .down, .button = .left };
            titled.peek.on_title_click.?(titled.peek.title_click_context.?, &title_click);
            try std.testing.expect(controller.widget == null);
            try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);

            controller.show(&links, Position.init(2, 1), "References");
            var side_enter = ui.KeyEvent{ .key = .enter, .mods = .{ .ctrl = true } };
            try editor.on_did_key_down.fire(&side_enter);
            try std.testing.expect(side_enter.default_prevented);
            try std.testing.expectEqual(@as(usize, 2), wb.groupCount());
            try std.testing.expect(wb.activeTab().?.editor != editor);
            try std.testing.expectEqual(@as(usize, 2), wb.activeTab().?.editor.modelCursorPosition().lineNumber);
            try std.testing.expect(controller.widget != null);
        }

        test "Workbench: reference peek empty model and persisted layout" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "layout.ts", "value;\n");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            const uri = try std_uri.resourceKey(allocator, tab.editor.model.uri());
            defer allocator.free(uri);
            const References = @import("../../browser/peek/referencesController.zig").ReferencesController;
            const controller = tab.editor.getContribution(References).?;
            defer controller.dismiss();

            const empty_links = [_]languages.LocationLink{};
            const empty_model = try references_model.ReferencesModel.init(allocator, &empty_links, "References");
            controller.toggleWidget(Range.init(1, 1, 1, 1), empty_model, true);
            const empty_widget = controller.widget.?;
            try std.testing.expectEqualStrings("", empty_widget.peek.title);
            try std.testing.expectEqualStrings("", empty_widget.peek.meta);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const text = try frameText(allocator, wb.ui_window.grid());
            defer allocator.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "No results") != null);
            controller.closeWidget(false);
            try std.testing.expect(controller.widget == null);

            const links = [_]languages.LocationLink{
                .{ .uri = uri, .range = Range.init(1, 1, 1, 6), .target_selection_range = Range.init(1, 1, 1, 6) },
            };
            controller.show(&links, Position.init(1, 1), "References");
            controller.widget.?.layout_data.ratio = 0.55;
            controller.closeWidget(false);
            const stored = wb.storage_service.get("peekViewLayout", .profile, null) orelse return error.MissingLayoutStorage;
            try std.testing.expect(std.mem.indexOf(u8, stored, "\"ratio\":0.55") != null);
            controller.show(&links, Position.init(1, 1), "References");
            try std.testing.expectApproxEqAbs(@as(f64, 0.55), controller.widget.?.layout_data.ratio, 0.001);
        }

        test "Workbench: reference peek tree mouse selection and resizing" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "mouse.ts", "value;\nvalue;\nvalue;\n");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            const editor = tab.editor;
            const uri = try std_uri.resourceKey(allocator, editor.model.uri());
            defer allocator.free(uri);
            const links = [_]languages.LocationLink{
                .{ .uri = uri, .range = Range.init(1, 1, 1, 6), .target_selection_range = Range.init(1, 1, 1, 6) },
                .{ .uri = uri, .range = Range.init(2, 1, 2, 6), .target_selection_range = Range.init(2, 1, 2, 6) },
                .{ .uri = uri, .range = Range.init(3, 1, 3, 6), .target_selection_range = Range.init(3, 1, 3, 6) },
            };
            const References = @import("../../browser/peek/referencesController.zig").ReferencesController;
            const controller = editor.getContribution(References).?;
            controller.show(&links, Position.init(1, 1), "References");
            defer controller.dismiss();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const widget = controller.widget.?;
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while ((controller.model.?.groups[0].preview == null or widget.tree == null or widget.tree.?.count() < 3) and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);

            const x_win = widget.tree_rect.x.snap() + 4;
            const y_win = widget.tree_rect.y.snap() + 1;
            var click = ui.MouseEvent{
                .kind = .down,
                .button = .left,
                .x = x_win - widget.last_origin_x,
                .y = y_win - widget.last_origin_y,
            };
            try editor.on_did_mouse_event.fire(.{ .target = .{}, .event = &click });
            try std.testing.expect(click.default_prevented);
            try std.testing.expectEqual(@as(usize, 2), widget.focusedReference().?.range().startLineNumber);
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);

            var arrow_down = ui.KeyEvent{ .key = .down };
            try editor.on_did_key_down.fire(&arrow_down);
            try std.testing.expect(arrow_down.default_prevented);
            try std.testing.expectEqual(@as(usize, 3), widget.focusedReference().?.range().startLineNumber);
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
            var enter_key = ui.KeyEvent{ .key = .enter };
            try editor.on_did_key_down.fire(&enter_key);
            try std.testing.expect(enter_key.default_prevented);
            try std.testing.expect(controller.widget != null);
            try std.testing.expectEqual(@as(usize, 3), controller.widget.?.position().?.lineNumber);
            try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
            try renderFrame(wb, &out.writer);

            const start_height = widget.peek.zone.height;
            const zone_top: usize = @intFromFloat(@max(0, widget.peek.zone.top));
            const bottom_y = widget.last_top_inset + zone_top + widget.peek.zone.height - 1;
            var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = widget.peek.zone.left + 2, .y = bottom_y };
            try editor.on_did_mouse_event.fire(.{ .target = .{}, .event = &down });
            try std.testing.expect(down.default_prevented);
            try std.testing.expect(widget.peek.zone.resize != null);
            var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = widget.peek.zone.left + 2, .y = bottom_y + 1 };
            try editor.on_did_mouse_event.fire(.{ .target = .{}, .event = &move });
            try std.testing.expect(move.default_prevented);
            try renderFrame(wb, &out.writer);
            const max_zone_height = @max(6, editor.textHeight() -| 1);
            const resized_height = @min(start_height + 1, max_zone_height);
            try std.testing.expectEqual(resized_height, widget.peek.zone.height);
            try std.testing.expectEqual(resized_height, widget.layout_data.height_in_lines);
            var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = widget.peek.zone.left + 2, .y = bottom_y + 1 };
            try editor.on_did_mouse_event.fire(.{ .target = .{}, .event = &up });
            try std.testing.expect(widget.peek.zone.resize == null);

            controller.closeWidget(false);
            controller.show(&links, Position.init(1, 1), "References");
            try renderFrame(wb, &out.writer);
            const max_show_height = @max(12, editor.textHeight() * 4 / 5);
            try std.testing.expectEqual(@min(resized_height, max_show_height), controller.widget.?.peek.zone.height);
        }

        test "Workbench: reference peek missing preview falls back to placeholder" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "present.ts", "value;\n");
            defer allocator.free(path);
            const present_absolute = try tmp.dir.realPathFileAlloc(io, "present.ts", allocator);
            defer allocator.free(present_absolute);
            const missing_path = try std.fmt.allocPrint(allocator, "{s}/absent.ts", .{std.fs.path.dirname(present_absolute).?});
            defer allocator.free(missing_path);
            const missing_uri = try std_uri.resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = missing_path });
            defer allocator.free(missing_uri);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            const links = [_]languages.LocationLink{
                .{ .uri = missing_uri, .range = Range.init(1, 1, 1, 6), .target_selection_range = Range.init(1, 1, 1, 6) },
            };
            const model = try references_model.ReferencesModel.init(allocator, &links, "References");
            const References = @import("../../browser/peek/referencesController.zig").ReferencesController;
            const controller = tab.editor.getContribution(References).?;
            controller.toggleWidget(Range.init(1, 1, 1, 1), model, true);
            defer controller.dismiss();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const widget = controller.widget.?;
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (widget.preview.editor.getModel()) |preview_model| {
                    var value = preview_model.getValue(.LF, false) catch continue;
                    defer value.deinit();
                    if (std.mem.indexOf(u8, value.items, "no preview available") != null) break;
                }
                time_compat.sleepMillis(io, 1);
            }
            try renderFrame(wb, &out.writer);
            const text = try frameText(allocator, wb.ui_window.grid());
            defer allocator.free(text);
            try std.testing.expect(std.mem.indexOf(u8, text, "no preview available") != null);
        }

        test "Workbench: reference peek navigation across documents transfers the widget" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path_a = try seedFile(allocator, io, &tmp, "a.ts", "value;\nvalue;\n");
            defer allocator.free(path_a);
            const path_b = try seedFile(allocator, io, &tmp, "b.ts", "value;\n");
            defer allocator.free(path_b);
            const absolute_a = try tmp.dir.realPathFileAlloc(io, "a.ts", allocator);
            defer allocator.free(absolute_a);
            const absolute_b = try tmp.dir.realPathFileAlloc(io, "b.ts", allocator);
            defer allocator.free(absolute_b);
            const uri_a = try std_uri.resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = absolute_a });
            defer allocator.free(uri_a);
            const uri_b = try std_uri.resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = absolute_b });
            defer allocator.free(uri_b);
            const window = try TestWindow.init(allocator, io, &.{path_a}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const source_editor = wb.activeTab().?.editor;
            const links = [_]languages.LocationLink{
                .{ .uri = uri_a, .range = Range.init(1, 1, 1, 6), .target_selection_range = Range.init(1, 1, 1, 6) },
                .{ .uri = uri_a, .range = Range.init(2, 1, 2, 6), .target_selection_range = Range.init(2, 1, 2, 6) },
                .{ .uri = uri_b, .range = Range.init(1, 1, 1, 6), .target_selection_range = Range.init(1, 1, 1, 6) },
            };
            const References = @import("../../browser/peek/referencesController.zig").ReferencesController;
            const source_controller = source_editor.getContribution(References).?;
            source_controller.show(&links, Position.init(1, 1), "References");
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            var f4 = ui.KeyEvent{ .key = .f4 };
            var f4_next = ui.KeyEvent{ .key = .f4 };
            try source_editor.on_did_key_down.fire(&f4_next);
            try std.testing.expectEqual(@as(usize, 2), source_controller.widget.?.position().?.lineNumber);
            try source_editor.on_did_key_down.fire(&f4);
            const target_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < target_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.activeTab()) |tab| {
                    if (std.mem.endsWith(u8, tab.editor.path, "b.ts")) {
                        if (tab.editor.getContribution(References)) |controller| {
                            if (controller.widget != null) break;
                        }
                    }
                }
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expect(source_controller.widget == null);
            const target_tab = wb.activeTab().?;
            try std.testing.expect(std.mem.endsWith(u8, target_tab.editor.path, "b.ts"));
            const target_controller = target_tab.editor.getContribution(References).?;
            try std.testing.expect(target_controller.widget != null);
            try std.testing.expectEqualStrings("b.ts", target_controller.widget.?.peek.title);
            try std.testing.expectEqualStrings("References (3)", target_controller.widget.?.peek.meta);
            try std.testing.expectEqual(@as(usize, 3), target_controller.model.?.references.len);
            try std.testing.expectEqual(@as(usize, 1), target_controller.getFocusedReference().?.range().startLineNumber);
            try std.testing.expectEqual(@as(usize, 1), target_tab.editor.modelCursorPosition().lineNumber);
            try renderFrame(wb, &out.writer);
            try wb.commands.execute("closeReferenceSearch");
            try std.testing.expect(target_controller.widget == null);
            try std.testing.expect(source_controller.widget == null);
        }
    };
}
