// Terminal input identity regression for
// `src/vs/workbench/contrib/extensions/test/browser/extensionEditor.test.ts`.
const std = @import("std");
const Input = @import("../../common/extensionsInput.zig").ExtensionsInput;
const IExtension = @import("../../common/extensions.zig").IExtension;

fn collectActionButtons(node: *ui.Node, in_toolbar: bool, out: []*ui.Node, count: *usize) void {
    var toolbar = in_toolbar;
    if (node.isElement() and node.tag() == .ul) {
        if (node.getAttribute("role")) |role| {
            if (std.mem.eql(u8, role, "toolbar")) toolbar = true;
        }
    }
    if (toolbar and node.isElement() and node.tag() == .button and count.* < out.len) {
        out[count.*] = node;
        count.* += 1;
    }
    var child = node.firstChild();
    while (child) |next| : (child = next.nextSibling()) collectActionButtons(next, toolbar, out, count);
}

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
    const output = try editor.renderAdditionalDetails(allocator, &extension, null, manifest.value, "https://open-vsx.org/vscode/gallery");
    defer allocator.free(output);
    for ([_][]const u8{ "Installation", "pub.example", "1.2.3", "2000-02-29", "VSIX", "Programming Languages", "https://example.test/repo", "https://example.test/issues", "https://open-vsx.org/extension/pub/example" }) |value| try std.testing.expect(std.mem.indexOf(u8, output, value) != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "### Marketplace") == null);

    var gallery = extension;
    gallery.location = "";
    gallery.categories = &.{"Linters"};
    gallery.license_url = "https://example.test/license";
    const current = try editor.renderAdditionalDetails(allocator, &extension, &gallery, .null, null);
    defer allocator.free(current);
    try std.testing.expect(std.mem.indexOf(u8, current, "Programming Languages") != null);
    try std.testing.expect(std.mem.indexOf(u8, current, "Linters") == null);
    try std.testing.expect(std.mem.indexOf(u8, current, "[License](<https://example.test/license>)") != null);
    gallery.version = "2.0.0";
    const outdated = try editor.renderAdditionalDetails(allocator, &extension, &gallery, .null, null);
    defer allocator.free(outdated);
    try std.testing.expect(std.mem.indexOf(u8, outdated, "Linters") != null);
    try std.testing.expect(std.mem.indexOf(u8, outdated, "1.2.3") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, outdated, "Identifier"));
}

test "ExtensionEditor: gallery details use manifest categories before installation" {
    const allocator = std.testing.allocator;
    const editor = @import("../../browser/extensionEditor.zig");
    var manifest = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"categories":["Programming Languages","Linters"]}
    , .{});
    defer manifest.deinit();
    const extension: IExtension = .{ .identifier = "pub.example", .name = "example", .display_name = "Example", .description = "", .version = "1.2.3", .publisher = "Pub", .categories = &.{}, .location = "", .is_builtin = false, .state = .Uninstalled };
    const output = try editor.renderAdditionalDetails(allocator, null, &extension, manifest.value, "https://open-vsx.org/vscode/gallery");
    defer allocator.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "Installation") == null);
    for ([_][]const u8{ "### Marketplace", "pub.example", "1.2.3", "### Categories", "minecode-extension-category:Programming Languages", "minecode-extension-category:Linters", "### Resources" }) |value| try std.testing.expect(std.mem.indexOf(u8, output, value) != null);
    const minimal = try editor.renderAdditionalDetails(allocator, null, &extension, .null, null);
    defer allocator.free(minimal);
    try std.testing.expect(std.mem.indexOf(u8, minimal, "### Categories") == null);
    try std.testing.expect(std.mem.indexOf(u8, minimal, "### Resources") == null);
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

