// Tests for the workbench-owned JSON language features: client/document
// synchronization, provider registration in the shared language-feature
// registries, formatting, hover and marker publication.
const editor_all = @import("../../../../editor/editor.all.zig");
const std = @import("std");
const testing = std.testing;

const json_features_mod = @import("jsonLanguageFeatures.zig");
const json_language = @import("jsonLanguageClient.zig");
const catalog_mod = @import("languageCatalog.zig");
const WorkbenchLanguageCatalog = catalog_mod.WorkbenchLanguageCatalog;
const editor_mod = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = editor_mod.Editor;
const LoadedText = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").LoadedText;
const LanguageFeaturesService = @import("../../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const Position = @import("../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const std_uri = @import("../../../../base/common/stdUri.zig");

const JsonLanguageFeatures = json_features_mod.JsonLanguageFeatures;

const Harness = struct {
    allocator: std.mem.Allocator,
    catalog: *WorkbenchLanguageCatalog,
    features: *LanguageFeaturesService,
    markers: *MarkerService,
    json: *JsonLanguageFeatures,
    client: *json_language.Client,

    fn init(allocator: std.mem.Allocator) !Harness {
        const catalog = try WorkbenchLanguageCatalog.create(allocator, testing.io);
        errdefer catalog.deinit();
        const features = try allocator.create(LanguageFeaturesService);
        errdefer allocator.destroy(features);
        features.* = LanguageFeaturesService.init(allocator);
        errdefer features.deinit();
        const markers = try allocator.create(MarkerService);
        errdefer allocator.destroy(markers);
        markers.* = MarkerService.init(allocator);
        errdefer markers.deinit();
        const client = try json_language.Client.start(allocator, testing.io);
        errdefer client.deinit();
        const json = try JsonLanguageFeatures.create(allocator, features, markers);
        json.setClient(client);
        return .{
            .allocator = allocator,
            .catalog = catalog,
            .features = features,
            .markers = markers,
            .json = json,
            .client = client,
        };
    }

    fn deinit(self: *Harness) void {
        self.json.deinit();
        self.client.deinit();
        self.markers.deinit();
        self.allocator.destroy(self.markers);
        self.features.deinit();
        self.allocator.destroy(self.features);
        self.catalog.deinit();
    }

    fn openEditor(self: *Harness, path: []const u8, text: []const u8) !*Editor {
        const editor = try editor_all.createFromTextWithLanguageCatalog(self.allocator, testing.io, text, path, 80, 24, self.catalog.interface());
        self.json.attachDocument(editor.document);
        return editor;
    }
};

fn writeTmpFile(tmp: *std.testing.TmpDir, sub_path: []const u8, contents: []const u8, buffer: *[std.Io.Dir.max_path_bytes]u8) ![]const u8 {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = contents });
    const length = try tmp.dir.realPathFile(testing.io, sub_path, buffer);
    return buffer[0..length];
}

fn loadedText(buffer: *[std.Io.Dir.max_path_bytes]u8, path: []const u8, allocator: std.mem.Allocator) ![]u8 {
    _ = buffer;
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .unlimited);
}

fn applyProviderEdits(editor: *Editor, allocator: std.mem.Allocator, edits: []const @import("../../../../editor/common/languages.zig").TextEdit) !void {
    const converted = try allocator.alloc(editor_mod.TextEdit, edits.len);
    defer allocator.free(converted);
    for (edits, 0..) |edit, index| converted[index] = .{ .range = edit.range, .text = edit.text };
    try editor.applyTextEdits(converted, &.{});
}

test "jsonLanguageFeatures: diagnostics publish markers and clear on language change" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try writeTmpFile(&tmp, "broken.json", "{\n  \"a\": 1\n", &path_buffer);
    const data = try loadedText(&path_buffer, path, allocator);
    defer allocator.free(data);
    const loaded: LoadedText = .{ .text = data, .encoding_name = "utf8", .absolute_path = path };

    var harness = try Harness.init(allocator);
    defer harness.deinit();
    const editor = try editor_all.createWithLanguageCatalogFromLoadedText(allocator, testing.io, &loaded, path, 80, 24, harness.catalog.interface(), .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try testing.expectEqualStrings("json", editor.languageId());
    harness.json.attachDocument(editor.document);
    try testing.expect(harness.client.dispatchResponses(true));
    try testing.expect(harness.json.errorCount(editor.document) > 0);
    try testing.expect(harness.markers.getStatistics().errors > 0);
    try testing.expect(std.mem.startsWith(u8, editor.message(), "JSON "));

    // Fixing the document sends an incremental delta and clears diagnostics.
    const edits = [_]@import("../../../../editor/common/languages.zig").TextEdit{
        .{ .range = editor.model.getFullModelRange(), .text = "{\"a\": 1}" },
    };
    try applyProviderEdits(editor, allocator, &edits);
    while (harness.client.dispatchResponses(true)) {}
    try testing.expectEqual(@as(usize, 0), harness.json.errorCount(editor.document));
    try testing.expectEqual(@as(usize, 0), harness.markers.getStatistics().errors);

    // Changing the language closes the document and clears its markers.
    try editor.setLanguage("plaintext");
    while (harness.client.dispatchResponses(false)) {}
    try testing.expectEqual(@as(usize, 0), harness.json.errorCount(editor.document));
    try testing.expectEqual(@as(usize, 0), harness.markers.getStatistics().errors);
}

