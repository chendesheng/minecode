// Port of the portable control behavior of
// `src/vs/workbench/browser/parts/editor/breadcrumbsControl.ts`.
//
// The browser control owns a `BreadcrumbsWidget`, builds `FileItem`/
// `OutlineItem` instances from the model, opens a tree picker on select and
// handles the upstream focus/navigation commands. The terminal control keeps
// that split: it builds items from `BreadcrumbsModel`, drives the cell widget,
// and owns the anchored picker through the group control collection. Resource
// opening and native focus are supplied by the host.
//
// Not ported here (documented in README/docs/terminal-ui.md): drag data, hover
// tooltips and browser-only context-view geometry. The editor-type dropdown
// uses the right-aligned cell button and context menu; the picker uses the
// terminal cell geometry and the ported async data tree.
//
// `update()` is called when the active editor/group changes or settings are
// reloaded. Focus/selection reset on update, matching upstream's new widget
// model lifecycle.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const theme_colors_mod = @import("../../themeColors.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");

const GroupIdentifier = @import("../../../common/editor.zig").GroupIdentifier;
const WorkspaceContextService = @import("../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;
const outline_mod = @import("../../../services/outline/browser/outline.zig");
const OutlineEditor = outline_mod.OutlineEditor;
const IOutline = outline_mod.IOutline;
const outline_service_mod = @import("../../../services/outline/browser/outlineService.zig");
const OutlineService = outline_service_mod.OutlineService;
const model_mod = @import("breadcrumbsModel.zig");
const BreadcrumbsModel = model_mod.BreadcrumbsModel;
const FileElement = model_mod.FileElement;
const OutlineElement2 = model_mod.OutlineElement2;
const Element = model_mod.Element;
const FileKind = @import("../../../../platform/files/common/files.zig").FileKind;
const breadcrumbs = @import("breadcrumbs.zig");
const Settings = breadcrumbs.Settings;
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const keys = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const widget_mod = @import("../../../../base/browser/ui/breadcrumbs/breadcrumbsWidget.zig");
const BreadcrumbsWidget = widget_mod.BreadcrumbsWidget;
const Item = widget_mod.Item;
const ItemKind = widget_mod.ItemKind;
const file_icon_mod = @import("../../../services/themes/browser/fileIconThemeData.zig");
const picker_mod = @import("breadcrumbsPicker.zig");
const editor_type_picker = @import("editorTypePicker.zig");
const resolver_common = @import("../../../services/editor/common/editorResolverService.zig");
const IEditorResolverService = resolver_common.IEditorResolverService;
const context_menus = @import("../../../../platform/contextview/browser/contextMenuService.zig");
const list_service = @import("../../../../platform/list/browser/listService.zig");
const Capabilities = @import("../../../common/editor.zig").EditorInputCapabilities;

pub const SelectMode = enum { pick, reveal };

/// Geometry of the breadcrumb item that opened the picker. Upstream anchors
/// the context view to the item node and, for a mouse click, points the arrow
/// at the cursor within that item.
pub const Anchor = picker_mod.Anchor;

pub const Selection = union(enum) {
    file: *const FileElement,
    outline: OutlineElement2,
};

pub const Host = struct {
    context: *anyopaque,
    active_resource: *const fn (context: *anyopaque) ?[]const u8,
    active_language: *const fn (context: *anyopaque) []const u8,
    outline_editor: *const fn (context: *anyopaque) ?OutlineEditor,
    file_icon: *const fn (context: *anyopaque) ?file_icon_mod.Icon,
    symbol_icon: *const fn (context: *anyopaque, kind: ?u32) []const u8,
    open_element: *const fn (context: *anyopaque, selection: Selection, mode: SelectMode, anchor: Anchor) anyerror!void,
    reveal_element: *const fn (context: *anyopaque, outline: *IOutline, element: *anyopaque) anyerror!void,
    request_render: *const fn (context: *anyopaque) void,
    focus_editor: *const fn (context: *anyopaque) void,
    activate_group: ?*const fn (*anyopaque, bool) void = null,
    active_editor_info: ?*const fn (context: *anyopaque) ?editor_type_picker.ActiveEditorInfo = null,
    open_editor_type_picker: ?*const fn (context: *anyopaque, anchor_x: usize, opening_press: bool) anyerror!void = null,
};

const base_background = ui.cell.PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 204, .g = 204, .b = 204 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_inactive_background = ui.cell.PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 150, .g = 150, .b = 150 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_focused_style = ui.cell.PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 255, .g = 255, .b = 255 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_focused_selected_style = ui.cell.PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 255, .g = 255, .b = 255 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_hovered_style = ui.cell.PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 255, .g = 255, .b = 255 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_separator_style = ui.cell.PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 204, .g = 204, .b = 204 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_icon_style = ui.cell.PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 180, .g = 180, .b = 180 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};

