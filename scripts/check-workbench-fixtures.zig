// Run the same architecture checker as CI on small source trees. Imports
// are relative Zig paths, so these tests also exercise the scanner.
const std = @import("std");

const editor = "src/vs/editor/";
const browser = editor ++ "browser/";
const common = editor ++ "common/";
const workbench = "src/vs/workbench/";
const panes = workbench ++ "browser/parts/editor/";
const composition = workbench ++ "workbench.common.main.zig";
const all = editor ++ "editor.all.zig";
const api = workbench ++ "api/common/extensionApi.zig";
const find = editor ++ "contrib/find/browser/findController.zig";
const indentation = editor ++ "contrib/indentation/browser/indentation.zig";
const languages = common ++ "languages.zig";
const model = common ++ "model/textModel.zig";
const history = workbench ++ "services/history/browser/historyService.zig";
const widget = browser ++ "widget/codeEditor/codeEditorWidgetTerminal.zig";

const acyclic = [_][]const u8{
    panes ++ "editorPane.zig",
    panes ++ "editorPaneRegistry.zig",
    panes ++ "editorGroupView.zig",
    panes ++ "editorPart.zig",
    panes ++ "multiEditorTabsControl.zig",
    panes ++ "textEditor.zig",
    history,
    browser ++ "editorBrowser.zig",
    browser ++ "editorExtensions.zig",
    browser ++ "services/codeEditorService.zig",
    widget,
    browser ++ "view.zig",
    browser ++ "viewParts/margin/margin.zig",
    browser ++ "viewParts/contentWidgets/contentWidgets.zig",
    browser ++ "viewParts/editorScrollbar/editorScrollbar.zig",
    browser ++ "viewParts/viewZones/viewZones.zig",
};

const Edge = struct { from: []const u8, to: []const u8 };
const allowed = [_]Edge{
    .{ .from = "src/vs/workbench/electron-browser/terminalWorkbench.zig", .to = workbench ++ "browser/workbench.zig" },
    .{ .from = workbench ++ "test/browser/workbenchTestServices.zig", .to = workbench ++ "browser/workbench.zig" },
    .{ .from = all, .to = find },
    .{ .from = panes ++ "editorStatus.zig", .to = indentation },
    .{ .from = panes ++ "editorStatus.zig", .to = editor ++ "contrib/linesOperations/browser/linesOperations.zig" },
    .{ .from = panes ++ "breadcrumbsControl.zig", .to = editor ++ "contrib/documentSymbols/browser/outlineModel.zig" },
    .{ .from = workbench ++ "api/browser/mainThreadTunnelService.zig", .to = workbench ++ "contrib/remote/browser/tunnelView.zig" },
    .{ .from = "src/extensions/vim/src/vimRuntime.zig", .to = api },
    .{ .from = "src/extensions/helix/src/helixRuntime.zig", .to = api },
    .{ .from = workbench ++ "contrib/bulkEdit/browser/bulkTextEdits.zig", .to = "src/vs/base/common/utf16Position.zig" },
    .{ .from = workbench ++ "common/editor/fileEditorInput.zig", .to = common ++ "services/editorDocument.zig" },
    .{ .from = panes ++ "editorRestoration.zig", .to = workbench ++ "services/history/common/history.zig" },
    .{ .from = history, .to = workbench ++ "services/editor/common/editorService.zig" },
    .{ .from = workbench ++ "common/editor.zig", .to = workbench ++ "services/editor/common/editorService.zig" },
    .{ .from = languages, .to = common ++ "model.zig" },
    .{ .from = model, .to = languages },
    .{ .from = browser ++ "services/codeEditorService.zig", .to = browser ++ "editorBrowser.zig" },
};

const forbidden_sublayers = [_]Edge{
    .{ .from = composition, .to = find },
    .{ .from = workbench ++ "contrib/remote/browser/tunnelView.zig", .to = api },
    .{ .from = workbench ++ "contrib/terminalContrib/suggest/browser/terminalSuggestAddon.zig", .to = workbench ++ "api/common/positionConverter.zig" },
    .{ .from = workbench ++ "common/editor/fileEditorInput.zig", .to = widget },
    .{ .from = workbench ++ "common/editor.zig", .to = panes ++ "editorPane.zig" },
    .{ .from = workbench ++ "common/editor.zig", .to = workbench ++ "contrib/remote/browser/tunnelView.zig" },
    .{ .from = workbench ++ "common/editor.zig", .to = find },
    .{ .from = panes ++ "editorPane.zig", .to = indentation },
    .{ .from = panes ++ "editorStatus.zig", .to = find },
    .{ .from = workbench ++ "browser/themeColors.zig", .to = editor ++ "contrib/rename/browser/renameWidget_css.zig" },
    .{ .from = workbench ++ "browser/workbenchCss.zig", .to = editor ++ "contrib/editorContribCss.zig" },
    .{ .from = workbench ++ "services/search/common/replace.zig", .to = editor ++ "contrib/find/browser/replacePattern.zig" },
};