test "jsonLanguageFeatures: completion, symbols and formatting come from registered providers" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try writeTmpFile(&tmp, "providers.json", "{\"name\":\"demo\"}", &path_buffer);
    const data = try loadedText(&path_buffer, path, allocator);
    defer allocator.free(data);
    const loaded: LoadedText = .{ .text = data, .encoding_name = "utf8", .absolute_path = path };

    var harness = try Harness.init(allocator);
    defer harness.deinit();
    const editor = try editor_all.createWithLanguageCatalogFromLoadedText(allocator, testing.io, &loaded, path, 80, 24, harness.catalog.interface(), .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    harness.json.attachDocument(editor.document);

    // Completion is registered with the shared registry for this model.
    {
        const providers = try harness.features.completion_provider.ordered(allocator, editor.model, false);
        defer allocator.free(providers);
        try testing.expectEqual(@as(usize, 1), providers.len);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const list = try providers[0].provide_completion_items(providers[0].context, arena.allocator(), editor.model.interface(), Position.init(1, 3), .{}, .None);
        try testing.expect(list.items.len > 0);
    }

    // Document symbols are registered for the JSON selector.
    {
        const providers = try harness.features.document_symbol_provider.ordered(allocator, editor.model, false);
        defer allocator.free(providers);
        try testing.expectEqual(@as(usize, 1), providers.len);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const symbols = try providers[0].provide_document_symbols(providers[0].context, arena.allocator(), editor.model.interface(), .None);
        try testing.expectEqual(@as(usize, 1), symbols.len);
        try testing.expectEqualStrings("name", symbols[0].name);
        try testing.expectEqual(@as(u32, 14), symbols[0].kind); // editor SymbolKind.String
    }

    // Formatting provider returns edits that the editor applies upstream.
    {
        const providers = try harness.features.document_formatting_edit_provider.ordered(allocator, editor.model, false);
        defer allocator.free(providers);
        try testing.expectEqual(@as(usize, 1), providers.len);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const edits = try providers[0].provide_document_formatting_edits(providers[0].context, arena.allocator(), editor.model.interface(), .{ .tab_size = 2, .insert_spaces = true }, .None);
        try testing.expect(edits.len > 0);
        try applyProviderEdits(editor, allocator, edits);
    }
    var value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try testing.expect(std.mem.indexOf(u8, value.items, "\n") != null);
    try testing.expect(std.mem.indexOf(u8, value.items, "\"name\"") != null);
}

test "jsonLanguageFeatures: hover forwards the schema result through the registry" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var schema_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const schema_path = try writeTmpFile(&tmp, "schema.json",
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "name": { "type": "string", "description": "The name field" }
        \\  }
        \\}
    , &schema_buffer);
    const schema_uri = try std_uri.encodedResource(allocator, .{ .scheme = "file", .path = .{ .raw = schema_path } });
    defer allocator.free(schema_uri);
    const contents = try std.fmt.allocPrint(allocator, "{{\n  \"$schema\": \"{s}\",\n  \"name\": \"demo\"\n}}\n", .{schema_uri});
    defer allocator.free(contents);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try writeTmpFile(&tmp, "hover.json", contents, &path_buffer);
    const data = try loadedText(&path_buffer, path, allocator);
    defer allocator.free(data);
    const loaded: LoadedText = .{ .text = data, .encoding_name = "utf8", .absolute_path = path };

    var harness = try Harness.init(allocator);
    defer harness.deinit();
    const editor = try editor_all.createWithLanguageCatalogFromLoadedText(allocator, testing.io, &loaded, path, 80, 24, harness.catalog.interface(), .{});
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    harness.json.attachDocument(editor.document);
    try testing.expect(harness.client.dispatchResponses(true));

    const providers = try harness.features.hover_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const hover = (try providers[0].provide_hover(providers[0].context, editor.model.interface(), Position.init(3, 4), .None, null)).?;
    try testing.expect(std.mem.indexOf(u8, hover.contents[0].value, "The name field") != null);
}

