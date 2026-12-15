// Terminal input identity regression for
// `src/vs/workbench/contrib/extensions/test/browser/extensionEditor.test.ts`.
const std = @import("std");
const Input = @import("../../common/extensionsInput.zig").ExtensionsInput;
const IExtension = @import("../../common/extensions.zig").IExtension;

test "ExtensionsInput: owns gallery identity across result replacement" {
    const allocator = std.testing.allocator;
    const first_id = try allocator.dupe(u8, "Pub.Example");
    const extension: IExtension = .{ .identifier = first_id, .name = "example", .display_name = "Example", .description = "Description", .version = "1.0.0", .publisher = "Pub", .categories = &.{}, .location = "", .is_builtin = false, .state = .Uninstalled, .readme_url = "https://example.test/readme" };
    const first = try Input.init(allocator, &extension);
    allocator.free(first_id);
    defer first.deinit();
    var other = extension;
    other.identifier = "pub.example";
    const second = try Input.init(allocator, &other);
    defer second.deinit();
    try std.testing.expect(first.base.matches(.{ .input = &second.base }));
    try std.testing.expectEqualStrings("Extension: Example", first.base.getName());
    try std.testing.expectEqualStrings("extension:/pub.example/extension", first.resource);
    try std.testing.expectEqualStrings("https://example.test/readme", first.snapshot.readme_url.?);
}

test "ExtensionEditor: additional details include installation, category and resources" {
    const allocator = std.testing.allocator;
    const editor = @import("../../browser/extensionEditor.zig");
    var manifest = try std.json.parseFromSlice(std.json.Value, allocator, "{\"repository\":{\"url\":\"https://example.test/repo\"},\"bugs\":{\"url\":\"https://example.test/issues\"}}", .{});
    defer manifest.deinit();
    const extension: IExtension = .{ .identifier = "pub.example", .name = "example", .display_name = "Example", .description = "", .version = "1.2.3", .publisher = "Pub", .categories = &.{"Programming Languages"}, .location = "/extensions/pub.example", .is_builtin = false, .installed_timestamp = 951782400000, .source = "vsix" };
    const output = try editor.renderAdditionalDetails(allocator, extension, null, manifest.value, "https://open-vsx.org/vscode/gallery");
    defer allocator.free(output);
    for ([_][]const u8{ "Installation", "pub.example", "1.2.3", "2000-02-29", "VSIX", "Programming Languages", "https://example.test/repo", "https://example.test/issues", "https://open-vsx.org/extension/pub/example" }) |value| try std.testing.expect(std.mem.indexOf(u8, output, value) != null);
}

test "ExtensionEditor: registered feature renderers preserve command and language table data" {
    const allocator = std.testing.allocator;
    const features = @import("../../../../services/extensionManagement/common/extensionFeatures.zig");
    const tab_mod = @import("../../browser/extensionFeaturesTab.zig");
    var registry = features.ExtensionFeaturesRegistry.init(allocator);
    defer registry.deinit();
    try @import("../../../../workbench.common.main.zig").registerExtensionFeatures(&registry);
    var manifest = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"contributes":{"commands":[{"command":"pub.run","title":"Run Example"}],"keybindings":[{"command":"pub.run","key":"ctrl+r"}],"menus":{"editor/context":[{"command":"pub.run"}]},"languages":[{"id":"example","aliases":["Example"],"extensions":[".ex"]}],"grammars":[{"language":"example","scopeName":"source.example"}],"snippets":[{"language":"example","path":"snippets.json"}],"configuration":{"properties":{"pub.enabled":{"type":"boolean","default":true,"description":"Enable it"}}}}}
    , .{});
    defer manifest.deinit();
    var tab = tab_mod.ExtensionFeaturesTab.init(allocator, &registry);
    defer tab.deinit();
    try tab.setManifest(manifest.value);
    try std.testing.expectEqual(@as(usize, 3), tab.available.len);
    try std.testing.expectEqualStrings("Commands", tab.available[0].label);
    const commands = try tab.renderSelected(manifest.value);
    defer allocator.free(commands);
    for ([_][]const u8{ "pub.run", "Run Example", "ctrl+r", "editor/context", "commandPalette" }) |value| try std.testing.expect(std.mem.indexOf(u8, commands, value) != null);
    try std.testing.expect(tab.select(1));
    const languages = try tab.renderSelected(manifest.value);
    defer allocator.free(languages);
    for ([_][]const u8{ "Programming Languages", "example", ".ex", "Grammar", "Snippets", "✓" }) |value| try std.testing.expect(std.mem.indexOf(u8, languages, value) != null);
    try tab.setManifest(manifest.value);
    try std.testing.expectEqualStrings("languages", tab.available[tab.selected].id);
    try std.testing.expect(tab.select(2));
    const settings = try tab.renderSelected(manifest.value);
    defer allocator.free(settings);
    for ([_][]const u8{ "pub.enabled", "Enable it", "true" }) |value| try std.testing.expect(std.mem.indexOf(u8, settings, value) != null);
}