pub const BreadcrumbsControl = struct {
    allocator: Allocator,
    host: Host,
    workspace: *WorkspaceContextService,
    configuration: ?*ConfigurationService,
    outline_service: ?*OutlineService,
    settings: Settings,
    model: ?*BreadcrumbsModel = null,
    model_listener: ?@import("../../../../base/common/event.zig").Emitter(void).ListenerId = null,
    widget: BreadcrumbsWidget,
    visible: bool = false,
    focused: bool = false,
    dom_focused: bool = false,
    group_id: GroupIdentifier = 0,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    /// Retained DOM row under the group title node. The document owns it.
    dom_row: ?*ui.Node = null,
    editor_resolver: ?IEditorResolverService = null,
    show_editor_type_picker: bool = true,
    editor_type_label: ?[]u8 = null,
    editor_type_hit: ?struct { start: usize, end: usize } = null,
    editor_type_hovered: bool = false,

    pub fn init(
        allocator: Allocator,
        host: Host,
        workspace: *WorkspaceContextService,
        configuration: ?*ConfigurationService,
        outline_service: ?*OutlineService,
    ) !*BreadcrumbsControl {
        const self = try allocator.create(BreadcrumbsControl);
        self.* = .{
            .allocator = allocator,
            .host = host,
            .workspace = workspace,
            .configuration = configuration,
            .outline_service = outline_service,
            .settings = Settings.load(configuration),
            .widget = BreadcrumbsWidget.init(allocator),
        };
        errdefer self.deinit();
        try self.update();
        return self;
    }

    pub fn deinit(self: *BreadcrumbsControl) void {
        self.disposeModel();
        self.clearEditorTypeLabel();
        if (self.dom_row) |row| {
            row.remove();
            row.release();
        }
        self.dom_row = null;
        self.widget.deinit();
        self.allocator.destroy(self);
    }

    fn clearEditorTypeLabel(self: *BreadcrumbsControl) void {
        if (self.editor_type_label) |label| {
            self.allocator.free(label);
            self.editor_type_label = null;
        }
        self.editor_type_hit = null;
        self.editor_type_hovered = false;
    }

    pub fn updateEditorTypeControl(self: *BreadcrumbsControl) !void {
        if (self.editor_type_label) |label| {
            self.allocator.free(label);
            self.editor_type_label = null;
        }
        if (!self.visible or !self.show_editor_type_picker or !self.settings.show_editor_type) {
            self.editor_type_hit = null;
            self.editor_type_hovered = false;
            return;
        }
        const resolver = self.editor_resolver orelse {
            self.editor_type_hit = null;
            self.editor_type_hovered = false;
            return;
        };
        const get_info = self.host.active_editor_info orelse {
            self.editor_type_hit = null;
            self.editor_type_hovered = false;
            return;
        };
        const info = get_info(self.host.context);

        var hidden_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer hidden_arena.deinit();
        const hidden = readHiddenEditorTypes(hidden_arena.allocator(), self.configuration);

        var available = (try editor_type_picker.getAvailableEditorTypes(self.allocator, info, resolver, hidden)) orelse {
            self.editor_type_hit = null;
            self.editor_type_hovered = false;
            return;
        };
        defer available.deinit();

        const label: []const u8 = for (available.editors) |editor| {
            if (std.mem.eql(u8, editor.id, available.current_id)) {
                break editor_type_picker.editorTypeDisplayLabel(editor, available.is_diff_editor);
            }
        } else available.current_id;
        self.editor_type_label = try self.allocator.dupe(u8, label);
    }

    pub fn setGroup(self: *BreadcrumbsControl, group: GroupIdentifier) void {
        self.group_id = group;
    }

    pub fn isVisible(self: *const BreadcrumbsControl) bool {
        return self.visible;
    }

    pub fn isFocused(self: *const BreadcrumbsControl) bool {
        return self.focused;
    }

    pub fn setFocused(self: *BreadcrumbsControl, focused: bool) void {
        // Match DOM FocusTracker transitions. Focusing the editor at startup
        // must not blur an unfocused bar and cancel its pending revealLast.
        if (self.focused == focused) {
            if (focused) {
                if (self.dom_row) |row| _ = row.focus();
            }
            return;
        }
        self.focused = focused;
        if (!focused) {
            self.widget.setFocused(null);
            self.widget.setSelection(null);
        }
        if (self.dom_row) |row| {
            if (focused) {
                _ = row.focus();
            } else row.blur();
        } else self.widget.emitFocusChanged(focused) catch {};
    }

    pub fn setSettings(self: *BreadcrumbsControl, settings: Settings) !void {
        const was_visible = self.visible;
        self.settings = settings;
        if (settings.enabled) {
            if (self.model) |model| try model.setSettings(settings);
        }
        try self.update();
        if (was_visible != self.visible) self.host.request_render(self.host.context);
    }

    pub fn update(self: *BreadcrumbsControl) !void {
        if (!self.settings.enabled) {
            self.disposeModel();
            self.clearEditorTypeLabel();
            self.visible = false;
            return;
        }
        const resource = self.host.active_resource(self.host.context) orelse {
            self.disposeModel();
            self.clearEditorTypeLabel();
            self.visible = false;
            return;
        };

        const needs_model = self.model == null or !std.mem.eql(u8, self.model.?.resource, resource);
        if (needs_model) {
            self.disposeModel();
            const model = try BreadcrumbsModel.init(
                self.allocator,
                resource,
                self.workspace,
                self.settings,
                self.outline_service,
                self.host.outline_editor(self.host.context),
            );
            self.model = model;
            self.model_listener = try model.on_did_update.listen(self, onModelUpdated);
        } else if (self.model) |model| {
            try model.setSettings(self.settings);
        }

        try self.rebuildItems();
        self.visible = true;
        try self.updateEditorTypeControl();
    }

    pub fn rebuildItems(self: *BreadcrumbsControl) !void {
        const model = self.model orelse {
            try self.widget.setItems(&.{});
            self.widget.setEnabled(false);
            return;
        };
        var items = std.array_list.Managed(Item).init(self.allocator);
        defer items.deinit();
        for (model.getElements()) |element| {
            switch (element) {
                .file => |file| {
                    const label = if (file.label) |value| value else basenameAny(file.path);
                    const is_file = file.kind == .FILE;
                    var icon: widget_mod.Icon = .none;
                    if (self.settings.icons and is_file) {
                        if (self.host.file_icon(self.host.context)) |file_icon| {
                            icon = .{ .glyph = .{
                                .codepoint = file_icon.glyph,
                                .color = file_icon.color,
                            } };
                        }
                    }
                    try items.append(.{
                        .label = label,
                        .kind = if (is_file) .file else .folder,
                        .icon = icon,
                    });
                },
                .outline => |outline| {
                    try items.append(.{
                        .label = outline.label,
                        .kind = if (outline.placeholder) .placeholder else .symbol,
                        .icon = if (self.settings.icons and !outline.placeholder)
                            .{ .text = @import("../../../../editor/common/languages.zig").SymbolKinds.terminalGlyphWith(outline.symbol_kind orelse 0, if (self.theme) |palette| palette.icons else null) }
                        else
                            .none,
                    });
                },
            }
        }
        try self.widget.setItems(items.items);
        self.widget.setEnabled(items.items.len > 0);
        if (self.focused) self.widget.setFocused(items.items.len -| 1) else self.widget.revealLast();
    }

    pub fn setThemeColors(self: *BreadcrumbsControl, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
    }

    /// Recomputes the item list without rebuilding the outline model or
    /// emitting `on_did_update`. The workbench calls this after a cursor move
    /// so the symbol chain follows the active element, matching upstream's
    /// `onDidChangeCursorPosition` refresh.
    pub fn refreshElements(self: *BreadcrumbsControl) !void {
        const model = self.model orelse return;
        try model.refreshElements();
        try self.rebuildItems();
        self.host.request_render(self.host.context);
    }

    /// Builds the breadcrumb row under the group title node. `top` is the row
    /// offset inside the title; `x` remains the absolute viewport column so
    /// the widget's hit rectangles match the host mouse coordinates.
    pub fn drawDom(
        self: *BreadcrumbsControl,
        doc: *ui.Document,
        title: *ui.Node,
        top: usize,
        x: usize,
        width: usize,
        active_group: bool,
    ) !void {
        var background = base_background;
        var inactive_background = base_inactive_background;
        var focused_style = base_focused_style;
        var focused_selected_style = base_focused_selected_style;
        var hovered_style = base_hovered_style;
        var separator_style = base_separator_style;
        var icon_style = base_icon_style;
        if (self.theme) |colors| {
            background = .{
                .fg = ui.cell.packColor(colors.color("breadcrumb.foreground", .{ 204, 204, 204 })),
                .bg = ui.cell.packColor(colors.color("breadcrumb.background", .{ 37, 37, 38 })),
            };
            inactive_background = .{
                .fg = ui.cell.packColor(colors.color("descriptionForeground", .{ 150, 150, 150 })),
                .bg = ui.cell.packColor(colors.color("breadcrumb.background", .{ 37, 37, 38 })),
            };
            focused_style = .{
                .fg = ui.cell.packColor(colors.color("breadcrumb.focusForeground", .{ 255, 255, 255 })),
                .bg = ui.cell.packColor(colors.color("breadcrumb.background", .{ 37, 37, 38 })),
            };
            focused_selected_style = .{
                .fg = ui.cell.packColor(colors.color("breadcrumb.activeSelectionForeground", .{ 255, 255, 255 })),
                .bg = ui.cell.packColor(colors.color("breadcrumb.background", .{ 37, 37, 38 })),
            };
            hovered_style = .{
                .fg = ui.cell.packColor(colors.color("breadcrumb.focusForeground", .{ 255, 255, 255 })),
                .bg = ui.cell.packColor(colors.color("breadcrumb.background", .{ 37, 37, 38 })),
            };
            separator_style = .{
                .fg = ui.cell.packColor(colors.color("breadcrumb.foreground", .{ 204, 204, 204 })),
                .bg = ui.cell.packColor(colors.color("breadcrumb.background", .{ 37, 37, 38 })),
            };
            icon_style = .{
                .fg = ui.cell.packColor(colors.color("symbolIcon.fileForeground", .{ 180, 180, 180 })),
                .bg = ui.cell.packColor(colors.color("breadcrumb.background", .{ 37, 37, 38 })),
            };
        }
        const base = if (active_group) background else inactive_background;
        const style = widget_mod.Style{
            .background = base,
            .item = base,
            .focused = if (active_group) focused_style else inactive_background,
            .focused_selected = if (active_group) focused_selected_style else inactive_background,
            .hovered = if (active_group) hovered_style else inactive_background,
            .separator = separator_style,
            .separator_text = if (self.theme) |colors|
                colors.icon(icon_presentation.codicon(codicons.Codicon.chevronRight, " > "))
            else
                " > ",
            .icon = icon_style,
        };
        if (self.dom_row == null) {
            const row = try title.appendChild(try doc.createElement(.div));
            errdefer row.remove();
            row.setFocusable(true);
            try row.setTabIndex(-1);
            try row.addEventListener(.{ .context = self, .focus = onDomFocus, .blur = onDomBlur, .mouse_down = onMouse, .mouse_move = onMouse, .mouse_leave = onMouseLeave, .wheel = onMouse });
            self.dom_row = row.retain();
            // focusAndSelect can focus its picker before the first title
            // layout. Only complete a pending bar focus if nothing else
            // has taken DOM focus in the meantime.
            if (self.focused and doc.focusedElement() == null) _ = row.focus();
        }
        const row = self.dom_row.?;
        if (row.parent != title) _ = try title.appendChild(row);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(top) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .background = ui.cell.unpackColor(base.bg),
        });
        row.clearChildren();
        self.editor_type_hit = null;
        if (self.editor_type_label) |label| {
            const chevron = if (self.theme) |colors|
                colors.icon(icon_presentation.codicon(codicons.Codicon.chevronDown, "⌄"))
            else
                "⌄";
            const chevron_w = widget_mod.textWidth(chevron);
            const overhead: usize = 3 + chevron_w; // " " + label + " " + chevron + " "
            const max_button_w = @min(width, @max(@as(usize, 4), (width * 40) / 100));
            if (max_button_w > overhead) {
                const full_w = widget_mod.textWidth(label);
                const button_w = @min(max_button_w, overhead + full_w);
                const breadcrumbs_w = width -| button_w;
                try self.widget.drawDom(doc, row, x, breadcrumbs_w, style, self.focused);
                self.editor_type_hit = .{ .start = x + breadcrumbs_w, .end = x + breadcrumbs_w + button_w };

                const btn_color = if (self.editor_type_hovered and active_group) focused_style.fg else base.fg;
                const btn = try doc.createElement(.div);
                try btn.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(breadcrumbs_w) },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = @floatFromInt(button_w) },
                    .height = .{ .cells = 1 },
                    .display = .flex,
                    .align_items = .center,
                    .white_space = .pre,
                    .overflow = .hidden,
                    .background = ui.cell.unpackColor(base.bg),
                    .pointer = .pointer,
                });
                // " " + label + " " + chevron + ": only the label clips; the
                // chevron stays visible at the right edge.
                const lead = try doc.createText(" ");
                try lead.setStyle(.{ .color = ui.cell.unpackColor(btn_color) });
                _ = try btn.appendChild(lead);
                const label_w = button_w - overhead;
                if (label_w > 0) {
                    const label_line = try doc.createElement(.span);
                    try label_line.setStyle(.{
                        .width = .{ .cells = @floatFromInt(label_w) },
                        .height = .{ .cells = 1 },
                        .white_space = .pre,
                        .overflow = .hidden,
                        .text_overflow = .ellipsis,
                        .color = ui.cell.unpackColor(btn_color),
                    });
                    _ = try label_line.appendChild(try doc.createText(label));
                    _ = try btn.appendChild(label_line);
                }
                const suffix = try std.fmt.allocPrint(self.allocator, " {s} ", .{chevron});
                defer self.allocator.free(suffix);
                const tail = try doc.createText(suffix);
                try tail.setStyle(.{ .color = ui.cell.unpackColor(btn_color) });
                _ = try btn.appendChild(tail);
                _ = try row.appendChild(btn);
                return;
            }
        }
        try self.widget.drawDom(doc, row, x, width, style, self.focused);
    }

    fn onDomFocus(ctx: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *BreadcrumbsControl = @ptrCast(@alignCast(ctx.?));
        self.dom_focused = true;
        self.widget.emitFocusChanged(true) catch {};
    }

    fn onDomBlur(ctx: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *BreadcrumbsControl = @ptrCast(@alignCast(ctx.?));
        self.dom_focused = false;
        self.widget.emitFocusChanged(false) catch {};
    }

    fn onMouseLeave(ctx: ?*anyopaque, _: *ui.MouseEvent) void {
        const self: *BreadcrumbsControl = @ptrCast(@alignCast(ctx.?));
        self.clearHover();
    }

    fn onMouse(ctx: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *BreadcrumbsControl = @ptrCast(@alignCast(ctx.?));
        event.preventDefault();
        event.stopPropagation();
        switch (event.kind) {
            .wheel => {
                _ = self.handleWheel(event);
            },
            .move => self.hover(event.x),
            .down => {
                const editor_type = event.button == .left and self.hitEditorTypeAt(event.x);
                if (self.host.activate_group) |activate| activate(self.host.context, !editor_type);
                if (editor_type) {
                    _ = self.clickEditorType(event.x, true) catch false;
                    return;
                }
                self.setFocused(true);
                _ = self.click(event.x) catch false;
            },
            else => {},
        }
    }

    pub fn handleWheel(self: *BreadcrumbsControl, event: *const ui.MouseEvent) bool {
        if (self.hitEditorTypeAt(event.x)) return false;
        if (!self.widget.scrollBy(event.delta_x, event.delta_y)) return false;
        self.host.request_render(self.host.context);
        return true;
    }

    pub fn hitAt(self: *const BreadcrumbsControl, x: usize) ?usize {
        return self.widget.hitAt(x);
    }

    pub fn hitEditorTypeAt(self: *const BreadcrumbsControl, x: usize) bool {
        const hit = self.editor_type_hit orelse return false;
        return x >= hit.start and x < hit.end;
    }

    pub fn isHoveredItem(self: *const BreadcrumbsControl, x: usize) bool {
        return self.hitAt(x) != null or self.hitEditorTypeAt(x);
    }

    pub fn hover(self: *BreadcrumbsControl, x: usize) void {
        const next_editor_type = self.hitEditorTypeAt(x);
        const next_item = if (next_editor_type) null else self.widget.hitAt(x);
        if (next_item == self.widget.hovered and next_editor_type == self.editor_type_hovered) return;
        self.widget.hovered = next_item;
        self.editor_type_hovered = next_editor_type;
        self.host.request_render(self.host.context);
    }

    pub fn clearHover(self: *BreadcrumbsControl) void {
        if (self.widget.hovered == null and !self.editor_type_hovered) return;
        self.widget.hovered = null;
        self.editor_type_hovered = false;
        self.host.request_render(self.host.context);
    }

    pub fn clickEditorType(self: *BreadcrumbsControl, x: usize, opening_press: bool) !bool {
        if (!self.hitEditorTypeAt(x)) return false;
        const open_fn = self.host.open_editor_type_picker orelse return false;
        const hit = self.editor_type_hit.?;
        try open_fn(self.host.context, hit.start, opening_press);
        return true;
    }

    pub fn click(self: *BreadcrumbsControl, x: usize) !bool {
        const index = self.widget.hitAt(x) orelse return false;
        return self.activateIndex(index, .pick, self.anchorFor(index, x));
    }

    pub fn selectIndex(self: *BreadcrumbsControl, index: usize) !bool {
        return self.activateIndex(index, .pick, self.anchorFor(index, null));
    }

    fn anchorFor(self: *const BreadcrumbsControl, index: usize, cursor: ?usize) Anchor {
        const start = self.widget.hitStart(index) orelse 0;
        return .{
            .start = start,
            .end = self.widget.hitEnd(index) orelse start,
            .cursor = cursor,
        };
    }

    fn activateIndex(self: *BreadcrumbsControl, index: usize, mode: SelectMode, anchor: Anchor) !bool {
        const model = self.model orelse return false;
        const elements = model.getElements();
        if (index >= elements.len) return false;
        try self.widget.selectItem(index);
        const selection: Selection = switch (elements[index]) {
            .file => |file| .{ .file = file },
            .outline => |outline| .{ .outline = outline },
        };
        try self.host.open_element(self.host.context, selection, mode, anchor);
        return true;
    }

    pub fn focusAndSelect(self: *BreadcrumbsControl) bool {
        const count = self.widget.itemCount();
        if (count == 0) return false;
        self.setFocused(true);
        self.widget.setSelection(count - 1);
        self.widget.emitFocus(count - 1) catch {};
        self.host.request_render(self.host.context);
        return true;
    }

    pub fn focusNext(self: *BreadcrumbsControl) void {
        if (!self.focused) return;
        if (self.widget.getFocused() == null) self.widget.setFocused(0);
        self.widget.focusNext();
        if (self.widget.getFocused()) |index| self.widget.emitFocus(index) catch {};
        self.host.request_render(self.host.context);
    }

    pub fn focusPrevious(self: *BreadcrumbsControl) void {
        if (!self.focused) return;
        if (self.widget.getFocused() == null) self.widget.setFocused(0);
        self.widget.focusPrev();
        if (self.widget.getFocused()) |index| self.widget.emitFocus(index) catch {};
        self.host.request_render(self.host.context);
    }

    pub fn selectFocused(self: *BreadcrumbsControl) !bool {
        const index = self.widget.getFocused() orelse return false;
        return self.selectIndex(index);
    }

    pub fn revealFocused(self: *BreadcrumbsControl) !bool {
        const index = self.widget.getFocused() orelse return false;
        const model = self.model orelse return false;
        const elements = model.getElements();
        if (index >= elements.len) return false;
        switch (elements[index]) {
            .outline => |outline| if (outline.placeholder) return self.selectIndex(index) else try self.host.reveal_element(self.host.context, outline.outline, outline.element),
            else => return self.activateIndex(index, .reveal, self.anchorFor(index, null)),
        }
        return true;
    }

    pub fn escapeFocus(self: *BreadcrumbsControl) bool {
        if (!self.focused) return false;
        self.setFocused(false);
        self.host.focus_editor(self.host.context);
        return true;
    }

    fn disposeModel(self: *BreadcrumbsControl) void {
        if (self.model) |model| {
            if (self.model_listener) |id| model.on_did_update.unlisten(id);
            self.model_listener = null;
            model.deinit();
            self.model = null;
        }
    }

    fn onModelUpdated(_: void, self: *BreadcrumbsControl) anyerror!void {
        try self.rebuildItems();
        self.host.request_render(self.host.context);
    }
};