const forbidden_implementations = [_]Edge{
    .{ .from = history, .to = panes ++ "editorGroupView.zig" },
    .{ .from = panes ++ "editorRestoration.zig", .to = history },
    .{ .from = panes ++ "editorPane.zig", .to = history },
    .{ .from = languages, .to = model },
    .{ .from = common ++ "languages/languageConfigurationRegistry.zig", .to = model },
    .{ .from = common ++ "services/languageService.zig", .to = model },
    .{ .from = common ++ "tokens/lineTokens.zig", .to = model },
    .{ .from = browser ++ "editorBrowser.zig", .to = browser ++ "widget/diffEditor/diffEditorViewModel.zig" },
    .{ .from = browser ++ "editorBrowser.zig", .to = widget },
    .{ .from = browser ++ "editorExtensions.zig", .to = widget },
    .{ .from = browser ++ "services/codeEditorService.zig", .to = widget },
    .{ .from = browser ++ "view.zig", .to = widget },
    .{ .from = browser ++ "viewParts/contentWidgets/contentWidgets.zig", .to = widget },
};

const Fixture = struct {
    b: *std.Build,
    files: std.StringArrayHashMapUnmanaged(std.ArrayList(u8)) = .empty,

    fn file(self: *Fixture, path: []const u8) *std.ArrayList(u8) {
        const entry = self.files.getOrPut(self.b.allocator, path) catch @panic("OOM");
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        return entry.value_ptr;
    }

    fn addImport(self: *Fixture, edge: Edge, inline_test: bool) void {
        _ = self.file(edge.to);
        const relative = std.fs.path.relativeAllocPosix(self.b.allocator, "/", std.fs.path.dirnamePosix(edge.from).?, edge.to) catch @panic("OOM");
        const line = if (inline_test) self.b.fmt("test {{ _ = @import(\"{s}\"); }}\n", .{relative}) else self.b.fmt("comptime {{ _ = @import(\"{s}\"); }}\n", .{relative});
        self.file(edge.from).appendSlice(self.b.allocator, line) catch @panic("OOM");
    }
};