test "jsonLanguageFeatures: incremental edits keep UTF-8 ranges and cancelled outline replies are discarded" {
    const allocator = testing.allocator;
    var harness = try Harness.init(allocator);
    defer harness.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, testing.io, "{\"😀key\":1,\"é\":2}", "ranges.json", 80, 24, harness.catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    harness.json.attachDocument(editor.document);

    const Sink = struct {
        calls: usize = 0,
        correct: bool = false,
        fn ready(context: *anyopaque, symbols: []const @import("../../../../editor/common/languages.zig").DocumentSymbol) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.correct = symbols.len == 2 and std.mem.eql(u8, symbols[0].name, "A") and std.mem.eql(u8, symbols[1].name, "猫");
        }
    };
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var sink = Sink{};
    const callback = @import("../../../../editor/common/languages.zig").DocumentSymbolCallback{ .context = &sink, .complete = Sink.ready };

    const providers = try harness.features.document_symbol_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    const provider = providers[0];
    const stale = (try provider.request_document_symbols.?(provider.context, scratch.allocator(), editor.model.interface(), callback)).?;
    stale.dispose();
    const edits = [_]@import("../../../../editor/common/languages.zig").TextEdit{
        .{ .range = Range.init(1, 3, 1, 10), .text = "A" },
        .{ .range = Range.init(1, 15, 1, 17), .text = "猫" },
    };
    try applyProviderEdits(editor, allocator, &edits);
    const handle = try provider.request_document_symbols.?(provider.context, scratch.allocator(), editor.model.interface(), callback);
    try testing.expect(handle != null);
    try testing.expectEqual(@as(usize, 0), sink.calls);
    while (sink.calls == 0) try testing.expect(harness.client.dispatchResponses(true));
    try testing.expect(sink.correct);
    try testing.expectEqual(@as(usize, 1), sink.calls);
}

test "jsonLanguageFeatures: a pending outline request keeps its shared document alive" {
    const allocator = testing.allocator;
    var harness = try Harness.init(allocator);
    defer harness.deinit();

    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, testing.io, "{\"name\":\"demo\"}", "pending.json", 80, 24, harness.catalog.interface());
    harness.json.attachDocument(editor.document);
    const document = editor.document;

    const Sink = struct {
        done: bool = false,
        count: usize = 0,
        fn ready(context: *anyopaque, symbols: []const @import("../../../../editor/common/languages.zig").DocumentSymbol) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.done = true;
            self.count = symbols.len;
        }
    };
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var sink = Sink{};
    const providers = try harness.features.document_symbol_provider.ordered(allocator, document.model, false);
    defer allocator.free(providers);
    const provider = providers[0];
    const callback = @import("../../../../editor/common/languages.zig").DocumentSymbolCallback{ .context = &sink, .complete = Sink.ready };
    const handle = (try provider.request_document_symbols.?(provider.context, scratch.allocator(), document.model.interface(), callback)).?;

    // Closing the editor while the request is in flight must not free the
    // model the client still refers to; the request keeps its document alive.
    editor.deinit();
    allocator.destroy(editor);
    try testing.expectEqual(@as(usize, 0), sink.count);
    while (!sink.done) try testing.expect(harness.client.dispatchResponses(true));
    try testing.expect(sink.count > 0);
    handle.dispose();
}

test "jsonLanguageFeatures: lazy activation opens documents before publishing symbol providers" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const text = "{\"nestedObject\": {}}";
    const path = try writeTmpFile(&tmp, "lazy.json", text, &path_buffer);

    var harness = try Harness.init(allocator);
    defer harness.deinit();
    harness.json.setClient(null);
    const editor = try harness.openEditor(path, text);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    // Like an already-mounted breadcrumb outline, request symbols in the
    // provider registry's change callback, not on a later editor interaction.
    const State = struct {
        features: *LanguageFeaturesService,
        editor: *Editor,
        saw_symbols: bool = false,

        fn onChange(_: usize, self: *@This()) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const providers = try self.features.document_symbol_provider.ordered(arena.allocator(), self.editor.model, false);
            if (providers.len == 0) return;
            const symbols = try providers[0].provide_document_symbols(
                providers[0].context,
                arena.allocator(),
                self.editor.model.interface(),
                .None,
            );
            self.saw_symbols = symbols.len == 1 and std.mem.eql(u8, symbols[0].name, "nestedObject");
        }
    };
    var state: State = .{ .features = harness.features, .editor = editor };
    const listener = try harness.features.document_symbol_provider.on_did_change.listen(&state, State.onChange);
    defer harness.features.document_symbol_provider.on_did_change.unlisten(listener);
    harness.json.setClient(harness.client);
    try testing.expect(state.saw_symbols);
}