fn readHiddenEditorTypes(arena: Allocator, configuration: ?*ConfigurationService) []const []const u8 {
    const config = configuration orelse return &.{};
    const value = config.getValue(resolver_common.hidden_editor_types_setting_id, .{}) orelse return &.{};
    if (value.* != .array) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |item| {
        if (item == .string) {
            list.append(arena, item.string) catch return &.{};
        }
    }
    return list.toOwnedSlice(arena) catch &.{};
}

fn optionalStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn basenameAny(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    var index = end;
    while (index > 0) : (index -= 1) {
        if (path[index - 1] == '/' or path[index - 1] == '\\') return path[index..end];
    }
    return path[0..end];
}

const Tab = @import("editorPane.zig").Tab;
const GroupPane = @import("editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("editorPart.zig").EditorPart(GroupPane);
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const configuration_types = @import("../../../../platform/configuration/common/configuration.zig");

/// Zig composition of the per-group BreadcrumbsControlFactory instances.
/// The group pane's mounted-editor event replaces the browser editor-pane
/// transition. Configuration and group lifetime events own control creation;
/// rendering only looks up an already-created control.
pub const BreadcrumbsControlCollection = struct {
    allocator: Allocator,
    part: *EditorPart,
    workspace: *WorkspaceContextService,
    configuration: ?*ConfigurationService = null,
    configuration_listener: ?usize = null,
    outline_service: *OutlineService,
    theme: ?*const theme_colors_mod.ThemeColors = null,
    settings: Settings,
    service: breadcrumbs.BreadcrumbsService,
    factories: std.AutoHashMapUnmanaged(GroupIdentifier, *BreadcrumbsControlFactory) = .empty,
    io: std.Io,
    picker_arena: std.heap.ArenaAllocator,
    picker: ?*picker_mod.Picker = null,
    add_listener: ?usize = null,
    remove_listener: ?usize = null,
    editor_reg_listener: ?usize = null,
    suspended: bool = false,
    ui_window: ?*ui.Window = null,
    cursor_provider: ?ui.Window.CursorRegistration = null,
    host: CollectionHost,
    active_editor: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    context_keys: ?struct {
        possible: contextkey.IContextKey,
        visible: contextkey.IContextKey,
        active: contextkey.IContextKey,
    } = null,

    // The terminal document shares a window scope. Publish the keys for
    // the active group on editor, control and picker transitions.
    pub fn bindContextKeys(self: *BreadcrumbsControlCollection, service: contextkey.IContextKeyService) !void {
        const possible = try service.createKey("breadcrumbsPossible", .{ .boolean = false });
        errdefer possible.dispose();
        const visible = try service.createKey("breadcrumbsVisible", .{ .boolean = false });
        errdefer visible.dispose();
        const active = try service.createKey("breadcrumbsActive", .{ .boolean = false });
        errdefer active.dispose();
        self.active_editor = try self.part.service.on_did_active_editor_change.listenSignal(self, onActiveEditor);
        self.context_keys = .{ .possible = possible, .visible = visible, .active = active };
        self.updateContext();
    }

    fn onActiveEditor(self: *BreadcrumbsControlCollection) !void {
        self.updateContext();
    }

    fn updateContext(self: *BreadcrumbsControlCollection) void {
        const context = self.context_keys orelse return;
        const control = if (self.suspended) null else self.activeControl();
        context.possible.set(.{ .boolean = control != null });
        context.visible.set(.{ .boolean = control != null });
        context.active.set(.{ .boolean = if (control) |bar| (if (bar.dom_row == null) bar.isFocused() else bar.dom_focused) or self.pickerVisible() else false });
    }

    pub const CollectionHost = struct {
        context: *anyopaque,
        file_icon_theme: *const fn (*anyopaque) file_icon_mod.FileIconThemeData,
        open_file: *const fn (*anyopaque, []const u8) anyerror!void,
        request_render: *const fn (*anyopaque) void,
        focus_editor: *const fn (*anyopaque) void,
        focus_breadcrumbs: *const fn (*anyopaque) void,
        in_chord_mode: ?*const fn (*anyopaque) bool = null,
        layout_changed: *const fn (*anyopaque) void,
        editor_resolver: ?IEditorResolverService = null,
        context_view: ?@import("../../../../platform/contextview/browser/contextView.zig").IContextViewService = null,
        context_menu: ?context_menus.IContextMenuService = null,
        /// Focus registration for the shared list commands. The picker is
        /// created per open, so the host only supplies the service it must
        /// register with.
        list_service: ?*list_service.ListService = null,
        /// Recomputes the derived focus context keys when a picker opens or
        /// closes; the workbench owns the `breadcrumbsPickerFocus` key.
        context_changed: ?*const fn (*anyopaque) void = null,
        reopen_editor_with: ?*const fn (*anyopaque, GroupIdentifier, ?usize, []const u8) anyerror!void = null,
        open_editor_to_side: ?*const fn (*anyopaque, GroupIdentifier, []const u8, []const u8) anyerror!void = null,
        open_resource: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    };

    pub fn init(self: *BreadcrumbsControlCollection, allocator: Allocator, io: std.Io, part: *EditorPart, workspace: *WorkspaceContextService, outline_service: *OutlineService, host: CollectionHost) !void {
        self.* = .{ .allocator = allocator, .part = part, .workspace = workspace, .outline_service = outline_service, .settings = Settings.load(null), .service = breadcrumbs.BreadcrumbsService.init(allocator), .host = host, .io = io, .picker_arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer self.deinit();
        self.add_listener = try part.on_did_add_group.listen(self, onAddGroup);
        self.remove_listener = try part.on_did_remove_group.listen(self, onRemoveGroup);
        if (host.editor_resolver) |resolver| {
            self.editor_reg_listener = try resolver.on_did_change_editor_registrations.listen(self, onEditorRegistrationsChanged);
        }
        for (part.group_views.items) |pane| try self.addGroup(pane);
    }

    pub fn attachWindow(self: *BreadcrumbsControlCollection, window: ?*ui.Window) void {
        if (self.ui_window == window) return;
        if (self.cursor_provider) |reg| {
            self.cursor_provider = null;
            if (self.ui_window) |prev| prev.removeCursorProvider(reg);
        }
        self.ui_window = window;
        if (window) |win| {
            self.cursor_provider = win.addCursorProvider(.{
                .context = self,
                .resolve = resolveCursor,
                .priority = 150,
            }) catch null;
        }
    }

    fn resolveCursor(context: *anyopaque) ui.Window.CursorResult {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context));
        return if (self.pickerVisible()) .suppress else .pass;
    }

    pub fn deinit(self: *BreadcrumbsControlCollection) void {
        if (self.active_editor) |listener| listener.dispose();
        if (self.context_keys) |context| {
            self.context_keys = null;
            context.active.reset();
            context.visible.reset();
            context.possible.reset();
            context.active.dispose();
            context.visible.dispose();
            context.possible.dispose();
        }
        self.attachWindow(null);
        if (self.editor_reg_listener) |id| {
            if (self.host.editor_resolver) |resolver| resolver.on_did_change_editor_registrations.unlisten(id);
            self.editor_reg_listener = null;
        }
        if (self.add_listener) |id| self.part.on_did_add_group.unlisten(id);
        if (self.remove_listener) |id| self.part.on_did_remove_group.unlisten(id);
        self.detachServices();
        var it = self.factories.valueIterator();
        while (it.next()) |entry| entry.*.destroy();
        self.factories.deinit(self.allocator);
        self.service.deinit();
        if (self.picker) |picker| picker.deinit();
        self.picker_arena.deinit();
    }

    pub fn detachServices(self: *BreadcrumbsControlCollection) void {
        self.suspended = true;
        self.updateContext();
        if (self.configuration_listener) |id| self.configuration.?.unlistenConfigurationChange(id);
        self.configuration_listener = null;
        self.configuration = null;
        self.closePicker();
        var it = self.factories.valueIterator();
        while (it.next()) |entry| entry.*.disposeControl();
    }

    pub fn attachServices(self: *BreadcrumbsControlCollection, workspace: *WorkspaceContextService, configuration: ?*ConfigurationService) !void {
        self.detachServices();
        self.workspace = workspace;
        self.configuration = configuration;
        self.settings = Settings.load(configuration);
        self.suspended = false;
        if (configuration) |config| self.configuration_listener = try config.listenConfigurationChange(self, onConfigurationChanged);
        var it = self.factories.valueIterator();
        while (it.next()) |entry| try entry.*.sync();
    }

    fn onEditorRegistrationsChanged(_: void, self: *BreadcrumbsControlCollection) !void {
        var it = self.factories.valueIterator();
        while (it.next()) |entry| {
            if (entry.*.control) |control| try control.updateEditorTypeControl();
        }
        self.host.request_render(self.host.context);
    }

    fn onConfigurationChanged(change: configuration_types.Change, self: *BreadcrumbsControlCollection) !void {
        const affects_breadcrumbs = configuration_types.affectsConfiguration(change, "breadcrumbs");
        const affects_editor_types = configuration_types.affectsConfiguration(change, resolver_common.hidden_editor_types_setting_id) or
            configuration_types.affectsConfiguration(change, resolver_common.editors_associations_setting_id) or
            configuration_types.affectsConfiguration(change, resolver_common.diff_editors_associations_setting_id);
        if (!affects_breadcrumbs and !affects_editor_types) return;
        if (affects_breadcrumbs) {
            self.settings = Settings.load(self.configuration);
            self.closePicker();
            var it = self.factories.valueIterator();
            while (it.next()) |entry| try entry.*.sync();
            self.host.layout_changed(self.host.context);
        } else {
            var it = self.factories.valueIterator();
            while (it.next()) |entry| if (entry.*.control) |control| try control.updateEditorTypeControl();
        }
        self.host.request_render(self.host.context);
    }

    fn onAddGroup(pane: *GroupPane, self: *BreadcrumbsControlCollection) !void {
        try self.addGroup(pane);
    }

    fn addGroup(self: *BreadcrumbsControlCollection, pane: *GroupPane) !void {
        const factory = try self.allocator.create(BreadcrumbsControlFactory);
        factory.* = .{ .owner = self, .pane = pane };
        errdefer factory.destroy();
        factory.listener = try pane.on_did_change_active_editor_pane.listen(factory, BreadcrumbsControlFactory.onActivePaneChanged);
        try self.factories.put(self.allocator, pane.group.id, factory);
        errdefer _ = self.factories.remove(pane.group.id);
        try factory.sync();
    }

    fn onRemoveGroup(pane: *GroupPane, self: *BreadcrumbsControlCollection) !void {
        if (self.factories.fetchRemove(pane.group.id)) |entry| entry.value.destroy();
        self.updateContext();
    }

    pub fn getControl(self: *const BreadcrumbsControlCollection, pane: *GroupPane) ?*BreadcrumbsControl {
        const factory = self.factories.get(pane.group.id) orelse return null;
        const control = factory.control orelse return null;
        return if (control.isVisible()) control else null;
    }

    pub fn activeControl(self: *const BreadcrumbsControlCollection) ?*BreadcrumbsControl {
        const pane = self.part.activeView() orelse return null;
        return self.getControl(pane);
    }

    pub fn setThemeColors(self: *BreadcrumbsControlCollection, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme = palette;
        if (self.picker) |picker| picker.setThemeColors(palette);
        var it = self.factories.valueIterator();
        while (it.next()) |entry| if (entry.*.control) |control| {
            control.setThemeColors(palette);
            control.rebuildItems() catch {};
        };
    }

    pub fn onFileIconThemeChanged(self: *BreadcrumbsControlCollection) !void {
        if (self.picker) |picker| if (picker.file) |file| {
            file.dom.dirty = true;
        };
        var it = self.factories.valueIterator();
        while (it.next()) |entry| if (entry.*.control) |control| try control.rebuildItems();
    }

    // Upstream focusAndSelectHandler: resolve the active group's registered
    // widget, focus the final item, and select it with Payload_Pick when asked.
    pub fn focusAndSelectHandler(self: *BreadcrumbsControlCollection, select: bool) !void {
        const pane = self.part.activeView() orelse return;
        const control: *BreadcrumbsControl = @ptrCast(@alignCast(self.service.getWidget(pane.group.id) orelse return));
        if (!control.isVisible()) return;
        const count = control.widget.itemCount();
        if (count == 0) return;
        self.host.focus_breadcrumbs(self.host.context);
        control.setFocused(true);
        try control.widget.emitFocus(count - 1);
        if (select) _ = try control.selectIndex(count - 1);
        self.host.request_render(self.host.context);
    }

    const Action2 = @import("../../../../platform/actions/common/actions.zig").Action2;
    const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

    const visible_when = contextkey.Expr{ .Defined = "breadcrumbsVisible" };
    const possible_when = contextkey.Expr{ .Defined = "breadcrumbsPossible" };
    const active_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{
        &visible_when, &.{ .Defined = "breadcrumbsActive" },
    }) };
    const Operation = enum { focusAndSelect, focus, focusNext, focusPrevious, selectFocused, revealFocused, selectEditor };

    fn action(self: *BreadcrumbsControlCollection, comptime operation: Operation, comptime label: []const u8, comptime shortcuts: bindings.IKeybindings) Action2 {
        const id = "breadcrumbs." ++ @tagName(operation);
        const focus_command = operation == .focusAndSelect or operation == .focus;
        return .{
            .command = .{
                .id = id,
                .title = label,
                .precondition = if (focus_command) &visible_when else null,
            },
            .f1 = focus_command,
            .keybindings = &.{.{
                .id = id,
                .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib) + @as(i32, @intFromBool(operation == .selectEditor)),
                .when = if (focus_command) &possible_when else &active_when,
                .bindings = shortcuts,
            }},
            .context = self,
            .run_fn = struct {
                fn run(context: *anyopaque, _: Accessor) !void {
                    const collection: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context));
                    const control = collection.activeControl() orelse return;
                    switch (operation) {
                        .focusAndSelect, .focus => try collection.focusAndSelectHandler(operation == .focusAndSelect),
                        .focusNext => control.focusNext(),
                        .focusPrevious => control.focusPrevious(),
                        .selectFocused => _ = try control.selectFocused(),
                        .revealFocused => _ = try control.revealFocused(),
                        .selectEditor => _ = control.escapeFocus(),
                    }
                }
            }.run,
        };
    }

    fn arrow(comptime code: keys.KeyCode) bindings.IKeybindings {
        const key = @backingInt(code);
        return .{
            .primary = key,
            .secondary = &.{keys.KeyMod.CtrlCmd | key},
            .mac = .{ .primary = key, .secondary = &.{keys.KeyMod.Alt | key} },
        };
    }

    pub fn focusActions(self: *BreadcrumbsControlCollection) [7]Action2 {
        const focus_mods = keys.KeyMod.CtrlCmd | keys.KeyMod.Shift;
        return .{
            self.action(.focusAndSelect, "Focus and Select Breadcrumbs", .{ .primary = focus_mods | @backingInt(keys.KeyCode.Period) }),
            self.action(.focus, "Focus Breadcrumbs", .{ .primary = focus_mods | @backingInt(keys.KeyCode.Semicolon) }),
            self.action(.focusNext, "Focus Next Breadcrumb", arrow(.RightArrow)),
            self.action(.focusPrevious, "Focus Previous Breadcrumb", arrow(.LeftArrow)),
            self.action(.selectFocused, "Select Focused Breadcrumb", .{ .primary = @backingInt(keys.KeyCode.Enter), .secondary = &.{@backingInt(keys.KeyCode.DownArrow)} }),
            self.action(.revealFocused, "Reveal Focused Breadcrumb", .{ .primary = @backingInt(keys.KeyCode.Space), .secondary = &.{keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.Enter)} }),
            self.action(.selectEditor, "Focus Editor", .{ .primary = @backingInt(keys.KeyCode.Escape) }),
        };
    }

    pub fn pickerVisible(self: *const BreadcrumbsControlCollection) bool {
        return if (self.picker) |picker| picker.isVisible() else false;
    }

    pub fn closePicker(self: *BreadcrumbsControlCollection) void {
        if (self.picker) |picker| picker.close();
    }

    /// The control selects the upstream file or outline tree. Dispose the old
    /// tree before reclaiming the arena that owns its data-source elements.
    fn showPicker(self: *BreadcrumbsControlCollection, pane: *GroupPane, selection: Selection, anchor: Anchor) !void {
        self.closePicker();
        if (self.picker) |picker| picker.deinit();
        self.picker = null;
        _ = self.picker_arena.reset(.retain_capacity);
        const arena = self.picker_arena.allocator();
        const picker = try picker_mod.Picker.init(self.allocator, .{
            .context = self,
            .io = self.io,
            .arena = arena,
            .open_file = openFile,
            .file_icon_theme = pickerFileIconTheme,
            .request_render = pickerRequestRender,
            .did_hide = pickerDidHide,
        }, .{
            .context = self,
            .arena = arena,
            .reveal = revealOutline,
            .request_render = pickerRequestRender,
            .did_hide = pickerDidHide,
        });
        self.picker = picker;
        if (self.host.in_chord_mode) |in_chord_mode| picker.chords = .{ .context = self.host.context, .active = in_chord_mode };
        picker.setThemeColors(self.theme);
        try picker.registerList(self.host.list_service);
        const anchor_y = pane.rect.y.snap() + pane.titleHeight();
        switch (selection) {
            .file => |file| if (file.kind == .ROOT_FOLDER) {
                var folders = std.array_list.Managed(picker_mod.FolderRef).init(arena);
                for (self.workspace.getWorkspace().folders.items) |folder| {
                    try folders.append(.{ .path = folder.resource, .name = folder.name });
                }
                try picker.showFileWorkspace(folders.items, file.path, anchor, anchor_y);
            } else {
                try picker.showFileDirectory(picker_mod.inputDirectory(file), file.path, anchor, anchor_y);
            },
            .outline => |outline| try picker.showOutline(outline.outline, if (outline.placeholder) null else outline.element, anchor, anchor_y),
        }
        if (self.host.context_view) |service| {
            try service.showContextView(.{
                .context = self,
                .render = renderPicker,
                .on_hide = hidePicker,
                .on_dom_event = .{
                    .context = self,
                    .focus_out = onPickerBlur,
                    .mouse_down = onPickerMouse,
                    .mouse_up = onPickerMouse,
                    .mouse_move = onPickerMouse,
                    .wheel = onPickerMouse,
                    .click = onPickerMouse,
                },
            });
        }
        self.host.request_render(self.host.context);
        self.updateContext();
        if (self.host.context_changed) |changed| changed(self.host.context);
    }

    fn renderPicker(context: *anyopaque, parent: *ui.Node) !void {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context));
        if (self.picker) |picker| try picker.renderDom(parent, self.part.cell_borders);
    }

    fn onPickerBlur(context: ?*anyopaque, event: *ui.FocusEvent) void {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context.?));
        if (!self.pickerVisible()) return;
        if (event.current_target) |parent| if (parent.contains(event.related_target)) return;
        // Focus has already moved. Only an explicit dismissal like Escape
        // should restore editor focus in pickerDidHide.
        if (self.activeControl()) |control| control.setFocused(false);
        self.closePicker();
    }

    fn onPickerMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context.?));
        const picker = self.picker orelse return;
        if (!event.default_prevented and picker.handleMouse(event)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn hidePicker(context: *anyopaque) void {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context));
        self.closePicker();
    }

    fn pickerDidHide(context: *anyopaque) void {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context));
        if (self.host.context_view) |service| service.hideContextView();
        if (!self.suspended) {
            if (self.activeControl()) |control| {
                if (control.isFocused()) self.host.focus_editor(self.host.context);
            }
            self.host.request_render(self.host.context);
        }
        self.updateContext();
        if (self.host.context_changed) |changed| changed(self.host.context);
    }

    fn openFile(context: *anyopaque, path: []const u8) anyerror!void {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context));
        try self.host.open_file(self.host.context, path);
        self.host.focus_editor(self.host.context);
    }

    fn revealOutline(context: *anyopaque, outline: *IOutline, element: *anyopaque) anyerror!void {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context));
        try outline.reveal(element, .{});
        self.host.focus_editor(self.host.context);
    }

    fn pickerFileIconTheme(context: *anyopaque) file_icon_mod.FileIconThemeData {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context));
        return self.host.file_icon_theme(self.host.context);
    }

    fn pickerRequestRender(context: *anyopaque) void {
        const self: *BreadcrumbsControlCollection = @ptrCast(@alignCast(context));
        self.host.request_render(self.host.context);
    }

    pub fn showEditorTypePicker(self: *BreadcrumbsControlCollection, pane: *GroupPane, anchor_x: usize, opening_press: bool) !void {
        const active_tab = pane.panes.activePane() orelse return;
        if (active_tab.isImage() or active_tab.terminal_control != null or active_tab.text_editor_header != null or active_tab.markdown_panel != null) return;
        const info = BreadcrumbsControlFactory.activeEditorInfoForTab(active_tab) orelse return;
        const resolver = self.host.editor_resolver orelse return;
        const context_menu = self.host.context_menu orelse return;

        var hidden_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer hidden_arena.deinit();
        const hidden = readHiddenEditorTypes(hidden_arena.allocator(), self.configuration);

        var available = (try editor_type_picker.getAvailableEditorTypes(self.allocator, info, resolver, hidden)) orelse return;
        defer available.deinit();

        const PickerMenuContext = struct {
            collection: *BreadcrumbsControlCollection,
            group_id: GroupIdentifier,
            editor_index: ?usize,
            resource: []const u8,
            resolver: IEditorResolverService,

            fn run(_: *@This(), _: []const u8) anyerror!void {}

            fn focusOnHide(ptr: *anyopaque) void {
                const ctx: *@This() = @ptrCast(@alignCast(ptr));
                ctx.collection.host.focus_editor(ctx.collection.host.context);
            }

            fn reopen(ptr: *anyopaque, editor_id: []const u8) anyerror!void {
                const ctx: *@This() = @ptrCast(@alignCast(ptr));
                const cb = ctx.collection.host.reopen_editor_with orelse return;
                try cb(ctx.collection.host.context, ctx.group_id, ctx.editor_index, editor_id);
            }

            fn openToSide(ptr: *anyopaque, editor_id: []const u8) anyerror!void {
                const ctx: *@This() = @ptrCast(@alignCast(ptr));
                const cb = ctx.collection.host.open_editor_to_side orelse return;
                try cb(ctx.collection.host.context, ctx.group_id, ctx.resource, editor_id);
            }

            fn setDefault(ptr: *anyopaque, resource: []const u8, editor_id: []const u8, for_diff_editor: bool) anyerror!void {
                const ctx: *@This() = @ptrCast(@alignCast(ptr));
                try ctx.resolver.setDefaultEditor(resource, editor_id, for_diff_editor);
            }

            fn openResource(ptr: *anyopaque, resource: []const u8) anyerror!void {
                const ctx: *@This() = @ptrCast(@alignCast(ptr));
                const cb = ctx.collection.host.open_resource orelse return;
                try cb(ctx.collection.host.context, resource);
            }
        };

        const editor_index = pane.group.model.indexOf(.{ .input = active_tab.input });
        const menu = try context_menus.Menu.init(self.allocator, PickerMenuContext{
            .collection = self,
            .group_id = pane.group.id,
            .editor_index = editor_index,
            .resource = "",
            .resolver = resolver,
        }, PickerMenuContext.run);
        errdefer menu.deinit();

        const ctx = menu.getActionsContext(PickerMenuContext).?;
        ctx.resource = try menu.arena.allocator().dupe(u8, available.resource);
        menu.on_hide = PickerMenuContext.focusOnHide;

        const actions = try editor_type_picker.createEditorTypeActions(
            menu.arena.allocator(),
            &available,
            info.is_singleton,
            info.can_open_to_side,
            .{
                .context = ctx,
                .reopen_active_editor_with = PickerMenuContext.reopen,
                .open_to_side = PickerMenuContext.openToSide,
                .set_default_editor = PickerMenuContext.setDefault,
                .open_resource = if (self.host.open_resource != null) PickerMenuContext.openResource else null,
            },
        );
        try menu.appendActions(actions);

        const anchor_y = pane.rect.y.snap() + pane.titleHeight() + 1;
        try context_menu.showContextMenu(menu, .{ .x = anchor_x, .y = anchor_y, .opening_press = opening_press });
    }

    pub fn drawDom(self: *const BreadcrumbsControlCollection, doc: *ui.Document, pane: *GroupPane, rect: ui.Rect, active_group: bool) !void {
        if (!self.settings.enabled or rect.floatW() == 0) return;
        const dom = pane.dom orelse return;
        const background = if (self.theme) |theme| theme.color("breadcrumb.background", .{ 37, 37, 38 }) else ui.Color{ .r = 37, .g = 37, .b = 38 };
        const top = rect.y.snap() -| pane.rect.y.snap();
        if (self.getControl(pane)) |control| {
            try control.drawDom(doc, dom.title, top, rect.x.snap(), rect.w.snap(), active_group);
        } else {
            const row = try doc.createElement(.div);
            try row.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(top) },
                .width = .{ .cells = @floatFromInt(rect.w.snap()) },
                .height = .{ .cells = 1 },
                .background = background,
            });
            _ = try dom.title.appendChild(row);
            row.clearChildren();
        }
    }
};

