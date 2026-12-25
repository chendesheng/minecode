// Workbench composition and dependency-boundary checker.
//
// Resolves every literal `@import("...zig")` relative to its source file,
// including imports in inline test blocks, and reports the dependency matrix
// between the top-level `src/vs` folders. The rules enforce the ownership
// boundaries below:
//
//  * each top-level VS folder imports only the allowed layers.
//    The shared Zig helpers in src/support must stay independent of src/vs.
//  * the portable Workbench shell must not import features or contain inline
//    tests, and `src/vs` must not import `src/tui`.
//  * every `*.test.zig` under `src/vs` is registered in the layer test root
//    that owns its upstream path, so splitting test binaries cannot silently
//    drop a suite.
//  * sub-layer boundaries from the build-performance plan hold:
//    `editor/common` does not import `editor/browser`, `editor/browser` does
//    not import `editor/contrib`, and `workbench/{browser,services}` do not
//    import `workbench/contrib` or `workbench/workbench.common.main.zig`.
//    A shrinking exception file lists the remaining production edges.
//
// Named module imports cannot expose Workbench code: no build module maps to
// `src/vs/workbench`, and the matrix is computed only from resolved paths.
// A `workbench` facade imported by platform/editor is therefore caught as a
// normal path edge.
const std = @import("std");

const shell = "src/vs/workbench/browser/workbench.zig";
const exceptions = @embedFile("workbench-imports.txt");
const sub_layer_exceptions = @embedFile("workbench-sub-layer-imports.txt");

/// Roots that register test files: the six layer roots that `zig build test`
/// runs, plus the specialized opt-in suites (cassettes, gallery qualification,
/// benchmarks, watcher, terminal and JSON). Every `*.test.zig` under `src` must
/// be reachable from one of them so a new suite cannot silently stop running.
const test_registration_roots = [_][]const u8{
    "src/base_tests.zig",
    "src/platform_tests.zig",
    "src/editor_core_tests.zig",
    "src/editor_tests.zig",
    "src/workbench_tests.zig",
    "src/tui_tests.zig",
    "src/extension_host_tests.zig",
    "src/oracle_tests.zig",
    "src/gallery_qualification_tests.zig",
    "src/json_tests.zig",
    "src/watcher_tests.zig",
    "src/terminal_tests.zig",
    "src/model_bench_tests.zig",
    "src/diff_bench_tests.zig",
    "src/tree_bench_tests.zig",
    "src/observable_bench_tests.zig",
    "src/search_bench_tests.zig",
};

/// Production sources reachable from `src/main.zig` that still belong to the
/// terminal workbench shell. Remove each entry with its ownership migration;
/// any new reachable `src/tui/` source is a regression.
const production_tui_exceptions = [_][]const u8{};

const Folder = enum {
    base,
    platform,
    editor,
    workbench,
    code,
    server,
    sessions,
};

const folder_names = std.meta.fieldNames(Folder);

const Counts = struct {
    production: u64 = 0,
    test_edges: u64 = 0,
};

