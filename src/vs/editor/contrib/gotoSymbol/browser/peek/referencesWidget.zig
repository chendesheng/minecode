// Port of the terminal definitions/references peek widget from
// `src/vs/editor/contrib/gotoSymbol/browser/peek/referencesWidget.ts`.
//
// Terminal adaptation: one embedded code editor shares the local model.
// The terminal surface lists each target with a source-line preview
// and navigates on click or Enter. It uses the shared `PeekViewWidget`/
// `ZoneWidget` chrome, so frame/header colors and closing follow upstream.
const std = @import("std");
const ui = @import("ui");
const std_uri = @import("../../../../../base/common/stdUri.zig");
const View = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
const Position = @import("../../../../common/core/position.zig").Position;
const LocationLink = @import("../../../../common/languages.zig").LocationLink;
const PeekViewWidget = @import("../../../peekView/browser/peekView.zig").PeekViewWidget;
const RenderInfo = @import("../../../../browser/editorBrowser.zig").IViewZone.RenderInfo;

pub const Entry = struct {
    link: LocationLink,
    label: []const u8,
    detail: []const u8 = "",
};

pub const Host = struct {
    context: *anyopaque,
    navigate: *const fn (context: *anyopaque, link: LocationLink) void,
};

pub const DefinitionsPeek = struct {
    allocator: std.mem.Allocator,
    view: *View,
    preview: @import("../../../../browser/widget/codeEditor/embeddedCodeEditorWidget.zig").EmbeddedCodeEditorWidget,
    host: Host,
    peek: PeekViewWidget = undefined,
    actions: [1]PeekViewWidget.Action = undefined,
    arena: std.heap.ArenaAllocator,
    entries: []const Entry = &.{},
    selected_index: usize = 0,

    pub fn create(allocator: std.mem.Allocator, view: *View, host: Host) !*DefinitionsPeek {
        const self = try allocator.create(DefinitionsPeek);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .view = view, .host = host, .arena = .init(allocator), .preview = try .init(view.editor, view.editor.screen_width, 1) };
        errdefer self.preview.deinit();
        errdefer self.arena.deinit();
        self.actions = .{.{
            .id = "closeDefinitionsPeek",
            .label = "Close",
            .glyph = "×",
            .context = self,
            .run = close,
        }};
        try self.peek.init(allocator, view, &self.actions, .{ .context = self, .layout = layoutBody, .remove = removeBody });
        errdefer self.peek.deinit();
        self.peek.style(self.peekColor("peekView.border", .{ 0, 122, 204 }));
        self.peek.setHeaderBackground(self.peekColor("peekViewTitle.background", .{ 37, 37, 38 }));
        return self;
    }

    pub fn deinit(self: *DefinitionsPeek) void {
        self.peek.zone.editor.setReferenceSearchVisible(false);
        self.peek.deinit();
        self.preview.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    /// Formats `links` against the view's current model (adding same-file
    /// source line previews) and opens the peek widget at `anchor`.
    pub fn showLinks(self: *DefinitionsPeek, anchor: Position, title: []const u8, links: []const LocationLink) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(self.allocator);
        const editor = self.preview.editor;
        const parent = self.preview.getParentEditor();
        try editor.setModel(if (parent.hasModel()) parent.document else null);
        for (links) |link| {
            const parsed = std.Uri.parse(link.uri) catch continue;
            const path = std_uri.path(parsed, a) catch link.uri;
            const label = std.fmt.allocPrint(a, "{s}:{d}:{d}", .{
                std.fs.path.basename(path),
                link.target_selection_range.startLineNumber,
                link.target_selection_range.startColumn,
            }) catch continue;
            var detail: []const u8 = "";
            if (editor.hasModel()) {
                const current = std_uri.resourceKey(a, editor.model.uri()) catch "";
                if (std.mem.eql(u8, current, link.uri)) {
                    const line = editor.model.getLineContent(link.target_selection_range.startLineNumber) catch null;
                    if (line) |content| {
                        defer content.deinit();
                        var value = content.items;
                        while (value.len > 0 and (value[value.len - 1] == '\n' or value[value.len - 1] == '\r')) value = value[0 .. value.len - 1];
                        detail = std.fmt.allocPrint(a, "{s}", .{value}) catch "";
                    }
                }
            }
            entries.append(self.allocator, .{ .link = link, .label = label, .detail = detail }) catch break;
        }
        try self.show(anchor, title, entries.items);
    }

    pub fn show(self: *DefinitionsPeek, anchor: Position, title: []const u8, entries: []const Entry) !void {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const copies = try a.alloc(Entry, entries.len);
        for (entries, 0..) |entry, index| {
            copies[index] = entry;
            copies[index].link.uri = try a.dupe(u8, entry.link.uri);
            copies[index].label = try a.dupe(u8, entry.label);
            copies[index].detail = try a.dupe(u8, entry.detail);
        }
        self.entries = copies;
        try self.select(0);
        try self.peek.setTitle(title, "");
        const height = @min(@max(entries.len * 2 + 1, 3), 12);
        try self.peek.show(anchor, height);
        self.peek.zone.editor.setReferenceSearchVisible(true);
    }

    fn close(context: *anyopaque) void {
        const self: *DefinitionsPeek = @ptrCast(@alignCast(context));
        self.hide();
    }

    pub fn hide(self: *DefinitionsPeek) void {
        self.peek.zone.hide();
        self.preview.editor.setModel(null) catch {};
        self.peek.zone.editor.setReferenceSearchVisible(false);
    }

    pub fn openSelected(self: *DefinitionsPeek) void {
        if (self.peek.zone.zone_id == null or self.selected_index >= self.entries.len) return;
        const link = self.entries[self.selected_index].link;
        const host = self.host;
        // Hiding removes focusable view nodes before opening the destination.
        self.hide();
        host.navigate(host.context, link);
    }

    fn removeBody(_: *anyopaque) void {}

    fn layoutBody(context: *anyopaque, body: *ui.Node, info: RenderInfo, height: usize) !void {
        const self: *DefinitionsPeek = @ptrCast(@alignCast(context));
        const doc = body.ownerDocument();
        body.clearChildren();
        try body.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 1 },
            .width = .{ .percent = 100 },
            .height = .{ .cells = @floatFromInt(height) },
            .background = self.peekColor("peekViewEditor.background", .{ 30, 30, 30 }),
            .overflow = .hidden,
        });
        var row_index: usize = 0;
        for (self.entries, 0..) |*entry, index| {
            if (row_index >= height) break;
            const row = try doc.createElement(.div);
            try row.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(row_index) },
                .width = .{ .cells = @floatFromInt(info.width) },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .overflow = .hidden,
            });
            row.setFocusable(true);
            const click = try doc.arena.allocator().create(ClickContext);
            click.* = .{ .owner = self, .index = index };
            _ = try row.addEventListener(.{ .context = click, .click = onEntryClick, .key_down = onEntryKey, .focus = onEntryFocus });
            _ = try body.appendChild(row);
            const label = try doc.createText(entry.label);
            try label.setStyle(.{ .color = self.peekColor("peekViewResult.fileForeground", .{ 255, 255, 255 }), .bold = true });
            _ = try row.appendChild(label);
            row_index += 1;
            if (entry.detail.len > 0 and row_index < height) {
                const detail_row = try doc.createElement(.div);
                try detail_row.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 2 },
                    .top = .{ .cells = @floatFromInt(row_index) },
                    .width = .{ .cells = @floatFromInt(info.width -| 2) },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .overflow = .hidden,
                });
                const detail = try doc.createText(entry.detail);
                try detail.setStyle(.{ .color = self.peekColor("peekViewEditor.matchHighlightBackground", .{ 120, 120, 120 }) });
                _ = try detail_row.appendChild(detail);
                _ = try body.appendChild(detail_row);
                row_index += 1;
            }
        }
    }

    const ClickContext = struct {
        owner: *DefinitionsPeek,
        index: usize,
    };

    fn peekColor(self: *DefinitionsPeek, id: []const u8, fallback: [3]u8) ui.Color {
        return @import("../../../../common/editorTheme.zig").resolveColor(self.view.themeColors(), id, fallback);
    }

    fn select(self: *DefinitionsPeek, index: usize) !void {
        self.selected_index = index;
        if (index >= self.entries.len) return;
        const link = self.entries[index].link;
        const parent = self.preview.getParentEditor();
        if (!parent.hasModel()) return self.preview.editor.setModel(null);
        const key = try std_uri.resourceKey(self.allocator, parent.model.uri());
        defer self.allocator.free(key);
        if (!std.mem.eql(u8, link.uri, key)) return self.preview.editor.setModel(null);
        try self.preview.editor.setModel(parent.document);
        try self.preview.editor.setPosition(link.target_selection_range.getStartPosition());
    }

    fn onEntryFocus(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const click: *ClickContext = @ptrCast(@alignCast(context orelse return));
        click.owner.select(click.index) catch {};
    }

    fn onEntryClick(context: ?*anyopaque, _: *ui.MouseEvent) void {
        navigate(context);
    }

    fn onEntryKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.key == .enter) {
            event.preventDefault();
            navigate(context);
        }
    }

    fn navigate(context: ?*anyopaque) void {
        const click: *ClickContext = @ptrCast(@alignCast(context orelse return));
        click.owner.selected_index = click.index;
        click.owner.openSelected();
    }
};