/// Port of upstream BreadcrumbsControlFactory: one control per editor group,
/// enabled by configuration and updated by the mounted active editor event.
pub const BreadcrumbsControlFactory = struct {
    owner: *BreadcrumbsControlCollection,
    pane: *GroupPane,
    control: ?*BreadcrumbsControl = null,
    registration: ?IDisposable = null,
    input: ?*EditorInput = null,
    editor_id: ?[]const u8 = null,
    listener: ?usize = null,

    fn destroy(self: *BreadcrumbsControlFactory) void {
        if (self.listener) |id| self.pane.on_did_change_active_editor_pane.unlisten(id);
        self.disposeControl();
        self.owner.allocator.destroy(self);
    }

    fn disposeControl(self: *BreadcrumbsControlFactory) void {
        if (self.control != null and self.owner.part.activeView() == self.pane) self.owner.closePicker();
        if (self.registration) |registration| registration.dispose();
        self.registration = null;
        if (self.control) |control| {
            self.control = null;
            control.deinit();
        }
        self.input = null;
        self.editor_id = null;
    }

    fn currentTab(self: *BreadcrumbsControlFactory) ?*Tab {
        const tab = self.pane.panes.activePane() orelse return null;
        if (tab.isImage() or tab.terminal_control != null or tab.text_editor_header != null or tab.markdown_panel != null) return null;
        return tab;
    }

    fn onActivePaneChanged(_: ?*Tab, self: *BreadcrumbsControlFactory) !void {
        try self.sync();
    }

    fn sync(self: *BreadcrumbsControlFactory) !void {
        const owner = self.owner;
        defer if (owner.part.activeView() == self.pane) owner.updateContext();
        if (owner.suspended or !owner.settings.enabled) {
            self.disposeControl();
            return;
        }
        const input = if (self.currentTab()) |tab| tab.editorInput() else null;
        const editor_id = if (input) |value| value.editor_id else null;
        if (self.control) |control| {
            control.editor_resolver = owner.host.editor_resolver;
            if (self.input != input) {
                if (owner.part.activeView() == self.pane) owner.closePicker();
                control.disposeModel();
                control.setFocused(false);
                self.input = input;
                self.editor_id = editor_id;
                try control.update();
                owner.host.request_render(owner.host.context);
            } else if (!optionalStrEql(self.editor_id, editor_id)) {
                self.editor_id = editor_id;
                try control.updateEditorTypeControl();
                owner.host.request_render(owner.host.context);
            }
            if (!std.meta.eql(control.settings, owner.settings)) try control.setSettings(owner.settings);
            return;
        }
        const control = try BreadcrumbsControl.init(owner.allocator, .{
            .context = self,
            .active_resource = activeResource,
            .active_language = activeLanguage,
            .outline_editor = outlineEditor,
            .file_icon = fileIcon,
            .symbol_icon = symbolIcon,
            .open_element = openElement,
            .reveal_element = revealElement,
            .request_render = requestRender,
            .focus_editor = focusEditor,
            .activate_group = activateGroup,
            .active_editor_info = activeEditorInfo,
            .open_editor_type_picker = openEditorTypePicker,
        }, owner.workspace, owner.configuration, owner.outline_service);
        errdefer control.deinit();
        // The widget and listener are disposed with this control.
        _ = try control.widget.on_did_change_focus.listen(self, onFocusChanged);
        control.setGroup(self.pane.group.id);
        control.setThemeColors(owner.theme);
        control.editor_resolver = owner.host.editor_resolver;
        try control.updateEditorTypeControl();
        self.registration = try owner.service.register(self.pane.group.id, control);
        self.control = control;
        self.input = input;
        self.editor_id = editor_id;
        owner.host.request_render(owner.host.context);
    }

    fn activateGroup(context: *anyopaque, focus_bar: bool) void {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        const host = self.owner.host;
        self.owner.part.service.activateGroup(self.pane.group);
        if (focus_bar) host.focus_breadcrumbs(host.context);
        host.request_render(host.context);
    }

    fn onFocusChanged(_: bool, self: *BreadcrumbsControlFactory) !void {
        self.owner.updateContext();
    }

    pub fn activeEditorInfoForTab(tab: *const Tab) ?editor_type_picker.ActiveEditorInfo {
        if (tab.diff) |diff| {
            const original = diff.original_input.interface().resource;
            const modified = diff.modified_input.interface().resource;
            return .{
                .resource = modified orelse original,
                .editor_id = tab.input.editor_id,
                .is_diff_editor = true,
                .original_resource = original,
                .modified_resource = modified,
                .is_singleton = tab.input.hasCapability(Capabilities.Singleton),
                .can_open_to_side = true,
            };
        }
        if (tab.file_input) |file_input| {
            return .{
                .resource = file_input.document.path,
                .editor_id = tab.input.editor_id,
                .is_diff_editor = false,
                .is_untitled = std.mem.eql(u8, file_input.document.model.uri().scheme, "untitled"),
                .has_text_model = true,
                .is_singleton = tab.input.hasCapability(Capabilities.Singleton),
                .can_open_to_side = true,
            };
        }
        if (tab.input.resource) |resource| {
            return .{
                .resource = resource,
                .editor_id = tab.input.editor_id,
                .is_diff_editor = false,
                .is_singleton = tab.input.hasCapability(Capabilities.Singleton),
                .can_open_to_side = true,
            };
        }
        return null;
    }

    fn activeEditorInfo(context: *anyopaque) ?editor_type_picker.ActiveEditorInfo {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        const tab = self.currentTab() orelse return null;
        return activeEditorInfoForTab(tab);
    }

    fn openEditorTypePicker(context: *anyopaque, anchor_x: usize, opening_press: bool) anyerror!void {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        try self.owner.showEditorTypePicker(self.pane, anchor_x, opening_press);
    }

    fn activeResource(context: *anyopaque) ?[]const u8 {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        const tab = self.currentTab() orelse return null;
        // EditorResourceAccessor uses the primary (modified) input. A file
        // input can retain a relative CLI argument, whereas its text model
        // owns the resolved native file URI for the lifetime of the input.
        const file = if (tab.diff) |diff| diff.modified_input.fileInput() else tab.file_input;
        const document = (file orelse return tab.editor.path).document;
        const uri = document.model.uri();
        if (!std.mem.eql(u8, uri.scheme, "file")) return document.path;

        // A relative workspace and its inputs already share a path base.
        if (!std.fs.path.isAbsolute(document.path) and self.owner.workspace.isInsideWorkspace(document.path)) return document.path;
        return uri.path.raw;
    }
    fn activeLanguage(context: *anyopaque) []const u8 {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        const tab = self.currentTab() orelse return "plaintext";
        return tab.editor.languageId();
    }
    fn outlineEditor(context: *anyopaque) ?OutlineEditor {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        const tab = self.currentTab() orelse return null;
        return .{ .context = tab, .control = tab.editor, .resource = tab.editor.path, .language_id = tab.editor.languageId() };
    }
    fn fileIcon(context: *anyopaque) ?file_icon_mod.Icon {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        const tab = self.currentTab() orelse return null;
        if (tab.editor.path.len == 0) return null;
        const icons = self.owner.host.file_icon_theme(self.owner.host.context);
        return icons.forFile(std.fs.path.basename(tab.editor.path), tab.editor.languageId());
    }
    fn symbolIcon(_: *anyopaque, kind: ?u32) []const u8 {
        return switch (kind orelse return "◇") {
            1, 2, 3 => "N",
            4, 9, 10, 22 => "◇",
            5, 8, 11 => "ƒ",
            6, 7, 12, 13, 21 => "·",
            else => "◇",
        };
    }
    fn openElement(context: *anyopaque, selection: Selection, mode: SelectMode, anchor: Anchor) !void {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        self.pane.group.service.activateGroup(self.pane.group);
        self.pane.syncActivePane();
        switch (selection) {
            .file => |file| if (mode == .reveal and file.kind == .FILE) {
                try BreadcrumbsControlCollection.openFile(self.owner, file.path);
            } else try self.owner.showPicker(self.pane, selection, anchor),
            .outline => |outline| if (mode == .pick or outline.placeholder) {
                try self.owner.showPicker(self.pane, selection, anchor);
            } else try BreadcrumbsControlCollection.revealOutline(self.owner, outline.outline, outline.element),
        }
    }
    fn revealElement(context: *anyopaque, outline: *IOutline, element: *anyopaque) !void {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        try BreadcrumbsControlCollection.revealOutline(self.owner, outline, element);
    }
    fn requestRender(context: *anyopaque) void {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        self.owner.host.request_render(self.owner.host.context);
    }
    fn focusEditor(context: *anyopaque) void {
        const self: *BreadcrumbsControlFactory = @ptrCast(@alignCast(context));
        self.owner.host.focus_editor(self.owner.host.context);
    }
};

const breadcrumb_enabled = @import("../../../../platform/contextkey/common/contextkey.zig").Expr{ .Equals = .{ .key = "config.breadcrumbs.enabled", .value = .{ .boolean = true } } };
pub const toggle_action: @import("../../../../platform/actions/common/actions.zig").Action2 = .{
    .command = .{ .id = "breadcrumbs.toggle", .title = "Toggle Breadcrumbs", .category = "View", .toggled = &breadcrumb_enabled },
    .f1 = true,
    .menus = &.{
        .{ .id = @import("../../../../platform/actions/common/actions.zig").menu_ids.MenubarAppearanceMenu, .group = "4_editor", .order = 2 },
        .{ .id = @import("../../../../platform/actions/common/actions.zig").menu_ids.StickyScrollContext },
    },
    .context = @constCast(&{}),
    .run_fn = toggleBreadcrumbs,
};

fn toggleBreadcrumbs(_: *anyopaque, accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
    const configuration = @import("../../../../platform/configuration/common/configuration.zig");
    const config = try accessor.get(configuration.configuration_service_id);
    const key = "breadcrumbs.enabled";
    try config.requestUpdateValue(key, .{ .bool = !config.getBool(key, true) }, .USER);
}