test "ExtensionEditor: README code block padding and copy button align with the list body" {
    const t = std.testing;
    const ExtensionEditor = @import("../../browser/extensionEditor.zig").ExtensionEditor;
    var enablement = try extensions_enablement.ExtensionEnablementService.init(t.allocator, null);
    defer enablement.deinit();
    var service = try extensions_service_mod.ExtensionsWorkbenchService.init(t.allocator, t.io, .{ .enablement = enablement });
    defer service.deinit();
    const input = try Input.init(t.allocator, &.{ .identifier = "pub.sample", .name = "sample", .display_name = "Sample", .description = "", .version = "1.0.0", .publisher = "pub", .categories = &.{}, .location = "", .is_builtin = false, .state = .Uninstalled });
    defer input.deinit();
    var window = try ui.Window.init(t.allocator, .{ .cols = 48, .rows = 22 });
    defer window.deinit();
    var clipboard = @import("../../../../../platform/clipboard/browser/clipboardService.zig").ClipboardService.init(t.allocator);
    defer clipboard.deinit();
    const root = try window.document().createElement(.div);
    window.document().setRoot(root);
    const pane = try ExtensionEditor.init(t.allocator, t.io, service, input, null, null);
    defer pane.deinit();
    pane.clipboard = clipboard.interface();
    pane.readme =
        \\- **Build from source**
        \\
        \\  ```sh
        \\  git clone https://example.org/free-vscode-extension.git
        \\
        \\  npm install
        \\  ```
        \\
        \\Install the extension
        \\
        \\```
        \\run
        \\```
    ;
    try pane.createEditor(root);
    try pane.layout(48, 22);
    try window.paintFrame();

    const grid = window.grid();
    const blocks = pane.content_layout.?.code_blocks;
    try t.expectEqual(2, blocks.len);
    try t.expectEqualStrings("git clone https://example.org/free-vscode-extension.git\n\nnpm install", blocks[0].text);
    try t.expect(blocks[0].content_end_row - blocks[0].content_start_row > 3);
    // Align the block with the first character of its enclosing paragraph.
    const label = grid.cluster[grid.index(0, pane.content_top)..][0..grid.cols];
    const list_left = std.mem.indexOfScalar(u32, label, 'B') orelse return error.MissingListLabel;
    const page = grid.bg[grid.index(0, pane.content_top)];
    const code = grid.bg[grid.index(list_left + 1, pane.content_top + blocks[0].content_start_row)];
    try t.expect(page != code);
    for (blocks, [_]usize{ list_left, 1 }, "gr") |block, left, first| {
        const y = pane.content_top + block.content_start_row;
        try t.expectEqual(@as(u32, first), grid.cluster[grid.index(left + 1, y)]);
        for (block.start_row..block.end_row) |row| {
            const line = pane.content_top + row;
            try t.expectEqual(page, grid.bg[grid.index(left - 1, line)]);
            for (left..grid.cols - 1) |x| try t.expectEqual(code, grid.bg[grid.index(x, line)]);
        }
    }

    // Hover the actual code text. Only that block's top-right button appears.
    const buttons = try window.document().findAllByAttribute(t.allocator, "data-code-block-copy", "true");
    defer t.allocator.free(buttons);
    try t.expectEqual(blocks.len, buttons.len);
    const pre = buttons[0].parent.?;
    try t.expect(pre.isTag(.pre));
    try t.expect(pre.parent.?.isTag(.li));
    const code_node = pre.firstChild().?;
    try t.expect(code_node.isTag(.code));
    try t.expectEqual(buttons[0], code_node.nextSibling().?);
    try t.expectEqual(grid.cols - 4, buttons[0].boundingRect().x.snap());
    const copy_y = pane.content_top + blocks[0].start_row;
    try t.expect(std.mem.indexOfScalar(u32, grid.cluster, '⧉') == null);
    var pointer = ui.MouseEvent{ .kind = .move, .x = list_left + 1, .y = copy_y + 1 };
    _ = try window.dispatchMouseAt(&pointer);
    try window.paintFrame();
    const hovered = window.grid();
    try t.expectEqual(@as(usize, 1), std.mem.countScalar(u32, hovered.cluster, '⧉'));
    try t.expect(code_node.contains(try window.elementFromPoint(pointer.x, pointer.y)));
    const copy_cell = std.mem.indexOfScalar(u32, hovered.cluster, '⧉').?;
    const copy_x = copy_cell % hovered.cols;
    try t.expectEqual(copy_y, copy_cell / hovered.cols);
    try t.expect(copy_x >= grid.cols - 4 and copy_x < grid.cols - 2);
    pointer = .{ .kind = .move, .x = copy_x, .y = copy_y };
    _ = try window.dispatchMouseAt(&pointer);
    pointer = .{ .kind = .down, .button = .left, .x = copy_x, .y = copy_y };
    _ = try window.dispatchMouseAt(&pointer);
    try window.paintFrame();
    pointer = .{ .kind = .up, .button = .left, .x = copy_x, .y = copy_y };
    _ = try window.dispatchMouseAt(&pointer);
    try t.expectEqualStrings(blocks[0].text, clipboard.text orelse return error.MissingCodeCopy);
    try t.expect(!pane.selection.selection.dragging);

    // Activation targets the owning block, even after clipping the rows.
    var enter = ui.KeyEvent{ .key = .enter };
    try t.expect(!buttons[1].dispatchEvent(&enter));
    try t.expectEqualStrings("run", clipboard.text.?);
    const first_row = blocks[0].content_start_row;
    try pane.layout(48, pane.content_top + first_row + 1);
    try window.paintFrame();
    try t.expect(pane.viewport < blocks[0].content_end_row);
    const clipped = window.document().findByAttribute("data-code-block", "0") orelse return error.MissingCopyButton;
    var space = ui.KeyEvent{ .key = .{ .char = ' ' } };
    try t.expect(!clipped.dispatchEvent(&space));
    try t.expectEqualStrings(blocks[0].text, clipboard.text.?);

    // Remount with the top padding offscreen and select the first command.
    try pane.layout(48, 12);
    for (0..first_row) |_| try t.expect(try pane.handleKey(&.{ .key = .down }));
    try window.paintFrame();
    pointer = .{ .kind = .move, .x = list_left + 1, .y = pane.content_top };
    _ = try window.dispatchMouseAt(&pointer);
    try window.paintFrame();
    try t.expectEqual(first_row, pane.scroll);
    const visible = window.grid();
    try t.expect(std.mem.indexOfScalar(u32, visible.cluster, '⧉') == null);
    try t.expectEqual(page, visible.bg[visible.index(list_left - 1, pane.content_top)]);
    try t.expectEqual(code, visible.bg[visible.index(list_left, pane.content_top)]);
    var drag = ui.MouseEvent{ .kind = .down, .button = .left, .x = list_left + 1, .y = pane.content_top };
    _ = try window.dispatchMouseAt(&drag);
    drag.kind = .up;
    drag.x += 3;
    _ = try window.dispatchMouseAt(&drag);
    const copied = try pane.selection.copyText(pane.content_layout.?.rowSource(), t.allocator);
    defer t.allocator.free(copied);
    try t.expectEqualStrings("git", copied);
}