fn folderOf(path: []const u8) ?Folder {
    const prefix = "src/vs/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const name = rest[0..end];
    inline for (folder_names, 0..) |candidate, index| {
        if (std.mem.eql(u8, name, candidate)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

/// The source-layer directions enforced by the checker.
fn allowsLayer(from: Folder, to: Folder) bool {
    if (from == to) return true;
    return switch (from) {
        .base => false,
        .platform => to == .base,
        .editor => to == .base or to == .platform,
        .workbench => to == .base or to == .platform or to == .editor,
        .sessions => to == .base or to == .platform or to == .editor or to == .workbench,
        .code, .server => to == .base or to == .platform or to == .workbench,
    };
}

/// Source and target are normalized repository paths from the import scanner.
fn allowsFolderImport(path: []const u8, target: []const u8) bool {
    const shared = std.mem.startsWith(u8, target, "src/support/");
    if (std.mem.startsWith(u8, path, "src/support/")) return shared;
    const from = folderOf(path) orelse return true;
    if (folderOf(target)) |to| return allowsLayer(from, to);
    if (std.mem.startsWith(u8, target, "src/vs/") or std.mem.startsWith(u8, target, "src/tui/")) return false;
    return switch (from) {
        .base, .platform, .editor => shared,
        .workbench, .code, .server, .sessions => true,
    };
}

test "top-level VS folder import directions" {
    const cases = [_]struct { from: Folder, allowed: []const Folder }{
        .{ .from = .base, .allowed = &.{.base} },
        .{ .from = .platform, .allowed = &.{ .base, .platform } },
        .{ .from = .editor, .allowed = &.{ .base, .platform, .editor } },
        .{ .from = .workbench, .allowed = &.{ .base, .platform, .editor, .workbench } },
        .{ .from = .code, .allowed = &.{ .base, .platform, .workbench, .code } },
        .{ .from = .server, .allowed = &.{ .base, .platform, .workbench, .server } },
        .{ .from = .sessions, .allowed = &.{ .base, .platform, .editor, .workbench, .sessions } },
    };
    try std.testing.expectEqual(folder_names.len, cases.len);
    for (cases) |case| {
        const path = try std.fmt.allocPrint(std.testing.allocator, "src/vs/{s}/source.zig", .{@tagName(case.from)});
        defer std.testing.allocator.free(path);
        inline for (folder_names, 0..) |name, index| {
            const to: Folder = @fromBackingInt(index);
            const target = "src/vs/" ++ name ++ "/target.zig";
            const allowed = std.mem.indexOfScalar(Folder, case.allowed, to) != null;
            try std.testing.expectEqual(allowed, allowsFolderImport(path, target));
        }
    }
}

test "lower layers cannot escape through other source folders or shared helpers" {
    inline for (.{ "src/vs/base/common/a.zig", "src/vs/base/test/common/a.test.zig", "src/vs/platform/common/a.zig", "src/vs/editor/common/a.zig" }) |path| {
        try std.testing.expect(allowsFolderImport(path, "src/support/regexp.zig"));
        inline for (.{ "src/tui/view.zig", "src/extensions/sample.zig", "src/main.zig", "src/vs/unknown/module.zig", "src/supportExtra/helper.zig" }) |target| {
            try std.testing.expect(!allowsFolderImport(path, target));
        }
    }
    try std.testing.expect(!allowsFolderImport("src/support/regexp.zig", "src/vs/editor/common/model.zig"));
    try std.testing.expect(allowsFolderImport("src/support/regexp.zig", "src/support/boundedArray.zig"));
}

const SubLayer = enum {
    editor_common,
    editor_browser,
    editor_contrib,
    editor_all,
    workbench_common,
    workbench_browser,
    workbench_services,
    workbench_contrib,
    workbench_api,
    workbench_common_main,
};

fn subLayerOf(path: []const u8) ?SubLayer {
    const prefix = "src/vs/";
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const rest = path[prefix.len..];
    if (std.mem.startsWith(u8, rest, "editor/")) {
        const tail = rest["editor/".len..];
        if (std.mem.eql(u8, tail, "editor.all.zig")) return .editor_all;
        const end = std.mem.indexOfScalar(u8, tail, '/') orelse return null;
        const name = tail[0..end];
        if (std.mem.eql(u8, name, "common")) return .editor_common;
        if (std.mem.eql(u8, name, "browser")) return .editor_browser;
        if (std.mem.eql(u8, name, "contrib")) return .editor_contrib;
        return null;
    }
    if (std.mem.startsWith(u8, rest, "workbench/")) {
        const tail = rest["workbench/".len..];
        if (std.mem.eql(u8, tail, "workbench.common.main.zig")) return .workbench_common_main;
        const end = std.mem.indexOfScalar(u8, tail, '/') orelse return null;
        const name = tail[0..end];
        if (std.mem.eql(u8, name, "common")) return .workbench_common;
        if (std.mem.eql(u8, name, "browser")) return .workbench_browser;
        if (std.mem.eql(u8, name, "services")) return .workbench_services;
        if (std.mem.eql(u8, name, "contrib")) return .workbench_contrib;
        if (std.mem.eql(u8, name, "api")) return .workbench_api;
        return null;
    }
    return null;
}

fn subLayerViolation(from: SubLayer, to: SubLayer) bool {
    return switch (from) {
        .editor_common => to == .editor_browser or to == .editor_all,
        .editor_browser => to == .editor_contrib or to == .editor_all,
        .editor_contrib => to == .editor_all,
        .workbench_common_main => to == .editor_contrib,
        .workbench_contrib => to == .workbench_api or to == .editor_all,
        .workbench_api => to == .editor_all,
        .workbench_common => to == .editor_all or to == .editor_browser or to == .editor_contrib or to == .workbench_browser or to == .workbench_contrib,
        .workbench_browser => to == .editor_contrib or to == .editor_all or to == .workbench_contrib or to == .workbench_common_main,
        .workbench_services => to == .editor_all or to == .editor_contrib or to == .workbench_contrib or to == .workbench_api,
        else => false,
    };
}

// These editor feature dependencies are present in the pinned workbench.
fn upstreamWorkbenchBrowserImport(path: []const u8, target: []const u8) bool {
    const eql = std.mem.eql;
    if (eql(u8, path, "src/vs/workbench/browser/parts/editor/editorStatus.zig")) {
        return eql(u8, target, "src/vs/editor/contrib/indentation/browser/indentation.zig") or
            eql(u8, target, "src/vs/editor/contrib/linesOperations/browser/linesOperations.zig");
    }
    return eql(u8, path, "src/vs/workbench/browser/parts/editor/breadcrumbsControl.zig") and
        eql(u8, target, "src/vs/editor/contrib/documentSymbols/browser/outlineModel.zig");
}

/// These owners use interfaces even when importing an implementation would
/// leave the source graph acyclic.
fn violatesImplementationBoundary(from: []const u8, to: []const u8) bool {
    const eql = std.mem.eql;
    const starts = std.mem.startsWith;
    const browser = "src/vs/editor/browser/";
    const common = "src/vs/editor/common/";
    const panes = "src/vs/workbench/browser/parts/editor/";
    const history = "src/vs/workbench/services/history/browser/historyService.zig";
    if (eql(u8, from, history)) return starts(u8, to, panes);
    if (eql(u8, to, history)) return eql(u8, from, panes ++ "editorPane.zig") or eql(u8, from, panes ++ "editorRestoration.zig");

    if (eql(u8, to, common ++ "model/textModel.zig")) {
        return eql(u8, from, common ++ "languages.zig") or eql(u8, from, common ++ "services/languageService.zig") or
            starts(u8, from, common ++ "languages/") or starts(u8, from, common ++ "tokens/");
    }
    if (eql(u8, from, browser ++ "editorBrowser.zig")) {
        return starts(u8, to, browser ++ "widget/codeEditor/") or starts(u8, to, browser ++ "widget/diffEditor/");
    }
    if (eql(u8, to, browser ++ "widget/codeEditor/codeEditorWidgetTerminal.zig") or eql(u8, to, browser ++ "widget/codeEditor/codeEditorWidget.zig")) {
        return eql(u8, from, browser ++ "editorExtensions.zig") or eql(u8, from, browser ++ "services/codeEditorService.zig") or
            eql(u8, from, browser ++ "view.zig") or starts(u8, from, browser ++ "viewParts/");
    }
    return false;
}

fn isTestPath(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, ".test.zig")) return true;
    return std.mem.indexOf(u8, path, "/test/") != null;
}

/// Tarjan's algorithm over the same resolved source imports checked above.
const DependencyGraph = struct {
    allocator: std.mem.Allocator,
    nodes: std.StringArrayHashMapUnmanaged(Node) = .empty,
    stack: std.ArrayList(usize) = .empty,
    next_index: usize = 0,

    const Node = struct {
        edges: std.ArrayList(usize) = .empty,
        index: ?usize = null,
        low: usize = 0,
        stacked: bool = false,
        component: usize = 0,
        size: usize = 0,
    };

    fn intern(self: *DependencyGraph, path: []const u8) !usize {
        if (self.nodes.getIndex(path)) |index| return index;
        const owned = try self.allocator.dupe(u8, path);
        try self.nodes.putNoClobber(self.allocator, owned, .{});
        return self.nodes.count() - 1;
    }

    fn addEdge(self: *DependencyGraph, from: usize, path: []const u8) !void {
        const to = try self.intern(path);
        const edges = &self.nodes.values()[from].edges;
        if (std.mem.indexOfScalar(usize, edges.items, to) == null) try edges.append(self.allocator, to);
    }

    fn visit(self: *DependencyGraph, id: usize) void {
        const nodes = self.nodes.values();
        const node = &nodes[id];
        node.index = self.next_index;
        node.low = self.next_index;
        self.next_index += 1;
        self.stack.appendAssumeCapacity(id);
        node.stacked = true;
        for (node.edges.items) |to| {
            if (nodes[to].index == null) {
                self.visit(to);
                node.low = @min(node.low, nodes[to].low);
            } else if (nodes[to].stacked) {
                node.low = @min(node.low, nodes[to].index.?);
            }
        }
        if (node.low != node.index.?) return;
        while (self.stack.pop()) |member| {
            nodes[member].stacked = false;
            nodes[member].component = id;
            node.size += 1;
            if (member == id) break;
        }
    }

    fn check(self: *DependencyGraph) !bool {
        try self.stack.ensureTotalCapacity(self.allocator, self.nodes.count());
        for (self.nodes.values(), 0..) |node, id| {
            if (node.index == null) self.visit(id);
        }
        var ok = true;
        for ([_][]const u8{
            "editor/browser/editorBrowser.zig",
            "editor/browser/editorExtensions.zig",
            "editor/browser/services/codeEditorService.zig",
            "editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig",
            "editor/browser/view.zig",
            "editor/browser/viewParts/margin/margin.zig",
            "editor/browser/viewParts/contentWidgets/contentWidgets.zig",
            "editor/browser/viewParts/editorScrollbar/editorScrollbar.zig",
            "editor/browser/viewParts/viewZones/viewZones.zig",
            "workbench/browser/parts/editor/editorPane.zig",
            "workbench/browser/parts/editor/editorPaneRegistry.zig",
            "workbench/browser/parts/editor/editorGroupView.zig",
            "workbench/browser/parts/editor/editorPart.zig",
            "workbench/browser/parts/editor/multiEditorTabsControl.zig",
            "workbench/browser/parts/editor/textEditor.zig",
            "workbench/services/history/browser/historyService.zig",
        }) |suffix| {
            const path = try std.mem.concat(self.allocator, u8, &.{ "src/vs/", suffix });
            const node = self.nodes.get(path) orelse return error.MissingCycleCheckTarget;
            if (self.nodes.values()[node.component].size == 1) continue;
            for (self.nodes.values(), self.nodes.keys()) |other, member| {
                if (other.component == node.component) std.log.err("dependency cycle containing {s}: {s}", .{ path, member });
            }
            ok = false;
        }
        const providers = self.nodes.get("src/vs/editor/common/languages.zig") orelse return error.MissingCycleCheckTarget;
        const model = self.nodes.get("src/vs/editor/common/model/textModel.zig") orelse return error.MissingCycleCheckTarget;
        if (providers.component == model.component) {
            std.log.err("language providers and the concrete TextModel form a dependency cycle", .{});
            ok = false;
        }
        const widget = self.nodes.get("src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig") orelse return error.MissingCycleCheckTarget;
        var browser_contributions: usize = 0;
        var editor_composition: usize = 0;
        for (self.nodes.values(), self.nodes.keys()) |node, from| {
            for (node.edges.items) |target| {
                const to = self.nodes.keys()[target];
                if (subLayerOf(from) == .workbench_browser and subLayerOf(to) == .editor_contrib) {
                    browser_contributions += 1;
                }
                if (std.mem.startsWith(u8, from, "src/vs/workbench/") and subLayerOf(to) == .editor_all) {
                    editor_composition += 1;
                    if (subLayerOf(from) != .workbench_common_main) {
                        std.log.err("editor composition import outside workbench.common.main: {s} -> {s}", .{ from, to });
                        ok = false;
                    }
                }
                if (violatesImplementationBoundary(from, to)) {
                    std.log.err("concrete implementation import: {s} -> {s}", .{ from, to });
                    ok = false;
                }
            }
        }
        if (editor_composition != 1) {
            std.log.err("expected one workbench import of editor.all, found {d}", .{editor_composition});
            ok = false;
        }
        std.debug.print("Distinct workbench imports: editor.all {d}, browser -> editor/contrib {d}. SCC sizes: languages {d}, TextModel {d}, code editor widget {d}.\n", .{
            editor_composition, browser_contributions, self.nodes.values()[providers.component].size, self.nodes.values()[model.component].size, self.nodes.values()[widget.component].size,
        });
        return ok;
    }
};

fn lineOf(source: []const u8, offset: usize) usize {
    return std.mem.count(u8, source[0..offset], "\n") + 1;
}

/// Views belong to the DOM/window pipeline. Portable code may read a presented
/// window through `Window.grid()`, but it must not name a framebuffer type,
/// mutate a frame, pass an explicit paint target, or call `paintFrame` outside
/// tests. Tokenizing keeps comments and string literals out of the check;
/// imports and aliases are covered because their declarations contain the same
/// forbidden identifiers.
fn checkFramebufferBoundary(path: []const u8, source: [:0]const u8, ok: *bool) void {
    if (!std.mem.startsWith(u8, path, "src/vs/") and !std.mem.startsWith(u8, path, "src/extensions/")) return;
    const is_test_file = isTestPath(path);
    const has_inline_tests = std.mem.indexOf(u8, source, "test ") != null;
    const standalone_preview = std.mem.startsWith(u8, path, "src/vs/editor/standalone/");
    const terminal_host = std.mem.startsWith(u8, path, "src/vs/workbench/electron-browser/");
    const vt_renderer = std.mem.eql(u8, path, "src/vs/workbench/contrib/terminal/browser/terminalRenderer.zig");
    const imports_ui = std.mem.indexOf(u8, source, "@import(\"ui\")") != null;
    var tokens = std.zig.Tokenizer.init(source);
    var inline_test = false;
    var test_braces: usize = 0;
    var previous_tag: std.zig.Token.Tag = .eof;
    var previous_ident: []const u8 = "";
    var pending: ?std.zig.Token = null;
    while (true) {
        const token = pending orelse tokens.next();
        pending = null;
        if (token.tag == .eof) break;
        const text = source[token.loc.start..token.loc.end];
        if (token.tag == .keyword_test) inline_test = true;
        if (token.tag == .l_brace and inline_test) test_braces += 1;
        if (token.tag == .r_brace and inline_test and test_braces != 0) {
            test_braces -= 1;
            if (test_braces == 0) inline_test = false;
        }

        const in_production = !is_test_file and !inline_test;
        var violation: ?[]const u8 = null;
        if (token.tag == .identifier) {
            if (std.mem.eql(u8, text, "CellGrid")) {
                violation = "framebuffer type CellGrid";
            } else if (std.mem.eql(u8, text, "Frame") and imports_ui) {
                violation = "framebuffer type Frame";
            } else if (std.mem.eql(u8, text, "paintInto") or
                std.mem.eql(u8, text, "paintElementInto") or
                std.mem.eql(u8, text, "presentMut"))
            {
                violation = "explicit framebuffer paint target";
            } else if (std.mem.eql(u8, text, "paintBar")) {
                violation = "retired direct terminal overlay API";
            } else if (in_production and !terminal_host and imports_ui and std.mem.eql(u8, text, "cell_border")) {
                violation = "terminal cell_border protocol access outside host";
            } else if (in_production and imports_ui and (std.mem.eql(u8, text, "box_tree") or std.mem.eql(u8, text, "BoxTree") or std.mem.eql(u8, text, "setAutoInvalidate"))) {
                violation = "internal layout BoxTree access outside ui.Window";
            } else if (in_production and imports_ui and !vt_renderer and (std.mem.eql(u8, text, "packColor") or std.mem.eql(u8, text, "unpackColor"))) {
                violation = "terminal packed cell color helper outside VT renderer";
            } else if (in_production and imports_ui and previous_tag == .period and std.mem.eql(u8, previous_ident, "cell") and std.mem.eql(u8, text, "PaintStyle")) {
                violation = "terminal cell PaintStyle outside ui/";
            } else if (std.mem.eql(u8, text, "paintFrame") and
                !is_test_file and !inline_test and !has_inline_tests and !standalone_preview)
            {
                violation = "view calls paintFrame instead of its owning window";
            } else if (std.mem.eql(u8, text, "frame") and previous_tag == .period) {
                const next = tokens.next();
                if (next.tag == .l_paren) {
                    violation = "mutable frame access";
                } else {
                    pending = next;
                }
            }
        }
        if (violation) |what| {
            std.log.err("framebuffer boundary: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), what });
            ok.* = false;
        }
        if (token.tag == .identifier) {
            previous_ident = text;
        } else if (token.tag != .period) {
            previous_ident = "";
        }
        previous_tag = token.tag;
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var allowed: std.StringHashMapUnmanaged(bool) = .empty;
    defer allowed.deinit(allocator);
    {
        var lines = std.mem.tokenizeAny(u8, exceptions, "\r\n");
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            try allowed.put(allocator, trimmed, false);
        }
    }

    var sub_allowed: std.StringHashMapUnmanaged(bool) = .empty;
    defer sub_allowed.deinit(allocator);
    {
        var lines = std.mem.tokenizeAny(u8, sub_layer_exceptions, "\r\n");
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            try sub_allowed.put(allocator, trimmed, false);
        }
    }

    var graph_arena = std.heap.ArenaAllocator.init(allocator);
    defer graph_arena.deinit();
    var graph = DependencyGraph{ .allocator = graph_arena.allocator() };

    var matrix: [folder_names.len][folder_names.len]Counts = undefined;
    for (&matrix) |*row| for (row) |*cell| {
        cell.* = .{};
    };
    var ok = true;
    var saw_shell = false;
    var test_files: std.ArrayList([]const u8) = .empty;
    defer {
        for (test_files.items) |path| allocator.free(path);
        test_files.deinit(allocator);
    }
    var root = try std.Io.Dir.cwd().openDir(init.io, "src", .{ .iterate = true });
    defer root.close(init.io);
    var walker = try root.walkSelectively(allocator);
    defer walker.deinit();
    while (try walker.next(init.io)) |entry| {
        if (entry.kind == .directory) {
            if (entry.basename[0] == '.') continue;
            try walker.enter(init.io, entry);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const is_test_file = std.mem.endsWith(u8, entry.basename, ".test.zig");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const temp = arena.allocator();
        const source = try entry.dir.readFileAllocOptions(init.io, entry.basename, temp, .unlimited, .of(u8), 0);
        const relative_path = try std.fmt.allocPrint(temp, "src/{s}", .{entry.path});
        const path = try temp.dupe(u8, relative_path);
        std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        if (is_test_file) {
            const registered_path = try allocator.dupe(u8, path["src/".len..]);
            errdefer allocator.free(registered_path);
            try test_files.append(allocator, registered_path);
        }
        const is_shell = std.mem.eql(u8, path, shell);
        const from = folderOf(path);
        const test_edge = isTestPath(path);
        if (is_shell) saw_shell = true;
        checkFramebufferBoundary(path, source, &ok);

        const graph_node = if (from != null and !test_edge and !std.mem.containsAtLeast(u8, path, 1, "/fixtures/")) try graph.intern(path) else null;
        var inline_test = false;
        var test_braces: usize = 0;
        var tokens = std.zig.Tokenizer.init(source);
        while (true) {
            const token = tokens.next();
            if (token.tag == .eof) break;
            if (is_shell and token.tag == .keyword_test) {
                std.log.err("inline test in portable Workbench; use an owner test path", .{});
                ok = false;
            }
            switch (token.tag) {
                .keyword_test => inline_test = true,
                .l_brace => if (inline_test) {
                    test_braces += 1;
                },
                .r_brace => if (inline_test and test_braces != 0) {
                    test_braces -= 1;
                    if (test_braces == 0) inline_test = false;
                },
                else => {},
            }
            if (token.tag != .builtin or !std.mem.eql(u8, source[token.loc.start..token.loc.end], "@import")) continue;
            if (tokens.next().tag != .l_paren) continue;
            const name = tokens.next();
            if (name.tag != .string_literal) continue;
            const imported = try std.zig.string_literal.parseAlloc(temp, source[name.loc.start..name.loc.end]);
            if (!std.mem.endsWith(u8, imported, ".zig")) continue;
            std.mem.replaceScalar(u8, imported, '\\', '/');
            const target = try std.fs.path.resolveAllocPosix(temp, &.{ std.fs.path.dirnamePosix(path) orelse ".", imported });
            const to = folderOf(target);
            if (graph_node) |id| {
                if (!inline_test and to != null and !isTestPath(target) and !std.mem.containsAtLeast(u8, target, 1, "/fixtures/")) try graph.addEdge(id, target);
            }
            if (!test_edge and !inline_test) {
                if (subLayerOf(path)) |from_layer| {
                    if (subLayerOf(target)) |to_layer| {
                        if (subLayerViolation(from_layer, to_layer) and !upstreamWorkbenchBrowserImport(path, target)) {
                            const sub_edge = try std.fmt.allocPrint(temp, "{s} -> {s}", .{ path, target });
                            if (sub_allowed.getPtr(sub_edge)) |found| {
                                found.* = true;
                            } else {
                                std.log.err("sub-layer import: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), sub_edge });
                                ok = false;
                            }
                        }
                    }
                }
            }
            if (from != null and to != null and from.? != to.?) {
                const counts = &matrix[@backingInt(from.?)][@backingInt(to.?)];
                if (test_edge or inline_test) {
                    counts.test_edges += 1;
                } else {
                    counts.production += 1;
                }
            }

            if (is_shell and (std.mem.startsWith(u8, target, "src/vs/workbench/contrib/") or std.mem.startsWith(u8, target, "src/vs/editor/contrib/") or std.mem.startsWith(u8, target, "src/extensions/"))) {
                std.log.err("feature import in portable Workbench: {s}", .{target});
                ok = false;
            }

            const edge = try std.fmt.allocPrint(temp, "{s} -> {s}", .{ path, target });
            if (!allowsFolderImport(path, target)) {
                std.log.err("forbidden folder import: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), target });
                ok = false;
            }
            if (allowed.getPtr(edge)) |found| {
                found.* = true;
                continue;
            }

            // The shell and the native window are composition points. Their
            // edges are listed explicitly in the exceptions file.
            if (std.mem.eql(u8, target, shell)) {
                std.log.err("unexpected composition import: {s}:{d}: {s}", .{ path, lineOf(source, token.loc.start), edge });
                ok = false;
                continue;
            }
        }
    }

    if (!try graph.check()) ok = false;

    // Every test file under `src` must be reachable from one of the test
    // roots. `zig build test` runs the layer roots instead of the monolithic
    // `src/tests.zig`; an unregistered suite would silently stop running.
    {
        var reachable: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var keys = reachable.keyIterator();
            while (keys.next()) |key| allocator.free(key.*);
            reachable.deinit(allocator);
        }
        try collectReachableFiles(allocator, init.io, &test_registration_roots, true, &reachable);
        for (test_files.items) |path| {
            const source_path = try std.fmt.allocPrint(allocator, "src/{s}", .{path});
            defer allocator.free(source_path);
            if (reachable.contains(source_path)) continue;
            std.log.err("test file is not registered in any test root: {s}", .{path});
            ok = false;
        }
    }

    // The executable entry point must not reach new terminal-shell sources.
    // Test blocks and test files are filtered out of this production graph.
    {
        var reachable: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var keys = reachable.keyIterator();
            while (keys.next()) |key| allocator.free(key.*);
            reachable.deinit(allocator);
        }
        try collectReachableFiles(allocator, init.io, &.{"src/main.zig"}, false, &reachable);
        var keys = reachable.keyIterator();
        while (keys.next()) |key| {
            const path = key.*;
            if (!std.mem.startsWith(u8, path, "src/tui/")) continue;
            var listed = false;
            for (production_tui_exceptions) |entry| {
                if (std.mem.eql(u8, path, entry)) {
                    listed = true;
                    break;
                }
            }
            if (!listed) {
                std.log.err("production dependency on src/tui: {s}", .{path});
                ok = false;
            }
        }
    }

    var sub_it = sub_allowed.iterator();
    var sub_remaining: usize = 0;
    while (sub_it.next()) |entry| {
        if (entry.value_ptr.*) {
            sub_remaining += 1;
            continue;
        }
        std.log.err("remove obsolete sub-layer exception: {s}", .{entry.key_ptr.*});
        ok = false;
    }

    var it = allowed.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.*) continue;
        std.log.err("remove obsolete exception: {s}", .{entry.key_ptr.*});
        ok = false;
    }

    std.debug.print("dependency matrix (production/test import edges)\n", .{});
    std.debug.print("{s:12}", .{"importer\\target"});
    for (folder_names) |name| std.debug.print("{s:>12}", .{name});
    std.debug.print("\n", .{});
    inline for (folder_names, 0..) |name, from_index| {
        std.debug.print("{s:12}", .{name});
        inline for (folder_names, 0..) |_, to_index| {
            const counts = matrix[from_index][to_index];
            var buffer: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{d}/{d}", .{ counts.production, counts.test_edges }) catch "?";
            std.debug.print("{s:>12}", .{text});
        }
        std.debug.print("\n", .{});
    }

    std.debug.print("sub-layer production exceptions: {d}\n", .{sub_remaining});
    if (!ok or !saw_shell) return error.WorkbenchBoundary;
}