test "ExtensionEditor: runtime feature reports activation and replaces status" {
    const allocator = std.testing.allocator;
    const features = @import("../../../../services/extensionManagement/common/extensionFeatures.zig");
    var registry = features.ExtensionFeaturesRegistry.init(allocator);
    defer registry.deinit();
    var tab = @import("../../browser/extensionFeaturesTab.zig").ExtensionFeaturesTab.init(allocator, &registry);
    defer tab.deinit();
    try tab.setManifestWithRuntime(.null, true);
    try std.testing.expectEqualStrings("runtimeStatus", tab.available[0].id);
    const pending = try tab.renderSelectedWithRuntime(.null, .{});
    defer allocator.free(pending);
    try std.testing.expect(std.mem.indexOf(u8, pending, "Not yet activated") != null);
    const active = try tab.renderSelectedWithRuntime(.null, .{ .activation_started = true, .activation_times = .{ .code_loading_time = 1, .activate_call_time = 2, .activate_resolved_time = 3, .startup = false, .activation_event = "onCommand:example.run" } });
    defer allocator.free(active);
    try std.testing.expect(std.mem.indexOf(u8, active, "onCommand:example.run") != null);
    try std.testing.expect(std.mem.indexOf(u8, active, "2.0ms") != null);
    try tab.setManifestWithRuntime(.null, false);
    try std.testing.expectEqual(@as(usize, 0), tab.available.len);
}

test "ExtensionEditor: contribution tables preserve upstream columns and grouped view locations" {
    const allocator = std.testing.allocator;
    const features = @import("../../../../services/extensionManagement/common/extensionFeatures.zig");
    var registry = features.ExtensionFeaturesRegistry.init(allocator);
    defer registry.deinit();
    try @import("../../../../workbench.common.main.zig").registerExtensionFeatures(&registry);
    var manifest = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"activationEvents":["onCommand:pub.run"],"originalEnabledApiProposals":["oldProposal"],"enabledApiProposals":["newProposal"],"contributes":{"jsonValidation":[{"fileMatch":["a.json","b.json"],"url":"./schema.json"}],"debuggers":[{"label":"Example Debugger","type":"example"}],"colors":[{"id":"example.fg","description":"Example foreground","defaults":{"dark":"#abc","light":"editor.foreground","highContrast":"#fff"}}],"customEditors":[{"viewType":"example.editor","priority":{"textEditor":"default","diffEditor":"option"},"selector":[{"filenamePattern":"*.example"}]}],"viewsContainers":{"activitybar":[{"id":"example.container","title":"Example"}]},"views":{"example.container":[{"id":"example.view","name":"Example View"}]},"localizations":[{"languageId":"fr","languageName":"French","localizedLanguageName":"Français"}],"authentication":[{"label":"Example Login","id":"example","authorizationServerGlobs":["https://example.test/*"]}],"notebooks":[{"type":"example-notebook","displayName":"Example Notebook"}],"notebookRenderer":[{"displayName":"Example Renderer","mimeTypes":["application/example","text/plain"]}]}}
    , .{});
    defer manifest.deinit();
    const cases = [_]struct { id: []const u8, matches: []const []const u8 }{
        .{ .id = "jsonValidation", .matches = &.{ "File Match", "a.json, b.json", "./schema.json" } },
        .{ .id = "debuggers", .matches = &.{ "Name", "Type", "Example Debugger", "example" } },
        .{ .id = "colors", .matches = &.{ "High Contrast Default", "example.fg", "#abc", "editor.foreground", "#fff" } },
        .{ .id = "customEditors", .matches = &.{ "View Type", "example.editor", "textEditor: default, diffEditor: option", "*.example" } },
        .{ .id = "viewsContainers", .matches = &.{ "Where", "example.container", "activitybar" } },
        .{ .id = "views", .matches = &.{ "Example View", "example.view", "example.container" } },
        .{ .id = "localizations", .matches = &.{ "Language Name (Localized)", "French", "Français" } },
        .{ .id = "authentication", .matches = &.{ "MCP Authorization Servers", "Example Login", "https://example.test/*" } },
        .{ .id = "notebooks", .matches = &.{ "example-notebook", "Example Notebook" } },
        .{ .id = "notebookRenderer", .matches = &.{ "Mimetypes", "application/example,text/plain", "Example Renderer" } },
        .{ .id = "activationEvents", .matches = &.{"onCommand:pub.run"} },
        .{ .id = "enabledApiProposals", .matches = &.{"oldProposal"} },
    };
    for (cases) |item| {
        const descriptor = registry.getExtensionFeature(item.id) orelse return error.FeatureNotRegistered;
        try std.testing.expect(descriptor.should_render(manifest.value));
        const rendered = try descriptor.render(allocator, manifest.value);
        defer allocator.free(rendered);
        for (item.matches) |part| try std.testing.expect(std.mem.indexOf(u8, rendered, part) != null);
        if (std.mem.eql(u8, item.id, "enabledApiProposals")) try std.testing.expect(std.mem.indexOf(u8, rendered, "newProposal") == null);
    }
}