pub fn addTests(b: *std.Build, step: *std.Build.Step, checker: *std.Build.Step.Compile) void {
    const Scenario = enum {
        allowed_imports,
        missing_composition,
        forbidden_imports,
        dependency_cycles,
        allowed_window_snapshot,
        forbidden_framebuffer,
        production_tui_dependency,
        production_tui_test_only,
    };
    inline for (std.meta.tags(Scenario)) |scenario| {
        var fixture: Fixture = .{ .b = b };
        for (acyclic) |path| _ = fixture.file(path);
        _ = fixture.file("src/main.zig");
        for (allowed) |edge| fixture.addImport(edge, false);
        fixture.addImport(.{ .from = panes ++ "editorPane.zig", .to = find }, true);
        fixture.addImport(.{ .from = workbench ++ "test/browser/probe.zig", .to = all }, false);

        const run = b.addRunArtifact(checker);
        run.step.name = b.fmt("check-workbench fixture: {s}", .{@tagName(scenario)});
        switch (scenario) {
            .allowed_imports => {
                fixture.addImport(.{ .from = composition, .to = all }, false);
                fixture.addImport(.{ .from = composition, .to = all }, false);
                run.expectExitCode(0);
                run.expectStdErrMatch("editor.all 1, browser -> editor/contrib 3");
            },
            .missing_composition => {
                run.expectStdErrMatch("expected one workbench import of editor.all, found 0");
                run.expectExitCode(1);
            },
            .forbidden_imports => {
                // Same count as the valid tree, but the sole importer is wrong.
                const impostor = workbench ++ "workbench.desktop.main.zig";
                fixture.addImport(.{ .from = impostor, .to = all }, false);
                run.expectStdErrMatch("editor composition import outside workbench.common.main: " ++ impostor ++ " -> " ++ all);
                for (forbidden_sublayers) |edge| {
                    fixture.addImport(edge, false);
                    run.expectStdErrMatch(b.fmt("{s} -> {s}", .{ edge.from, edge.to }));
                }
                for (forbidden_implementations) |edge| {
                    fixture.addImport(edge, false);
                    run.expectStdErrMatch(b.fmt("concrete implementation import: {s} -> {s}", .{ edge.from, edge.to }));
                }
                fixture.addImport(.{ .from = "src/vs/workbench/browser/workbench.zig", .to = workbench ++ "contrib/markers/browser/markers.zig" }, false);
                run.expectStdErrMatch("feature import in portable Workbench: " ++ workbench ++ "contrib/markers/browser/markers.zig");
                run.expectExitCode(1);
            },
            .dependency_cycles => {
                fixture.addImport(.{ .from = composition, .to = all }, false);
                // Each protected owner gains a return path through another file.
                for (acyclic) |owner| {
                    const bridge = b.fmt("{s}.bridge.zig", .{owner});
                    fixture.addImport(.{ .from = owner, .to = bridge }, false);
                    fixture.addImport(.{ .from = bridge, .to = owner }, false);
                    run.expectStdErrMatch(b.fmt("dependency cycle containing {s}: {s}", .{ owner, bridge }));
                }
                const bridge = common ++ "providerBridge.zig";
                fixture.addImport(.{ .from = languages, .to = bridge }, false);
                fixture.addImport(.{ .from = bridge, .to = model }, false);
                run.expectStdErrMatch("language providers and the concrete TextModel form a dependency cycle");
                run.expectExitCode(1);
            },
            .allowed_window_snapshot => {
                fixture.addImport(.{ .from = composition, .to = all }, false);
                fixture.file("src/vs/base/test/browser/window_snapshot.zig").appendSlice(b.allocator,
                    \\const ui = @import("ui");
                    \\test "owning window snapshot" {
                    \\    var window: ui.Window = undefined;
                    \\    try window.paintFrame();
                    \\    const snapshot = window.grid();
                    \\    _ = snapshot;
                    \\}
                    \\
                ) catch @panic("OOM");
                run.expectExitCode(0);
            },
            .forbidden_framebuffer => {
                fixture.addImport(.{ .from = composition, .to = all }, false);
                fixture.file("src/vs/base/browser/ui/forbidden_framebuffer.zig").appendSlice(b.allocator,
                    \\const ui = @import("ui");
                    \\const FrameAlias = ui.Frame;
                    \\const GridAlias = ui.CellGrid;
                    \\pub fn render(window: *ui.Window, node: anytype) void {
                    \\    const frame = window.frame();
                    \\    _ = frame.next;
                    \\    var grid: GridAlias = undefined;
                    \\    window.paintInto(&grid);
                    \\    window.paintElementInto(node, &grid);
                    \\    window.paintFrame() catch {};
                    \\    _ = FrameAlias;
                    \\}
                    \\
                ) catch @panic("OOM");
                run.expectStdErrMatch("framebuffer type CellGrid");
                run.expectStdErrMatch("framebuffer type Frame");
                run.expectStdErrMatch("mutable frame access");
                run.expectStdErrMatch("explicit framebuffer paint target");
                run.expectStdErrMatch("view calls paintFrame");
                run.expectExitCode(1);
            },
            .production_tui_dependency => {
                fixture.addImport(.{ .from = composition, .to = all }, false);
                fixture.addImport(.{ .from = "src/main.zig", .to = "src/helper.zig" }, false);
                fixture.addImport(.{ .from = "src/helper.zig", .to = "src/tui/shell.zig" }, false);
                run.expectStdErrMatch("production dependency on src/tui: src/tui/shell.zig");
                run.expectExitCode(1);
            },
            .production_tui_test_only => {
                fixture.addImport(.{ .from = composition, .to = all }, false);
                fixture.addImport(.{ .from = "src/main.zig", .to = "src/helper.zig" }, false);
                fixture.addImport(.{ .from = "src/helper.zig", .to = "src/tui/tool.zig" }, true);
                run.expectExitCode(0);
            },
        }
        const tree = b.addWriteFiles();
        for (fixture.files.keys(), fixture.files.values()) |path, source| _ = tree.add(path, source.items);
        run.setCwd(tree.getDirectory());
        step.dependOn(&run.step);
    }
}