/// Walks literal `@import("...zig")` edges from `roots` and records every
/// reachable `src/...` path.
fn collectReachableFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    roots: []const []const u8,
    include_inline_tests: bool,
    reachable: *std.StringHashMapUnmanaged(void),
) !void {
    // Queue entries alias the map keys, which the caller frees.
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(allocator);
    for (roots) |root| {
        const copy = try allocator.dupe(u8, root);
        try reachable.put(allocator, copy, {});
        try queue.append(allocator, copy);
    }
    var index: usize = 0;
    while (index < queue.items.len) : (index += 1) {
        const source_path = queue.items[index];
        const source = std.Io.Dir.cwd().readFileAllocOptions(io, source_path, allocator, .unlimited, .of(u8), 0) catch continue;
        defer allocator.free(source);
        var tokens = std.zig.Tokenizer.init(source);
        var inline_test = false;
        var test_braces: usize = 0;
        while (true) {
            const token = tokens.next();
            if (token.tag == .eof) break;
            if (!include_inline_tests) {
                if (token.tag == .keyword_test) inline_test = true;
                if (token.tag == .l_brace and inline_test) test_braces += 1;
                if (token.tag == .r_brace and inline_test and test_braces != 0) {
                    test_braces -= 1;
                    if (test_braces == 0) inline_test = false;
                }
                if (inline_test) continue;
            }
            if (token.tag != .builtin or !std.mem.eql(u8, source[token.loc.start..token.loc.end], "@import")) continue;
            if (tokens.next().tag != .l_paren) continue;
            const name = tokens.next();
            if (name.tag != .string_literal) continue;
            const imported = std.zig.string_literal.parseAlloc(allocator, source[name.loc.start..name.loc.end]) catch continue;
            defer allocator.free(imported);
            if (!std.mem.endsWith(u8, imported, ".zig")) continue;
            std.mem.replaceScalar(u8, imported, '\\', '/');
            const target = try std.fs.path.resolveAllocPosix(allocator, &.{ std.fs.path.dirnamePosix(source_path) orelse ".", imported });
            defer allocator.free(target);
            if (!std.mem.startsWith(u8, target, "src/")) continue;
            if (reachable.contains(target)) continue;
            const copy = try allocator.dupe(u8, target);
            try reachable.put(allocator, copy, {});
            try queue.append(allocator, copy);
        }
    }
}