test "ExtensionEditor: mounted pane renders, scrolls, switches tabs and detaches through the owning window" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const service_mod = @import("../../browser/extensionsWorkbenchService.zig");
    const enablement_mod = @import("../../../../services/extensionManagement/browser/extensionEnablementService.zig");
    const extensions_input = @import("../../common/extensionsInput.zig");
    const ExtensionEditor = @import("../../browser/extensionEditor.zig").ExtensionEditor;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "system");
    try tmp.dir.createDirPath(io, "user/pub.sample-1.0.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.sample-1.0.0/package.json", .data =
        \\{"name":"sample","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"Sample Extension","description":"A sample extension.","icon":"assets/test icon.png"}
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
        .gallery_url = "https://open-vsx.org/vscode/gallery",
    });
    defer service.deinit();
    const extension = service.findLocal("pub.sample") orelse return error.MissingExtensionFixture;
    const input = try extensions_input.ExtensionsInput.init(allocator, extension);
    defer input.deinit();

    var runtime = ui.image.Runtime.init(allocator);
    defer runtime.deinit();
    var window = try ui.Window.init(allocator, .{ .cols = 70, .rows = 20 });
    defer window.deinit();
    const pane = try ExtensionEditor.init(allocator, io, service, input, null, &runtime);
    var disposed = false;
    defer if (!disposed) pane.deinit();
    const document_root = try window.document().createElement(.div);
    window.document().setRoot(document_root);
    try pane.createEditor(document_root);
    pane.extension.?.install_count = 113570;
    pane.extension.?.rating = 4.9;
    pane.extension.?.rating_count = 14;
    try pane.layout(70, 20);
    try window.paintFrame();

    const title = try window.grid().rowText(allocator, 0);
    defer allocator.free(title);
    try std.testing.expectEqualStrings("  X  Sample Extension  v1.0.0", std.mem.trimEnd(u8, title, " "));
    const subtitle = try window.grid().rowText(allocator, 1);
    defer allocator.free(subtitle);
    try std.testing.expectEqualStrings("pub │ Installed │ ↓ 113,570 │ ★★★★★ (14)", std.mem.trim(u8, subtitle, " "));
    const tabs = try window.grid().rowText(allocator, 5);
    defer allocator.free(tabs);
    try std.testing.expect(std.mem.indexOf(u8, tabs, "DETAILS") != null);
    try std.testing.expect(std.mem.indexOf(u8, tabs, "FEATURES") != null);
    const css = @import("../../browser/media/extensionEditor_css.zig");
    try std.testing.expect(window.document().classStyle(@backingInt(css.Class.name)).?.bold.?);
    try std.testing.expect(pane.template.?.name.line.hasClass(css.Class.name));
    const navbar = &pane.template.?.navbar;
    const details = navbar.actions.items[0].button;
    const features_tab = navbar.actions.items[1].button;
    try std.testing.expect(details.hasClass(css.Class.checked));
    try std.testing.expect(!features_tab.hasClass(css.Class.checked));
    try std.testing.expectEqualStrings("Details", details.getAttribute("aria-label").?);
    const grid = window.grid();
    try std.testing.expectEqual(@as(u32, '─'), grid.cluster[grid.index(4, 6)]);
    try std.testing.expect(grid.fg[grid.index(4, 6)] != grid.fg[grid.index(13, 6)]);
    try std.testing.expectEqual(grid.fg[grid.index(69, 6)], grid.fg[grid.index(13, 6)]);
    try std.testing.expectEqual(pane.template.?.name.line.boundingRect().x, pane.template.?.description.line.boundingRect().x);
    // Action buttons paint only their own label width; the trailing row
    // background stays the editor background.
    const action_grid = window.grid();
    try std.testing.expectEqual(ui.cell.packColor(ui.Color{ .r = 30, .g = 30, .b = 33 }), action_grid.bg[action_grid.index(0, 3)]);
    try std.testing.expect(action_grid.bg[action_grid.index(5, 3)] != action_grid.bg[action_grid.index(0, 3)]);
    try std.testing.expectEqual(action_grid.bg[action_grid.index(0, 3)], action_grid.bg[action_grid.index(69, 3)]);
    // Upstream's ActionBar hierarchy renders each action item as a button.
    var action_buttons: [8]*ui.Node = undefined;
    var action_button_count: usize = 0;
    collectActionButtons(pane.body.?, false, &action_buttons, &action_button_count);
    try std.testing.expectEqual(@as(usize, 3), action_button_count);
    for (action_buttons[0..action_button_count]) |button| {
        try std.testing.expect(button.getAttribute("aria-label") != null);
        try std.testing.expect(button.boundingRect().floatW() < 20);
    }
    // Buttons activate on the terminal's synthesized click, like upstream
    // ActionViewItem's click listener.
    const disable_button = action_buttons[0];
    try std.testing.expectEqualStrings("Disable", disable_button.getAttribute("aria-label").?);
    const disable_rect = disable_button.boundingRect();
    const click_x = disable_rect.x.snap();
    const click_y = disable_rect.y.snap();
    var action_down = ui.MouseEvent{ .kind = .down, .button = .left, .x = click_x, .y = click_y };
    _ = try window.dispatchMouseAt(&action_down);
    // A frame can render between the physical press and release. The retained
    // action button must keep its DOM identity and activate on release.
    try window.paintFrame();
    try std.testing.expectEqual(disable_button, action_buttons[0]);
    var action_up = action_down;
    action_up.kind = .up;
    _ = try window.dispatchMouseAt(&action_up);
    try std.testing.expect(!service.isEnabled("pub.sample"));
    try std.testing.expect(try service.setEnablement("pub.sample", .EnabledGlobally));
    try std.testing.expect(service.isEnabled("pub.sample"));

    // The README rows are visible below the header and scroll without losing
    // the document; every repaint reads the freshly presented window grid.
    const first_row = try window.grid().rowText(allocator, 7);
    defer allocator.free(first_row);
    try std.testing.expect(std.mem.indexOf(u8, first_row, "Extension Guide") != null);
    // The vertical-only README pane must not scroll horizontally by the
    // scrollbar column.
    const body_scroll = pane.body_scroll.?;
    try std.testing.expectEqual(@as(usize, 0), body_scroll.maxScrollX());
    var horizontal_wheel = ui.MouseEvent{ .kind = .wheel, .x = 10, .y = 10, .delta_x = 1 };
    window.document().dispatchMouse(body_scroll.rootNode(), &horizontal_wheel);
    try std.testing.expectEqual(@as(usize, 0), body_scroll.scrollLeft());
    try std.testing.expectEqual(@as(f32, 0), body_scroll.contentNode().style().translate_x);
    try std.testing.expect(try pane.handleKey(&.{ .key = .page_down }));
    try std.testing.expect(pane.scroll > 0);
    const scroll_before_mount = pane.scroll;
    try pane.createEditor(document_root);
    try std.testing.expectEqual(scroll_before_mount, pane.scroll);
    try window.paintFrame();
    const scrolled_row = try window.grid().rowText(allocator, 7);
    defer allocator.free(scrolled_row);
    try std.testing.expect(!std.mem.eql(u8, first_row, scrolled_row));

    // Tab switching replaces the subview content while keeping the same DOM
    // surface, and returning to Details restores the README row projection.
    var tab_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = 13, .y = 5 };
    _ = try window.dispatchMouseAt(&tab_click);
    // A workbench frame remounts the registered pane between press and release.
    try pane.createEditor(document_root);
    try window.paintFrame();
    tab_click.kind = .up;
    _ = try window.dispatchMouseAt(&tab_click);
    try std.testing.expect(pane.active_tab == .features);
    try window.paintFrame();
    try std.testing.expectEqual(window.grid().fg[grid.index(69, 6)], window.grid().fg[grid.index(4, 6)]);
    try std.testing.expect(window.grid().fg[grid.index(4, 6)] != window.grid().fg[grid.index(13, 6)]);
    try pane.openTab(.readme);
    try window.paintFrame();
    const restored = try window.grid().rowText(allocator, 7);
    defer allocator.free(restored);
    try std.testing.expect(std.mem.indexOf(u8, restored, "Extension Guide") != null);

    // Reflow at widget boundaries and keep the README immediately below
    // the navbar, even when the header can no longer fit on four rows.
    pane.extension.?.install_count = 113570;
    pane.extension.?.rating = 4.9;
    pane.extension.?.rating_count = 14;
    try pane.layout(32, 20);
    try window.paintFrame();
    const wrapped = try window.grid().rowText(allocator, 2);
    defer allocator.free(wrapped);
    try std.testing.expectEqualStrings("★★★★★ (14)", std.mem.trim(u8, wrapped, " "));
    try std.testing.expectEqual(@as(usize, 8), pane.content_top);
    const moved = try window.grid().rowText(allocator, pane.content_top);
    defer allocator.free(moved);
    try std.testing.expect(std.mem.indexOf(u8, moved, "Extension Guide") != null);

    // The image runtime supplies the pixel geometry. A protocol change
    // replaces the fallback, then restores it without rebuilding the pane.
    try pane.layout(70, 20);
    const icon_url = pane.extension.?.icon_url orelse return error.MissingIcon;
    try std.testing.expect(std.mem.endsWith(u8, icon_url, "/assets/test%20icon.png"));
    const store = pane.icon_images.?;
    const key = (try store.keyFor(icon_url)).?;
    _ = try store.adoptDecoded(key, .{ .width = 1, .height = 1, .payload = .{ .rgba = try allocator.dupe(u8, &.{ 255, 140, 0, 255 }) } }, null);
    runtime.setCellSize(8, 16);
    runtime.setProtocol(.unicode_placeholders);
    try window.paintFrame();
    const logo = pane.template.?.icon_widget.image.imageContent() orelse return error.MissingLogo;
    try std.testing.expectEqual(@as(usize, 8), logo.width);
    try std.testing.expectEqual(@as(usize, 4), logo.height);
    try std.testing.expectEqual(@as(usize, 12), pane.template.?.name.line.boundingRect().x.snap());
    runtime.setProtocol(.none);
    window.setCellBorders(true);
    try window.paintFrame();
    try std.testing.expect(pane.template.?.icon_widget.image.imageContent() == null);
    const active = window.grid().borderSetAt(4, 5).strokeAt(ui.cell_border.Segment.bottom) orelse return error.MissingTabBorder;
    const inactive = window.grid().borderSetAt(13, 5).strokeAt(ui.cell_border.Segment.bottom) orelse return error.MissingRule;
    try std.testing.expect(!std.meta.eql(active.color, inactive.color));

    // A gallery update arrives after the installed editor has mounted. Keep
    // installation data local and fill in missing categories from the gallery.
    try window.resize(120, 40);
    try pane.layout(120, 40);
    const gallery = @import("../../../../../platform/extensionManagement/common/extensionGalleryService.zig");
    try service.setGalleryPage(try gallery.Page.parse(allocator,
        \\{"results":[{"extensions":[{"extensionName":"sample","publisher":{"publisherName":"pub"},"categories":["Programming Languages"],"lastUpdated":"2026-08-10T00:00:00Z","versions":[{"version":"1.0.0"}]}]}]}
    ), false, .search);
    try window.paintFrame();
    var sidebar_row: usize = 0;
    for ([_][]const u8{ "Installation", "pub.sample", "Marketplace", "Last Released", "Categories", "Programming Languages", "Resources" }) |label| {
        while (sidebar_row < 40) : (sidebar_row += 1) {
            const line = try window.grid().rowText(allocator, sidebar_row);
            defer allocator.free(line);
            if (std.mem.indexOf(u8, line[@min(90, line.len)..], label) != null) break;
        } else {
            std.debug.print("Missing extension sidebar text: {s}\n", .{label});
            return error.MissingSidebarText;
        }
    }

    pane.deinit();
    disposed = true;
    try window.paintFrame();
    for (0..20) |row| {
        const text = try window.grid().rowText(allocator, row);
        defer allocator.free(text);
        try std.testing.expectEqual(@as(usize, 0), std.mem.trim(u8, text, " ").len);
    }
}