test "ExtensionEditor: markdown body is DOM with rules and pointer hits" {
    const allocator = std.testing.allocator;
    const ui = @import("ui");
    const editor = @import("../../browser/extensionEditor.zig");
    const markdown = @import("../../../../../editor/common/markdown/markdownTerminalRenderer.zig");
    var content = try markdown.parseDocument(allocator, std.testing.io, "# Heading\n\n---\n\nBody text", .{});
    defer content.deinit();
    var layout = try @import("../../../../../../extensions/markdown-language-features/src/preview/documentRenderer.zig").build(allocator, &content, 24, .{});
    defer layout.deinit();

    var surface = try ui.Window.init(allocator, .{ .cols = 24, .rows = 10 });
    defer surface.deinit();
    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 24 },
        .height = .{ .cells = 10 },
        .background = ui.Color{ .r = 30, .g = 30, .b = 33 },
    });
    doc.setRoot(root);
    try editor.renderDocumentDom(doc, root, &layout, 0, 10, 0, 1, 24, .{ .r = 210, .g = 210, .b = 210 }, .{ .r = 150, .g = 150, .b = 150 });
    try surface.paintFrame();

    var heading: ?*ui.Node = null;
    var rule: ?*ui.Node = null;
    var rule_row: usize = 0;
    for (layout.rows, 0..) |row, index| {
        if (!row.rule) continue;
        rule_row = index;
        break;
    }
    var child = root.firstChild();
    while (child) |node| : (child = node.nextSibling()) {
        if (node.isTag(.hr) and rule == null) rule = node;
        const text = node.firstChild() orelse continue;
        const value = switch (text.kind()) {
            .text => text.textData(),
            else => continue,
        };
        if (std.mem.indexOf(u8, value, "Heading") != null) heading = node;
        try std.testing.expectEqual(ui.Position.absolute, node.style().position.?);
        try std.testing.expectEqual(ui.WhiteSpace.pre, node.style().white_space.?);
        try std.testing.expectEqual(ui.Overflow.hidden, node.style().overflow.?);
    }
    try std.testing.expect(heading != null and heading.?.isTag(.h1));
    try std.testing.expect(rule != null and rule.?.firstChild() == null);
    try std.testing.expect(heading.?.firstChild().?.paintStyle().?.bold orelse false);
    try std.testing.expectEqualStrings("Heading", heading.?.firstChild().?.textData());

    // The composited frame carries the same text and the horizontal rule.
    const heading_row = try surface.grid().rowText(allocator, 1);
    defer allocator.free(heading_row);
    try std.testing.expect(std.mem.indexOf(u8, heading_row, "Heading") != null);
    const rule_text = try surface.grid().rowText(allocator, 1 + rule_row);
    defer allocator.free(rule_text);
    try std.testing.expect(std.mem.indexOf(u8, rule_text, "─") != null);

    // Hit testing resolves the span at its row.
    try std.testing.expectEqual(heading.?, (try surface.elementFromPoint(1, 1)).?);
    try std.testing.expectEqual(rule.?, (try surface.elementFromPoint(1, 1 + rule_row)).?);
}

