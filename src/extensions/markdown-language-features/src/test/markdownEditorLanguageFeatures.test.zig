// Mounted integration coverage for extensions/markdown-language-features/src/test/markdownEditorLanguageFeatures.test.ts.
// Exercises the Markdown language client through a mounted text editor.

const std = @import("std");
const time_compat = @import("../../../../vs/base/common/timeCompat.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../vs/workbench/test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        test "Workbench: markdown workspace symbols provider answers quick access" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(
                allocator,
                io,
                &tmp,
                "guide.md",
                "# Guide\n\n## Needle Section\n",
            );
            defer allocator.free(path);
            const root = std.fs.path.dirname(path).?;

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setWorkspaceFolders(&.{root});
            const search = @import("../../../../vs/workbench/contrib/search/common/search.zig");
            const ref = try workbench.instantiation.getDelayed(search.workspace_symbol_registry_id);
            const registry = try ref.get();
            try std.testing.expectEqual(registry, try workbench.quick_access.search_bindings.symbols.?.get());
            try std.testing.expectEqual(registry, try workbench.extensionHostServices().workspace_symbols.get());
            const before = registry.registrations.items.len;
            try workbench.language_extensions.enable();
            try workbench.language_extensions.enable();
            try std.testing.expectEqual(before + 1, registry.registrations.items.len);

            const providers = try registry.all(allocator);
            defer allocator.free(providers);
            try std.testing.expect(providers.len >= 1);

            const Harness = struct {
                calls: usize = 0,
                value: anyerror![]const @import("../../../../vs/workbench/contrib/search/common/search.zig").IWorkspaceSymbol = &.{},
                fn ready(context: *anyopaque, result: anyerror![]const @import("../../../../vs/workbench/contrib/search/common/search.zig").IWorkspaceSymbol) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.calls += 1;
                    self.value = result;
                }
            };
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            var harness = Harness{};
            const disposable = try providers[0].provide(providers[0].context, arena.allocator(), "Needle", .{ .context = &harness, .complete = Harness.ready });
            defer disposable.dispose();

            const deadline = time_compat.milliTimestamp(io) + 10000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                if (harness.calls > 0) break;
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expectEqual(@as(usize, 1), harness.calls);
            const symbols = try harness.value;
            try std.testing.expect(symbols.len >= 1);
            var found = false;
            for (symbols) |symbol| {
                if (std.mem.indexOf(u8, symbol.name, "Needle") != null) found = true;
            }
            try std.testing.expect(found);
        }

        test "Workbench: markdown find file references command shows workspace references" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const seeded_source = try seedFile(allocator, io, &tmp, "source.md", "[target](./target.md)\n");
            defer allocator.free(seeded_source);
            const seeded_target = try seedFile(allocator, io, &tmp, "target.md", "# Target\n\nbody\n");
            defer allocator.free(seeded_target);
            const source_path = try tmp.dir.realPathFileAlloc(io, "source.md", allocator);
            defer allocator.free(source_path);
            const target_path = try tmp.dir.realPathFileAlloc(io, "target.md", allocator);
            defer allocator.free(target_path);
            const root = std.fs.path.dirname(target_path).?;

            const workbench_window = try TestWindow.init(allocator, io, &.{target_path}, 100, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setWorkspaceFolders(&.{root});
            try workbench.language_extensions.enable();

            const file_references = @import("../languageFeatures/fileReferences.zig");
            try std.testing.expect(workbench.commands.get(file_references.id) != null);
            const registration = workbench.commands.getRegistration(file_references.id).?;
            try std.testing.expectEqualStrings("Find File References", registration.descriptor.title);
            try std.testing.expectEqualStrings("Markdown", registration.descriptor.category.?);
            try std.testing.expect(registration.descriptor.precondition != null);

            try workbench.commands.execute(file_references.id);
            const ReferencesController = @import("../../../../vs/editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController;
            const deadline = time_compat.milliTimestamp(io) + 10000;
            var references_controller: ?*ReferencesController = null;
            while (references_controller == null and time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                if (workbench.activeTab()) |tab| if (tab.editor.getContribution(ReferencesController)) |candidate| {
                    if (candidate.widget != null and candidate.model != null) references_controller = candidate;
                };
                time_compat.sleepMillis(io, 1);
            }
            const references = if (references_controller) |controller| controller.model.? else return error.TestExpectedReferences;
            try std.testing.expectEqual(@as(usize, 1), references.references.len);
            try std.testing.expect(std.mem.endsWith(u8, references.references[0].uri(), "source.md"));
        }
    };
}