test "ExtensionEditor: README fenced code highlights when the grammar arrives" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const service_mod = @import("../../browser/extensionsWorkbenchService.zig");
    const enablement_mod = @import("../../../../services/extensionManagement/browser/extensionEnablementService.zig");
    const extensions_input = @import("../../common/extensionsInput.zig");
    const ExtensionEditor = @import("../../browser/extensionEditor.zig").ExtensionEditor;
    const text_mate = @import("../../../../services/textMate/browser/textMateTokenizationFeature.zig");
    const TokenizationRegistry = @import("../../../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry;
    const markdown = @import("../../../../../editor/common/markdown/markdownTerminalRenderer.zig");
    const dispatch = @import("../../../../../base/common/windowDispatch.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "system");
    try tmp.dir.createDirPath(io, "user/pub.pack-ext-1.0.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.pack-ext-1.0.0/package.json", .data =
        \\{"name":"pack-ext","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"Pack Extension","description":"Pack extension.","categories":["Extension Packs"],"extensionPack":["pub.member-ext"]}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.pack-ext-1.0.0/README.md", .data = "# Code Guide\n\n```zig\nconst save = try doc.createElement(.div);\n```\n" });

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
    const extension = service.findLocal("pub.pack-ext") orelse return error.MissingExtensionFixture;
    const input = try extensions_input.ExtensionsInput.init(allocator, extension);
    defer input.deinit();

    text_mate.setGrammarCatalog(&.{});
    defer text_mate.setGrammarCatalog(&.{});
    TokenizationRegistry.instance.unregister("zig");
    var queue: dispatch.Queue = .{ .io = io };
    text_mate.attachAsyncLoader(io, &queue);
    defer text_mate.detachAsyncLoader();

    var window = try ui.Window.init(allocator, .{ .cols = 70, .rows = 20 });
    defer window.deinit();
    const document_root = try window.document().createElement(.div);
    window.document().setRoot(document_root);
    const pane = try ExtensionEditor.init(allocator, io, service, input, &queue, null);
    defer pane.deinit();
    try pane.createEditor(document_root);
    try pane.layout(70, 20);

    try std.testing.expect(text_mate.hasPendingLoads());
    var plain_spans: usize = 0;
    for (pane.content.?.lines) |line| {
        if (line.block.kind != .code_block) continue;
        plain_spans = line.spans.len;
        break;
    }
    try std.testing.expectEqual(@as(usize, 2), plain_spans);
    var pack_link_before = false;
    for (pane.content_layout.?.links) |link| {
        if (std.mem.eql(u8, link.href, "minecode-extension-id:pub.member-ext")) pack_link_before = true;
    }
    try std.testing.expect(pack_link_before);

    const deadline = time_compat.milliTimestamp(io) + 5_000;
    while (text_mate.hasPendingLoads() and time_compat.milliTimestamp(io) < deadline) {
        _ = queue.dispatch(time_compat.milliTimestamp(io));
        time_compat.sleepMillis(io, 2);
    }
    try std.testing.expect(!text_mate.hasPendingLoads());

    var highlighted_line: ?markdown.Line = null;
    for (pane.content.?.lines) |line| {
        if (line.block.kind != .code_block) continue;
        highlighted_line = line;
        break;
    }
    const code_line = highlighted_line orelse return error.MissingCodeLine;
    try std.testing.expect(code_line.spans.len > 2);
    try std.testing.expectEqualStrings("const", code_line.spans[1].text);
    try std.testing.expect(code_line.spans[1].style.color != null);
    try std.testing.expect(!code_line.spans[1].style.color.?.eql(.{ .r = 212, .g = 212, .b = 212 }));
    var pack_link_after = false;
    for (pane.content_layout.?.links) |link| {
        if (std.mem.eql(u8, link.href, "minecode-extension-id:pub.member-ext")) pack_link_after = true;
    }
    try std.testing.expect(pack_link_after);
}

const Io = std.Io;
const ui = @import("ui");
const extensions_enablement = @import("../../../../services/extensionManagement/browser/extensionEnablementService.zig");
const extensions_service_mod = @import("../../browser/extensionsWorkbenchService.zig");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const pumpOpenForTests = TestWindow.pumpOpenForTests;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    return struct {
        test "Workbench: extensions panel lists, filters, opens and disables; markdown selection" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            // One installed system extension (with NLS display strings) and one user
            // extension.
            try tmp.dir.createDirPath(io, "system/pub.system-ext-1.0.0");
            try tmp.dir.writeFile(io, .{ .sub_path = "system/pub.system-ext-1.0.0/package.json", .data =
                \\{"name":"system-ext","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"%displayName%","description":"%description%","contributes":{"commands":[{"command":"pub.run","title":"Run"}]}}
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "system/pub.system-ext-1.0.0/package.nls.json", .data =
                \\{"displayName":"System Ext","description":"Built-in extension."}
            });
            try tmp.dir.createDirPath(io, "user/pub.user-ext-1.0.0");
            try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.user-ext-1.0.0/package.json", .data =
                \\{"name":"user-ext","publisher":"pub","version":"2.0.0","engines":{"vscode":"*"},"displayName":"User Ext","description":"User extension.","extensionDependencies":["pub.system-ext"]}
            });
            const readme = "# User extension guide\n\nHello from README.\n\n[Docs](https://example.com/docs)\n\n```sh\ngit clone\n```";
            try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.user-ext-1.0.0/README.md", .data = readme });
            try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.user-ext-1.0.0/CHANGELOG.md", .data = "# Changes\n\nVersion two." });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_length = try tmp.dir.realPath(io, &path_buffer);
            const root = try allocator.dupe(u8, path_buffer[0..path_length]);
            defer allocator.free(root);
            const system_dir = try std.fs.path.join(allocator, &.{ root, "system" });
            defer allocator.free(system_dir);
            const user_dir = try std.fs.path.join(allocator, &.{ root, "user" });
            defer allocator.free(user_dir);

            var enablement = try extensions_enablement.ExtensionEnablementService.init(allocator, null);
            defer enablement.deinit();
            var service = try extensions_service_mod.ExtensionsWorkbenchService.init(allocator, io, .{
                .system_location = system_dir,
                .user_location = user_dir,
                .enablement = enablement,
            });
            defer service.deinit();

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            workbench.setExtensionsService(service);
            try service.attachUpdateChecks(workbench.configuration_api, workbench.lifecycle_api, workbench.core.storage_api);
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            try std.testing.expect(try workbench.showActivityById("extensions"));
            const ExtensionsListView = @import("../../browser/extensionsViews.zig").ExtensionsListView;
            const view = workbench.views_api.getActiveViewWithId(ExtensionsListView) orelse return error.ExpectedExtensionsView;
            var extension_list_registered = false;
            for (workbench.lists.lists.items) |entry| {
                if (entry.widget.focus == &view.paged_list.?.focus) {
                    extension_list_registered = true;
                    break;
                }
            }
            try std.testing.expect(extension_list_registered);
            try std.testing.expect(view.paged_list != null);
            try std.testing.expect(view.list == view.paged_list.?.paged.widget());
            try std.testing.expectEqual(@as(usize, 1), view.rows.len);
            try std.testing.expectEqual(view.rows.len, view.paged_list.?.paged.length());
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "EXTENSIONS") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "System Ext") == null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "User Ext") != null);

            // Built-ins live in separate upstream view descriptors, rather than the default installed pane.
            try view.input_box.setValue("@builtin");
            try std.testing.expect(workbench.extensions_controller.view.?.model.isVisible("workbench.views.extensions.builtinFeatureExtensions"));
            try std.testing.expect(workbench.extensions_controller.view.?.model.isVisible("workbench.views.extensions.builtinThemeExtensions"));
            try std.testing.expectEqual(@as(usize, 1), view.rows.len);
            try std.testing.expectEqualStrings("pub.system-ext", view.rows[0].identifier);
            view.clearSearch();
            try view.input_box.setValue("@contribute:commands");
            try std.testing.expect(workbench.extensions_controller.view.?.model.isVisible("workbench.views.extensions.searchInstalled"));
            try std.testing.expectEqual(@as(usize, 1), view.rows.len);
            try std.testing.expectEqualStrings("pub.system-ext", view.rows[0].identifier);
            try view.input_box.setValue("@contribute:unknown");
            try std.testing.expectEqual(@as(usize, 0), view.rows.len);
            view.clearSearch();
            // Typing filters the list; local fixture searches need no network.
            const typed = "user";
            for (typed) |ch| {
                var event = ui.KeyEvent{ .key = .{ .char = ch } };
                _ = dispatchWindowKey(workbench, &event);
            }
            try std.testing.expectEqual(@as(usize, 1), view.rows.len);
            try std.testing.expectEqualStrings("pub.user-ext", view.rows[0].identifier);

            // The first Escape clears the search; a second Escape leaves the side bar.
            var escape = ui.KeyEvent{ .key = .escape };
            _ = dispatchWindowKey(workbench, &escape);
            try std.testing.expectEqual(@as(usize, 0), view.queryText().len);
            try std.testing.expectEqual(@as(usize, 1), view.rows.len);
            _ = dispatchWindowKey(workbench, &escape);
            try std.testing.expectEqual(.editor, workbench.focus);

            // The F1 clear-search action resolves the view through the views service.
            _ = try workbench.showActivityById("extensions");
            for (typed) |ch| {
                var event = ui.KeyEvent{ .key = .{ .char = ch } };
                _ = dispatchWindowKey(workbench, &event);
            }
            _ = try workbench.commands.execute("workbench.extensions.action.clearExtensionsSearchResults");
            try std.testing.expectEqual(@as(usize, 0), view.queryText().len);

            // Disabling updates the service/model and the rendered row.
            try std.testing.expect(try service.setEnablement("pub.user-ext", .DisabledGlobally));
            try std.testing.expectEqual(@as(usize, 1), service.enabledDescriptions().len);
            _ = try workbench.showActivityById("extensions");
            try std.testing.expect(!view.rows[0].isEnabled());
            try std.testing.expectEqualStrings("pub.user-ext", view.rows[0].identifier);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "User Ext") != null);

            // Refresh and open the selected extension's detail editor. The user extension
            // sorts first, so one Down from the search box followed by Enter opens it.
            _ = try workbench.commands.execute("workbench.extensions.action.refreshExtension");
            try std.testing.expectEqual(@as(usize, 1), view.rows.len);
            var down = ui.KeyEvent{ .key = .down };
            try std.testing.expect(dispatchWindowKey(workbench, &down));
            try std.testing.expect(view.list_body.element.?.contains(workbench.ui_window.document().focusedElement()));
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(dispatchWindowKey(workbench, &enter));
            pumpOpenForTests(workbench);
            const active = workbench.activeTab() orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("Extension: User Ext", active.input.getName());
            try std.testing.expectEqualStrings("extensions-editor-label-icon", active.input.getIcon().?.theme_icon.id);
            try std.testing.expect(workbench.icon_registry.getIcon(active.input.getIcon().?.theme_icon.id) != null);
            try std.testing.expectEqualStrings("pub.user-ext", @import("../../browser/extensionEditor.zig").fromTab(active).?.input.identifier);
            const detail = @import("../../browser/extensionEditor.zig").fromTab(active) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(*anyopaque, @ptrCast(detail)), active.interface().getControl().?);
            try std.testing.expectEqualStrings(readme, detail.readme);
            // Select a substring of the rendered README instead of its Markdown
            // source. The existing clipboard service receives only that substring.
            try renderFrame(workbench, &out.writer);
            const layout = &detail.content_layout.?;
            for (layout.rows, 0..) |row, index| {
                const value = try layout.rowText(allocator, index);
                defer allocator.free(value);
                if (std.mem.indexOf(u8, value, "Hello from README.")) |column| {
                    const start_x = 1 + row.indent + column + 6;
                    const y = detail.content_top + index - detail.scroll;
                    const origin = detail.body.?.boundingRect();
                    try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = origin.x.snap() + start_x, .y = origin.y.snap() + y });
                    try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = origin.x.snap() + start_x + 4, .y = origin.y.snap() + y });
                    try std.testing.expectEqual(detail.body, workbench.ui_window.document().focusedElement());
                    try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } }));
                    try std.testing.expectEqualStrings("from", workbench.clipboard_service.text.?);
                    try dispatchWindowPointer(workbench, .{
                        .kind = .down,
                        .button = .right,
                        .x = origin.x.snap() + start_x,
                        .y = origin.y.snap() + y,
                    });
                    try std.testing.expect(workbench.context_menu_service.current != null);
                    var saw_cut = false;
                    var saw_copy = false;
                    var saw_paste = false;
                    for (workbench.context_menu_service.current.?.items.items) |item| {
                        if (std.mem.eql(u8, item.label, "Cut")) saw_cut = true;
                        if (std.mem.eql(u8, item.label, "Copy")) saw_copy = true;
                        if (std.mem.eql(u8, item.label, "Paste")) saw_paste = true;
                    }
                    try std.testing.expect(saw_cut and saw_copy and saw_paste);
                    try workbench.clipboard_api.writeText("other");
                    try chooseContextMenuItem(workbench, "Copy");
                    try std.testing.expectEqualStrings("from", workbench.clipboard_service.text.?);
                    var found_link = false;
                    for (detail.content_layout.?.links) |link| {
                        if (!std.mem.eql(u8, link.href, "https://example.com/docs")) continue;
                        const link_y = detail.content_top + link.row - detail.scroll;
                        try dispatchWindowPointer(workbench, .{
                            .kind = .down,
                            .button = .right,
                            .x = origin.x.snap() + 1 + link.start,
                            .y = origin.y.snap() + link_y,
                        });
                        try std.testing.expect(workbench.context_menu_service.current != null);
                        var saw_open_link = false;
                        var saw_copy_link = false;
                        for (workbench.context_menu_service.current.?.items.items) |item| {
                            if (std.mem.eql(u8, item.label, "Open Link")) saw_open_link = true;
                            if (std.mem.eql(u8, item.label, "Copy Link")) saw_copy_link = true;
                        }
                        try std.testing.expect(saw_open_link and saw_copy_link);
                        try workbench.clipboard_api.writeText("other");
                        try chooseContextMenuItem(workbench, "Copy Link");
                        try std.testing.expectEqualStrings("https://example.com/docs", workbench.clipboard_service.text.?);
                        found_link = true;
                        break;
                    }
                    try std.testing.expect(found_link);
                    break;
                }
            } else return error.ExpectedReadmeSelectionRow;
            // Header details are ordinary retained text (upstream's
            // `.details { user-select: text }`), separate from the virtual
            // Markdown body. A drag selects the title and Ctrl+C copies it.
            const title_rect = detail.template.?.name.line.boundingRect();
            const title_x = title_rect.x.snap();
            const title_y = title_rect.y.snap();
            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = title_x, .y = title_y });
            try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = title_x + 8, .y = title_y });
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } }));
            try std.testing.expectEqualStrings("User Ext", workbench.clipboard_service.text.?);
            try workbench.clipboard_api.writeText("other");
            try dispatchWindowPointer(workbench, .{
                .kind = .down,
                .button = .right,
                .x = title_x + 2,
                .y = title_y,
            });
            try std.testing.expect(workbench.context_menu_service.current != null);
            try chooseContextMenuItem(workbench, "Copy");
            try std.testing.expectEqualStrings("User Ext", workbench.clipboard_service.text.?);
            workbench.ui_window.document().text_selection.clear();
            try renderFrame(workbench, &out.writer);

            // Exercise the actual workbench clipboard and timed copy feedback
            // before switching tabs while the flash is still active.
            const block = layout.code_blocks[0];
            const body = detail.body.?.boundingRect();
            const text_x = body.x.snap() + 2;
            const text_y = body.y.snap() + detail.content_top + block.content_start_row - detail.scroll;
            try dispatchWindowPointer(workbench, .{ .kind = .move, .x = text_x, .y = text_y });
            try renderFrame(workbench, &out.writer);
            const button = workbench.ui_window.document().findByAttribute("data-code-block-copy", "true") orelse return error.MissingCopyButton;
            const copy_rect = button.boundingRect();
            const copy_x = copy_rect.x.snap();
            const copy_y = copy_rect.y.snap();
            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = copy_x, .y = copy_y });
            try renderFrame(workbench, &out.writer);
            try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = copy_x, .y = copy_y });
            try std.testing.expectEqualStrings("git clone", workbench.clipboard_service.text.?);
            try renderFrame(workbench, &out.writer);
            const flashed = workbench.ui_window.grid();
            try std.testing.expectEqual(ui.cell.packColor(detail.selection.feedback.?.colors.background), flashed.bg[flashed.index(text_x, text_y)]);

            try std.testing.expectEqual(@as(usize, 4), detail.template.?.navbar.actions.items.len);
            // Real clicks span frames. A redraw must preserve the pressed
            // button, and switching tabs must still happen only on release.
            for ([_]@import("../../browser/extensionEditor.zig").Tab{ .features, .changelog }, 1..) |tab, index| {
                const rect = detail.template.?.navbar.actions.items[index].button.boundingRect();
                const x = rect.x.snap() + rect.w.snap() / 2;
                const y = rect.y.snap();
                const previous = detail.active_tab;
                try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = x, .y = y });
                try renderFrame(workbench, &out.writer);
                try std.testing.expectEqual(previous, detail.active_tab);
                try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = x, .y = y });
                try renderFrame(workbench, &out.writer);
                try std.testing.expectEqual(tab, detail.active_tab);
            }
            try std.testing.expectEqualStrings("# Changes\n\nVersion two.", detail.changelog.?);
            try @import("../../browser/extensionEditor.zig").openExtension(&workbench.editor_opening, service, "PUB.USER-EXT");
            try std.testing.expect(workbench.activeTab().? == active);
            try service.refresh();
            try std.testing.expectEqualStrings("User Ext", detail.extension.?.display_name);
            try std.testing.expect(try service.setEnablement("pub.user-ext", .EnabledGlobally));
            try std.testing.expect(service.isAutoUpdateEnabledFor(service.findLocal("pub.user-ext").?.*));
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            // The action bar's management dropdown uses the same actions as the list.
            detail.focus_area = .body;
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .tab }));
            try std.testing.expect(detail.focus_area == .actions);
            // The focused action uses the focus background; cell text must not be
            // underlined (an underline there reads as link decoration).
            try renderFrame(workbench, &out.writer);
            const action_grid = workbench.ui_window.grid();
            var action_row: ?usize = null;
            for (0..action_grid.rows) |row| {
                const text = try action_grid.rowText(allocator, row);
                defer allocator.free(text);
                if (std.mem.indexOf(u8, text, "Uninstall") != null) action_row = row;
            }
            const focused_action_row = action_row orelse return error.ExpectedExtensionActionRow;
            for (0..action_grid.cols) |column| {
                try std.testing.expectEqual(@as(u16, 0), action_grid.attrs[action_grid.index(column, focused_action_row)] & ui.cell.Attr.underline);
            }
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .right }));
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .right }));
            try std.testing.expect(dispatchWindowKey(workbench, &.{ .key = .enter }));
            const menu = workbench.context_menu_service.current orelse return error.ExpectedExtensionManagementMenu;
            var checked = false;
            for (menu.popup.?.items) |item| {
                if (std.mem.eql(u8, item.label, "Auto Update")) checked = item.checked;
            }
            try std.testing.expect(checked);
            try chooseContextMenuItem(workbench, "Auto Update");
            try std.testing.expect(!service.isAutoUpdateEnabledFor(service.findLocal("pub.user-ext").?.*));
            try std.testing.expectEqualStrings("[\"pub.user-ext\"]", workbench.core.storage_api.get("extensions.donotAutoUpdate", .application, null).?);
            try detail.openTab(.dependencies);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            const link = detail.content_layout.?.links[0];
            try std.testing.expectEqualStrings("minecode-extension-id:pub.system-ext", link.href);
            const link_origin = detail.body.?.boundingRect();
            const link_x = link_origin.x.snap() + 1 + link.start;
            const link_y = link_origin.y.snap() + detail.content_top + link.row;
            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = link_x, .y = link_y });
            // Link activation is a click (release), not a press; the latter may
            // still become a text-selection drag.
            try std.testing.expect(workbench.activeTab().? == active);
            try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = link_x, .y = link_y });
            // Opening a preview is deferred past the originating mouse handler.
            try std.testing.expect(workbench.activeTab().? == active);
            const deadline = time_compat.milliTimestamp(io) + 2_000;
            while (!std.mem.eql(u8, @import("../../browser/extensionEditor.zig").fromTab(workbench.activeTab().?).?.input.identifier, "pub.system-ext") and time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
            }
            try std.testing.expectEqualStrings("pub.system-ext", @import("../../browser/extensionEditor.zig").fromTab(workbench.activeTab().?).?.input.identifier);
            // Exact-ID search includes installed results before querying Marketplace.
            service.gallery_url = try allocator.dupe(u8, "http://127.0.0.1:1");
            try view.input_box.setValue("@id:pub.user-ext");
            try std.testing.expectEqual(@as(usize, 1), view.rows.len);
            try std.testing.expectEqualStrings("pub.user-ext", view.rows[0].identifier);
            try view.input_box.setValue("@sort:updateDate");
            try std.testing.expect(workbench.extensions_controller.view.?.model.isVisible("workbench.views.extensions.installed"));
            try std.testing.expectEqual(@as(usize, 1), view.rows.len);
            try std.testing.expectEqualStrings("pub.user-ext", view.rows[0].identifier);
        }

        test "Workbench: extension pack details link opens the member detail editor" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "system");
            try tmp.dir.createDirPath(io, "user/pub.member-ext-1.0.0");
            try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.member-ext-1.0.0/package.json", .data =
                \\{"name":"member-ext","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"Member Ext","description":"Member extension."}
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.member-ext-1.0.0/README.md", .data = "# Member\n\nMember details." });
            try tmp.dir.createDirPath(io, "user/pub.pack-ext-1.0.0");
            try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.pack-ext-1.0.0/package.json", .data =
                \\{"name":"pack-ext","publisher":"pub","version":"1.0.0","engines":{"vscode":"*"},"displayName":"Pack Ext","description":"Pack extension.","categories":["Extension Packs"],"extensionPack":["pub.member-ext"]}
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "user/pub.pack-ext-1.0.0/README.md", .data = "# Pack\n\nPack details." });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_length = try tmp.dir.realPath(io, &path_buffer);
            const root = try allocator.dupe(u8, path_buffer[0..path_length]);
            defer allocator.free(root);
            const system_dir = try std.fs.path.join(allocator, &.{ root, "system" });
            defer allocator.free(system_dir);
            const user_dir = try std.fs.path.join(allocator, &.{ root, "user" });
            defer allocator.free(user_dir);

            var enablement = try extensions_enablement.ExtensionEnablementService.init(allocator, null);
            defer enablement.deinit();
            var service = try extensions_service_mod.ExtensionsWorkbenchService.init(allocator, io, .{
                .system_location = system_dir,
                .user_location = user_dir,
                .enablement = enablement,
            });
            defer service.deinit();

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            workbench.setExtensionsService(service);

            const detail_mod = @import("../../browser/extensionEditor.zig");
            try detail_mod.openExtension(&workbench.editor_opening, service, "pub.pack-ext");
            pumpOpenForTests(workbench);
            const active = workbench.activeTab() orelse return error.TestUnexpectedResult;
            const detail = detail_mod.fromTab(active) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("pub.pack-ext", detail.input.identifier);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            var pack_link: ?usize = null;
            for (detail.content_layout.?.links, 0..) |link, index| {
                if (std.mem.eql(u8, link.href, "minecode-extension-id:pub.member-ext")) {
                    pack_link = index;
                    break;
                }
            }
            const link = detail.content_layout.?.links[pack_link orelse return error.MissingPackLink];
            const origin = detail.body.?.boundingRect();
            const link_x = origin.x.snap() + 1 + link.start;
            const link_y = origin.y.snap() + detail.content_top + link.row;
            try dispatchWindowPointer(workbench, .{ .kind = .down, .button = .left, .x = link_x, .y = link_y });
            try std.testing.expect(workbench.activeTab().? == active);
            try dispatchWindowPointer(workbench, .{ .kind = .up, .button = .left, .x = link_x, .y = link_y });
            const deadline = time_compat.milliTimestamp(io) + 2_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                if (workbench.activeTab()) |tab| {
                    if (detail_mod.fromTab(tab)) |opened| {
                        if (std.mem.eql(u8, opened.input.identifier, "pub.member-ext")) break;
                    }
                }
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            const opened = detail_mod.fromTab(workbench.activeTab() orelse return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("pub.member-ext", opened.input.identifier);
        }
    };
}