test "ExtensionEditor: mounted pane renders, scrolls, switches tabs and detaches through the owning window" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const ui = @import("ui");
    const service_mod = @import("../../browser/extensionsWorkbenchService.zig");
    const enablement_mod = @import("../../../../services/extensionManagement/browser/extensionEnablementService.zig");
    const extensions_input = @import("../../common/extensionsInput.zig");
    const ExtensionEditor = @import("../../browser/extensionEditor.zig").ExtensionEditor;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "system");
    try tmp.dir.createDirPath(io, "user/pub.sample-1.0.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.sample-1.0.0/package.json", .data =
        \\{"name":"sample","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"Sample Extension","description":"A sample extension."}
    });
    var readme: std.Io.Writer.Allocating = .init(allocator);
    defer readme.deinit();
    try readme.writer.writeAll("# Extension Guide\n\n");
    for (0..30) |index| try readme.writer.print("Paragraph {d} text.\n\n", .{index});
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.sample-1.0.0/README.md", .data = readme.written() });

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];
    const system_dir = try std.fs.path.join(allocator, &.{ root, "system" });
    defer allocator.free(system_dir);
    const user_dir = try std.fs.path.join(allocator, &.{ root, "user" });
    defer allocator.free(user_dir);

    var enablement = try enablement_mod.ExtensionEnablementService.init(allocator, null);
    defer enablement.deinit();
    var service = try service_mod.ExtensionsWorkbenchService.init(allocator, io, .{
        .system_location = system_dir,
        .user_location = user_dir,
        .enablement = enablement,
    });
    defer service.deinit();
    const extension = service.findLocal("pub.sample") orelse return error.MissingExtensionFixture;
    const input = try extensions_input.ExtensionsInput.init(allocator, extension);
    defer input.deinit();

    const pane = try ExtensionEditor.init(allocator, io, service, input, null, null);
    var disposed = false;
    defer if (!disposed) pane.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 70, .rows = 20 });
    defer window.deinit();
    const document_root = try window.document().createElement(.div);
    window.document().setRoot(document_root);
    try pane.mount(document_root);
    try pane.paint(0, 0, 70, 20);
    try window.paintFrame();

    const title = try window.grid().rowText(allocator, 0);
    defer allocator.free(title);
    try std.testing.expect(std.mem.indexOf(u8, title, "Sample Extension") != null);
    const tabs = try window.grid().rowText(allocator, 5);
    defer allocator.free(tabs);
    try std.testing.expect(std.mem.indexOf(u8, tabs, "Details") != null);
    try std.testing.expect(std.mem.indexOf(u8, tabs, "Features") != null);

    // The README rows are visible below the header and scroll without losing
    // the document; every repaint reads the freshly presented window grid.
    const first_row = try window.grid().rowText(allocator, 7);
    defer allocator.free(first_row);
    try std.testing.expect(std.mem.indexOf(u8, first_row, "Extension Guide") != null);
    try std.testing.expect(try pane.handleKey(&.{ .key = .page_down }));
    try std.testing.expect(pane.scroll > 0);
    try pane.paint(0, 0, 70, 20);
    try window.paintFrame();
    const scrolled_row = try window.grid().rowText(allocator, 7);
    defer allocator.free(scrolled_row);
    try std.testing.expect(!std.mem.eql(u8, first_row, scrolled_row));

    // Tab switching replaces the subview content while keeping the same DOM
    // surface, and returning to Details restores the README row projection.
    try pane.selectTab(.features);
    try std.testing.expect(pane.active_tab == .features);
    try pane.paint(0, 0, 70, 20);
    try window.paintFrame();
    _ = window.grid();
    try pane.selectTab(.readme);
    try pane.paint(0, 0, 70, 20);
    try window.paintFrame();
    const restored = try window.grid().rowText(allocator, 7);
    defer allocator.free(restored);
    try std.testing.expect(std.mem.indexOf(u8, restored, "Extension Guide") != null);

    pane.deinit();
    disposed = true;
    try window.paintFrame();
    for (0..20) |row| {
        const text = try window.grid().rowText(allocator, row);
        defer allocator.free(text);
        try std.testing.expectEqual(@as(usize, 0), std.mem.trim(u8, text, " ").len);
    }
}
