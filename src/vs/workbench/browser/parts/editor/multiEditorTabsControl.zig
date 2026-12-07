//! Terminal tab strip over the ported `EditorGroupModel`.
//!
//! This is the TUI adaptation of the workbench title/tabs control
//! (`src/vs/workbench/browser/parts/editor/editorTabsControl.ts` and
//! `multiEditorTabsControl.ts`): it builds the labels as a DOM row under the
//! editor group's `title` node and reports the hit rectangle of every visible
//! tab and of its close action. The model owns order, MRU, preview/pinned/
//! sticky state and activation; this file only decides how the labels are laid
//! out in cells.
//!
//! Terminal adaptations, documented in `README.md` and `docs/terminal-ui.md`:
//! - The strip is a retained root under the group title node. Its coordinate
//!   origin is the group rectangle, so the tab container owns row 0 while the
//!   hit rectangles stay in absolute viewport columns for the host's mouse
//!   routing (`TabDom.x`).
//! - The file icon theme is adapted as the Explorer's Nerd Font glyphs; tabs
//!   reuse `fileIconThemeData.zig`, so the header and the breadcrumb row paint the same
//!   glyph and color for one file.
//! - A live tab drag over the strip paints upstream's `drop-target-left`/
//!   `drop-target-right` insertion feedback: a one-cell node with a left/right
//!   cell-border stroke where the terminal supports the protocol, or a
//!   one-eighth block glyph otherwise.
//! - The browser's 1px active-tab top border becomes a one-row node with a top
//!   cell-border stroke when the terminal supports cell borders, and the
//!   active tab's background and bold text otherwise.
//! - Tab hover, `tab.border` and `tab.lastPinnedBorder` are painted from the
//!   theme; right-click opens the terminal context menu instead of closing or
//!   activating a tab.
//! - Tab action space is always reserved (`tabActionReserveSpace`), but only
//!   the active/hovered tab and the dirty dot paint a glyph. Clicking the dot
//!   or the close glyph closes the tab.
//! - Overflow clips leading tabs behind an ellipsis and reveals the active tab
//!   with its close cell, instead of a horizontal scrollbar.
//!
//! The tab drag image is an overlay DOM node built from the same tab geometry
//! and theme colors (`drawDragImage`); the drop target positions it at the
//! pointer on the window overlay surface. Drop-zone rectangles are overlay
//! boxes painted by `editorDropTarget`.

const std = @import("std");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const theme_colors_mod = @import("../../themeColors.zig");
const file_icon = @import("../../../services/themes/browser/fileIconThemeData.zig");
const group_contract = @import("editor.zig");
const title_control = @import("editorTitleControl.zig");

const PaintStyle = ui.cell.PaintStyle;

pub const TabInfo = struct {
    label: []const u8,
    /// Optional dimmed description after the label (upstream `labelFormat`).
    description: []const u8 = "",
    /// Base file name used for the Explorer file icon; empty shows no icon.
    file_name: []const u8 = "",
    icon: ?file_icon.Icon = null,
    /// Resolved terminal-icon text for non-file tabs (search editor,
    /// extension, terminal). Takes precedence over the file icon.
    icon_text: ?[]const u8 = null,
    icon_fg: ?ui.Color = null,
    dirty: bool = false,
    /// Upstream `!isPinned`: preview tabs are italic.
    pinned: bool = true,
    sticky: bool = false,
    selected: bool = false,
    closeable: bool = true,
};

pub const TitleAction = struct {
    /// The two-cell markdown preview icon `◫⌕` (U+25EB U+2315).
    glyphs: []const u8 = "◫⌕",
    dropdown: ?[]const u8 = null,
    active: bool = false,
    hovered: bool = false,
};

pub const TitleActionHit = group_contract.TitleActionHit;

pub const TabSizing = enum { fit, shrink, fixed };

pub const DrawOptions = struct {
    group_active: bool = true,
    hovered: ?usize = null,
    title_action: ?TitleAction = null,
    title_toolbar: ?*const title_control.EditorTitleControl = null,
    toolbar_hits: ?*std.array_list.Managed(title_control.ToolbarHit) = null,
    toolbar_hovered: ?[]const u8 = null,
    /// Ordered insertion index of a live tab drag over this strip, or null.
    /// Upstream paints this as `drop-target-left`/`drop-target-right`.
    drop_index: ?usize = null,
    /// Put the close cell before the icon/label (`tabCloseButton: left`).
    close_button_left: bool = false,
    tab_sizing: TabSizing = .shrink,
    /// Whether the terminal negotiated the cell-border protocol; without it
    /// the insertion feedback falls back to a block glyph.
    cell_borders: bool = false,
};

/// The terminal tab strip's hit rectangle; the group view keeps this cache.
pub const Hit = group_contract.TabHit;

const base_strip_background = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 190, .g = 190, .b = 190 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_active_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 245, .g = 245, .b = 245 }),
    .bg = ui.cell.packColor(.{ .r = 30, .g = 30, .b = 30 }),
    .attrs = ui.cell.Attr.bold,
};
const base_inactive_group_active_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 205, .g = 205, .b = 205 }),
    .bg = ui.cell.packColor(.{ .r = 45, .g = 45, .b = 45 }),
};
const base_inactive_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 150, .g = 150, .b = 150 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_hover_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 235, .g = 235, .b = 235 }),
    .bg = ui.cell.packColor(.{ .r = 31, .g = 31, .b = 31 }),
};
const base_unfocused_hover_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 205, .g = 205, .b = 205 }),
    .bg = ui.cell.packColor(.{ .r = 45, .g = 45, .b = 45 }),
};
const base_separator_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 70, .g = 70, .b = 70 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_last_pinned_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 204, .g = 195, .b = 195 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_dirty_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 230, .g = 170, .b = 70 }),
    .attrs = ui.cell.Attr.bold,
};
const base_title_action_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 150, .g = 150, .b = 150 }),
    .bg = ui.cell.packColor(.{ .r = 37, .g = 37, .b = 38 }),
};
const base_title_action_hover_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 235, .g = 235, .b = 235 }),
    .bg = ui.cell.packColor(.{ .r = 55, .g = 55, .b = 58 }),
};
const base_title_action_active_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 245, .g = 245, .b = 245 }),
    .bg = ui.cell.packColor(.{ .r = 45, .g = 75, .b = 105 }),
    .attrs = ui.cell.Attr.bold,
};
/// Upstream `tab.dragAndDropBorder`; the default is the active tab foreground.
const base_drop_style = PaintStyle{
    .fg = ui.cell.packColor(.{ .r = 245, .g = 245, .b = 245 }),
};

fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const decoded = ui.dom.decodeAt(text, offset);
        width += ui.dom.defaultMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return width;
}

fn iconFor(tab: TabInfo) ?file_icon.Icon {
    if (tab.icon_text != null) return null;
    if (tab.icon) |icon| return icon;
    if (tab.file_name.len == 0) return null;
    return file_icon.file(tab.file_name);
}

/// One glyph cell plus the gap after it.
fn iconSpace(tab: TabInfo) usize {
    if (tab.icon_text) |text| return textWidth(text) + 1;
    return if (iconFor(tab) != null) 2 else 0;
}

fn resolvedIconText(palette: ?*const theme_colors_mod.ThemeColors, icon: icon_presentation.Icon) []const u8 {
    return if (palette) |colors| colors.icon(icon) else icon.fallback;
}

fn closeWidth(tab: TabInfo) usize {
    return if (tab.closeable) 2 else 0;
}

fn tabWidth(tab: TabInfo, cols: usize, sizing: TabSizing, count: usize) usize {
    const description_width = if (tab.description.len > 0) textWidth(tab.description) + 1 else 0;
    const width = textWidth(tab.label) + description_width + 2 + iconSpace(tab) + closeWidth(tab);
    const cap: usize = switch (sizing) {
        .shrink => @max(cols -| 1, 1),
        .fit => if (count == 0) @max(cols -| 1, 1) else @max(cols / count, 4),
        .fixed => @min(12, @max(cols -| 1, 1)),
    };
    return @min(@max(width, 4), cap);
}

fn truncateLabel(label: []const u8, max_cells: usize) []const u8 {
    var width: usize = 0;
    var offset: usize = 0;
    while (offset < label.len) {
        const decoded = ui.dom.decodeAt(label, offset);
        const next_width = width + ui.dom.defaultMeasureWidth(decoded.cp);
        if (next_width > max_cells) break;
        width = next_width;
        offset += decoded.len;
    }
    return label[0..offset];
}

const Tab = @import("editorPane.zig").Tab;
const Workspace = @import("../../../../platform/workspace/common/workspace.zig").Workspace;
const resource_input = @import("../../../common/editor/resourceEditorInput.zig");
const TabStrip = group_contract.TabStrip(*Tab);
const editor = @import("../../../common/editor.zig");
const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;
const ThemeService = @import("../../../services/themes/browser/workbenchThemeService.zig").ThemeService;

pub const RedrawOptions = struct {
    configuration: ?*ConfigurationService,
    workspace: *const Workspace,
    theme_service: ?*ThemeService,
    palette: ?*const theme_colors_mod.ThemeColors,
    group_active: bool,
    hovered_tab: ?*Tab,
    title_hovered: bool,
    toolbar_hovered: ?[]const u8 = null,
    drop_index: ?usize,
    cell_borders: bool,
};

fn stringSetting(configuration: ?*ConfigurationService, key: []const u8, fallback: []const u8) []const u8 {
    const service = configuration orelse return fallback;
    const value = service.getValue(key, .{}) orelse return fallback;
    return if (value.* == .string) value.string else fallback;
}

pub fn tabSizing(config: ?*ConfigurationService) TabSizing {
    return std.meta.stringToEnum(TabSizing, stringSetting(config, "workbench.editor.tabSizing", "fit")) orelse .fit;
}

pub const CloseButton = struct {
    visible: bool,
    left: bool,
};

/// The `workbench.editor.tabCloseButton` option, shared by the strip and the
/// drag image so both reserve the same close cell.
pub fn closeButton(configuration: ?*ConfigurationService) CloseButton {
    const setting = stringSetting(configuration, "workbench.editor.tabCloseButton", "right");
    return .{ .visible = tabCloseButtonVisible(setting), .left = std.mem.eql(u8, setting, "left") };
}

/// Base label/icon state for one tab, shared by the strip and the drag image.
/// The caller adds the group-model state (pinned/sticky/selected) and the
/// description, which depend on the group and the label format.
pub fn baseTabInfo(tab: *const Tab, palette: ?*const theme_colors_mod.ThemeColors, icons: file_icon.FileIconThemeData, close_visible: bool) TabInfo {
    var info: TabInfo = .{
        .label = tab.input.getName(),
        .file_name = std.fs.path.basename(tab.editor.path),
        .dirty = tab.input.isDirty(),
        .closeable = close_visible and !tab.input.hasCapability(editor.EditorInputCapabilities.CannotClose),
    };
    if (tab.input.getIcon()) |icon| {
        info.file_name = "";
        info.icon_text = resolvedIconText(palette, icon);
        info.icon_fg = if (tab.text_editor_header != null)
            if (palette) |colors| colors.color("tab.activeForeground", .{ 110, 164, 118 }) else .{ .r = 110, .g = 164, .b = 118 }
        else if (palette) |colors| colors.color("icon.foreground", .{ 197, 197, 197 }) else .{ .r = 197, .g = 197, .b = 197 };
    } else if (tab.markdown_panel != null) {
        // Upstream's webview tab uses the markdown preview icon asset.
        info.file_name = "";
        info.icon_text = resolvedIconText(palette, icon_presentation.codicon(codicons.Codicon.openPreview, "◫"));
        info.icon_fg = if (palette) |colors| colors.color("tab.activeForeground", .{ 204, 204, 204 }) else .{ .r = 204, .g = 204, .b = 204 };
    } else if (tab.terminal_control != null) {
        info.file_name = "";
        info.icon_text = resolvedIconText(palette, icon_presentation.codicon(codicons.Codicon.terminal, "❯"));
        info.icon_fg = .{ .r = 204, .g = 204, .b = 204 };
    } else if (icons.disabled) {
        info.file_name = "";
    } else if (info.file_name.len > 0) {
        info.icon = icons.forFile(info.file_name, tab.editor.languageId());
    }
    return info;
}

/// The themed strip background (upstream `editorGroupHeader.tabsBackground`).
pub fn stripBackground(palette: ?*const theme_colors_mod.ThemeColors) PaintStyle {
    if (palette) |colors| return .{
        .fg = ui.cell.packColor(colors.color("tab.inactiveForeground", .{ 190, 190, 190 })),
        .bg = ui.cell.packColor(colors.color("editorGroupHeader.tabsBackground", .{ 37, 37, 38 })),
    };
    return base_strip_background;
}

/// Builds the tab strip row as nodes under a retained container. Coordinates
/// are cells relative to `root`; `x`/`y` are the absolute viewport origin used
/// for the hit rectangles the host routes mouse events with.
pub const TabDom = struct {
    doc: *ui.Document,
    root: *ui.Node,
    x: usize,
    y: usize,
    /// Visible strip size in cells, clamped to the document viewport.
    width: usize,
    height: usize,

    pub fn init(doc: *ui.Document, root: *ui.Node, x: usize, y: usize, width: usize, height: usize) TabDom {
        const cols = if (x >= doc.cols) 0 else @min(width, doc.cols - x);
        const rows = if (y >= doc.rows) 0 else @min(height, doc.rows - y);
        return .{ .doc = doc, .root = root, .x = x, .y = y, .width = cols, .height = rows };
    }

    /// One row background fill; `fillRect`'s cell equivalent.
    fn fill(self: *TabDom, col: usize, width: usize, paint: PaintStyle) !void {
        if (self.height == 0 or col >= self.width) return;
        const visible = @min(width, self.width - col);
        if (visible == 0) return;
        const node = try self.doc.createElement(.div);
        node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(col) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(visible) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .background = if (paint.bg == 0) null else ui.cell.unpackColor(paint.bg),
            .color = if (paint.fg == 0) null else ui.cell.unpackColor(paint.fg),
            .bold = paint.attrs & ui.cell.Attr.bold != 0,
            .italic = paint.attrs & ui.cell.Attr.italic != 0,
            .underline = paint.attrs & ui.cell.Attr.underline != 0,
            .strikethrough = paint.attrs & ui.cell.Attr.strikethrough != 0,
            .dim = paint.attrs & ui.cell.Attr.dim != 0,
            .reverse = paint.attrs & ui.cell.Attr.inverse != 0,
            .pointer = .pointer,
        });
        _ = try self.root.appendChild(node);
    }

    /// One glyph at `col`; `grid.putCodepoint`'s cell equivalent.
    fn glyph(self: *TabDom, col: usize, codepoint: u21, paint: PaintStyle) !void {
        if (self.height == 0 or col >= self.width) return;
        var buffer: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(codepoint, &buffer) catch return;
        try self.glyphText(col, buffer[0..length], paint);
    }

    fn glyphText(self: *TabDom, col: usize, value: []const u8, paint: PaintStyle) !void {
        if (value.len == 0 or self.height == 0 or col >= self.width) return;
        const span = try self.doc.createElement(.span);
        span.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(col) },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .nowrap,
            .overflow = .hidden,
            .pointer = .pointer,
        });
        const text = try self.doc.createText(value);
        text.setStyle(textPaint(paint));
        _ = try span.appendChild(text);
        _ = try self.root.appendChild(span);
    }

    /// Truncated label text; returns the cells it occupies, like the cell
    /// painter's `drawLabel`.
    fn label(self: *TabDom, col: usize, value: []const u8, max_cells: usize, paint: PaintStyle) !usize {
        const limit = @min(max_cells, self.width -| col);
        const visible = truncateLabel(value, limit);
        const width = textWidth(visible);
        if (visible.len > 0 and self.height > 0 and col < self.width) {
            try self.glyphText(col, visible, paint);
        }
        return width;
    }

    /// The active tab's top border: a one-row node with a protocol top stroke.
    fn borderTop(self: *TabDom, col: usize, width: usize, color: ui.Color) !void {
        if (self.height == 0 or col >= self.width) return;
        const visible = @min(width, self.width - col);
        if (visible == 0) return;
        const node = try self.doc.createElement(.div);
        node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(col) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(visible) },
            .height = .{ .cells = 1 },
            .border = .{ .top = border_stroke_cells },
            .border_style = .single,
            .border_color = color,
        });
        _ = try self.root.appendChild(node);
    }

    /// The drop insertion boundary: a one-cell node whose left or right
    /// protocol stroke marks upstream's `drop-target-left`/`right`.
    fn borderSegment(self: *TabDom, col: usize, segment: u12, color: ui.Color) !void {
        if (self.height == 0 or col >= self.width) return;
        const node = try self.doc.createElement(.div);
        node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(col) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = 1 },
            .border = if (segment == ui.cell_border.Segment.left)
                .{ .left = border_stroke_cells }
            else
                .{ .right = border_stroke_cells },
            .border_style = .single,
            .border_color = color,
        });
        _ = try self.root.appendChild(node);
    }

    /// The cell-border writer caps a stroke at 64/256 cells; the old direct
    /// painter used 96/256 (about two thirds of a cell), so ask for that
    /// width and let the writer clamp it.
    const border_stroke_cells: f64 = 6;

    fn drawDropIndicator(
        self: *TabDom,
        layout_cols: usize,
        hits: []const Hit,
        drop_index: usize,
        style: PaintStyle,
        cell_borders: bool,
    ) !void {
        if (hits.len == 0 or layout_cols == 0) return;
        const strip_end = self.x + layout_cols;
        const boundary = dropBoundary(hits, drop_index) orelse return;
        if (boundary.cell < self.x or boundary.cell >= strip_end) return;

        if (cell_borders) {
            try self.borderSegment(boundary.cell - self.x, boundary.segment, ui.cell.unpackColor(style.fg));
            return;
        }

        // Without the cell-border protocol a one-eighth block stands in for the
        // browser's 2px line. Between tabs it replaces the tab's leading padding;
        // at the end it uses the free cell after the last tab when there is one.
        var cell = boundary.cell;
        if (boundary.segment == ui.cell_border.Segment.right and boundary.free_cell < strip_end) {
            cell = boundary.free_cell;
        }
        if (cell < self.x or cell >= strip_end) return;
        try self.glyph(cell - self.x, 0x258F, .{ .fg = style.fg });
    }

    /// Builds the strip under `root` and fills `hits` with the visible tab
    /// rectangles. `active` is an index into `tabs`; when it does not fit, the
    /// strip scrolls so the active tab is visible on the right.
    pub fn drawDom(
        self: *TabDom,
        tabs: []const TabInfo,
        active: usize,
        hits: *std.array_list.Managed(Hit),
        options: DrawOptions,
        palette: ?*const theme_colors_mod.ThemeColors,
    ) !?TitleActionHit {
        hits.clearRetainingCapacity();
        if (options.toolbar_hits) |toolbar_hits| toolbar_hits.clearRetainingCapacity();
        if (self.height == 0 or self.width == 0) return null;

        const cols = self.width;
        var active_style = base_active_style;
        var inactive_group_active_style = base_inactive_group_active_style;
        var inactive_style = base_inactive_style;
        var hover_style = base_hover_style;
        var unfocused_hover_style = base_unfocused_hover_style;
        var separator_style = base_separator_style;
        var last_pinned_style = base_last_pinned_style;
        var active_top_color: ?ui.Color = null;
        var dirty_style = base_dirty_style;
        var title_action_style = base_title_action_style;
        var title_action_hover_style = base_title_action_hover_style;
        var title_action_active_style = base_title_action_active_style;
        var drop_style = base_drop_style;
        var description_color: ui.Color = .{ .r = 150, .g = 150, .b = 150 };
        if (palette) |colors| {
            active_style = .{
                .fg = ui.cell.packColor(colors.color("tab.activeForeground", .{ 245, 245, 245 })),
                .bg = ui.cell.packColor(colors.color("tab.activeBackground", .{ 30, 30, 30 })),
                .attrs = ui.cell.Attr.bold,
            };
            inactive_group_active_style = .{
                .fg = ui.cell.packColor(colors.color("tab.unfocusedActiveForeground", .{ 205, 205, 205 })),
                .bg = ui.cell.packColor(colors.color("tab.unfocusedActiveBackground", .{ 45, 45, 45 })),
            };
            inactive_style = .{
                .fg = ui.cell.packColor(colors.color("tab.inactiveForeground", .{ 150, 150, 150 })),
                .bg = ui.cell.packColor(colors.color("tab.inactiveBackground", .{ 37, 37, 38 })),
            };
            hover_style = .{
                .fg = ui.cell.packColor(colors.color("tab.hoverForeground", .{ 235, 235, 235 })),
                .bg = ui.cell.packColor(colors.color("tab.hoverBackground", .{ 31, 31, 31 })),
            };
            unfocused_hover_style = .{
                .fg = ui.cell.packColor(colors.color("tab.unfocusedHoverForeground", .{ 205, 205, 205 })),
                .bg = ui.cell.packColor(colors.color("tab.unfocusedHoverBackground", .{ 45, 45, 45 })),
            };
            separator_style = .{
                .fg = ui.cell.packColor(colors.color("tab.border", .{ 37, 37, 38 })),
                .bg = ui.cell.packColor(colors.color("editorGroupHeader.tabsBackground", .{ 37, 37, 38 })),
            };
            last_pinned_style = .{
                .fg = ui.cell.packColor(colors.color("tab.lastPinnedBorder", .{ 204, 195, 195 })),
                .bg = ui.cell.packColor(colors.color("editorGroupHeader.tabsBackground", .{ 37, 37, 38 })),
            };
            const top_id = if (options.group_active) "tab.activeBorderTop" else "tab.unfocusedActiveBorderTop";
            if (colors.rawColor(top_id)) |raw| {
                if (raw.a > 0.001) active_top_color = colors.compositeColor(raw);
            }
            dirty_style = .{
                .fg = ui.cell.packColor(colors.color("gitDecoration.modifiedResourceForeground", .{ 230, 170, 70 })),
                .attrs = ui.cell.Attr.bold,
            };
            title_action_style = .{
                .fg = ui.cell.packColor(colors.color("tab.inactiveForeground", .{ 150, 150, 150 })),
                .bg = ui.cell.packColor(colors.color("editorGroupHeader.tabsBackground", .{ 37, 37, 38 })),
            };
            title_action_hover_style = .{
                .fg = ui.cell.packColor(colors.color("tab.activeForeground", .{ 235, 235, 235 })),
                .bg = ui.cell.packColor(colors.color("toolbar.hoverBackground", .{ 55, 55, 58 })),
            };
            title_action_active_style = .{
                .fg = ui.cell.packColor(colors.color("tab.activeForeground", .{ 255, 255, 255 })),
                .bg = ui.cell.packColor(colors.color("toolbar.activeBackground", .{ 75, 75, 78 })),
            };
            drop_style = .{
                .fg = ui.cell.packColor(colors.color("tab.dragAndDropBorder", .{ 245, 245, 245 })),
            };
            description_color = colors.color("descriptionForeground", .{ 150, 150, 150 });
        }
        if (tabs.len == 0) return null;

        const toolbar = options.title_toolbar;
        const primary_actions = if (toolbar) |control| control.primaryActions() else &.{};
        var primary_count: usize = 0;
        for (primary_actions) |action| if (title_control.EditorTitleControl.actionVisible(action)) {
            primary_count += 1;
        };
        const has_secondary = if (toolbar) |control| control.hasSecondaryActions() else false;
        // The tab label can truncate. Its file icon, close button and the
        // editor actions retain their boxes on either side of that text.
        const reserved_tab_width = if (active < tabs.len)
            @max(5, iconSpace(tabs[active]) + closeWidth(tabs[active]) + 2)
        else
            5;
        const max_slots = (cols -| reserved_tab_width) / 3;
        const use_toolbar = (primary_count > 0 or has_secondary) and max_slots > 0;
        const show_overflow = use_toolbar and (has_secondary or primary_count > max_slots);
        const visible_primary = if (use_toolbar) @min(primary_count, max_slots -| @intFromBool(show_overflow)) else 0;
        const legacy_width: usize = if (options.title_action) |action| (if (action.dropdown != null) @as(usize, 5) else 3) else 0;
        const legacy_action = !use_toolbar and legacy_width != 0 and cols >= legacy_width + reserved_tab_width;
        const action_width = if (use_toolbar) 3 * (visible_primary + @intFromBool(show_overflow)) else if (legacy_action) legacy_width else 0;
        const layout_cols = cols -| action_width;
        const widths = try self.doc.allocator.alloc(usize, tabs.len);
        defer self.doc.allocator.free(widths);
        for (tabs, 0..) |tab, index| {
            const sizing = if (use_toolbar and index == active and options.tab_sizing != .fixed) .shrink else options.tab_sizing;
            widths[index] = tabWidth(tab, layout_cols, sizing, tabs.len);
        }

        // Find the first tab to paint. Start at zero unless the active tab would
        // be clipped, in which case walk backwards until it fits.
        var first: usize = 0;
        if (active < tabs.len) {
            first = revealFirst(tabs.len, widths, active, layout_cols);
        }
        if (first > 0) {
            // Reserve the leading ellipsis and re-walk with the reduced width.
            const reduced = layout_cols -| 2;
            if (active < tabs.len) first = revealFirst(tabs.len, widths, active, reduced);
            try self.glyph(0, 0x2026, separator_style);
        }

        var col: usize = if (first > 0) 2 else 0;
        var index = first;
        while (index < tabs.len and col < layout_cols) : (index += 1) {
            if (index > first) {
                if (col >= layout_cols) break;
                const separator = if (index > 0 and tabs[index - 1].pinned and !tabs[index].pinned)
                    last_pinned_style
                else
                    separator_style;
                try self.fill(col, 1, separator);
                col += 1;
                if (col >= layout_cols) break;
            }

            const tab = tabs[index];
            const tab_width = @min(widths[index], layout_cols - col);
            if (tab_width < 2) break;

            const is_active = index == active;
            const hovered = options.hovered == index;
            const paint = if (is_active)
                (if (options.group_active) active_style else inactive_group_active_style)
            else if (hovered)
                (if (options.group_active) hover_style else unfocused_hover_style)
            else if (tab.selected)
                (if (palette) |colors| PaintStyle{
                    .fg = ui.cell.packColor(colors.color("tab.selectedForeground", .{ 245, 245, 245 })),
                    .bg = ui.cell.packColor(colors.color("tab.selectedBackground", .{ 55, 55, 61 })),
                } else PaintStyle{
                    .fg = ui.cell.packColor(.{ .r = 245, .g = 245, .b = 245 }),
                    .bg = ui.cell.packColor(.{ .r = 55, .g = 55, .b = 61 }),
                })
            else
                inactive_style;
            try self.fill(col, tab_width, paint);
            if (is_active and options.cell_borders) {
                if (active_top_color) |border_color| try self.borderTop(col, tab_width, border_color);
            }

            var cursor = col + 1 + (if (options.close_button_left) closeWidth(tab) else 0);

            // Explorer file icon or resolved theme icon, then a gap.
            if (cursor + iconSpace(tab) <= col + tab_width -| (if (options.close_button_left) 0 else closeWidth(tab))) {
                if (tab.icon_text) |text| {
                    const cells = textWidth(text);
                    _ = try self.label(cursor, text, cells, .{
                        .fg = ui.cell.packColor(tab.icon_fg orelse .{ .r = 204, .g = 204, .b = 204 }),
                        .bg = paint.bg,
                    });
                    cursor += cells;
                    try self.glyph(cursor, ' ', paint);
                    cursor += 1;
                } else if (iconFor(tab)) |icon| {
                    try self.glyph(cursor, icon.glyph, .{
                        .fg = ui.cell.packColor(icon.color),
                        .bg = paint.bg,
                    });
                    cursor += 1;
                    try self.glyph(cursor, ' ', paint);
                    cursor += 1;
                }
            }

            const reserved_close = closeWidth(tab);
            const label_end = if (options.close_button_left)
                col + tab_width -| 1
            else
                col + tab_width -| reserved_close -| 1;
            const label_cells = label_end -| cursor;
            var label_paint = paint;
            if (!tab.pinned) label_paint.attrs |= ui.cell.Attr.italic;
            const drawn = try self.label(cursor, tab.label, label_cells, label_paint);
            if (drawn < textWidth(tab.label) and cursor + drawn < label_end) {
                try self.glyph(cursor + drawn, 0x2026, label_paint);
            } else if (tab.description.len > 0 and cursor + drawn + 1 < label_end) {
                const desc_start = cursor + drawn + 1;
                const desc_cells = label_end - desc_start;
                const desc_paint = PaintStyle{ .fg = ui.cell.packColor(description_color), .bg = paint.bg };
                const desc_drawn = try self.label(desc_start, tab.description, desc_cells, desc_paint);
                if (desc_drawn < textWidth(tab.description) and desc_start + desc_drawn < label_end) {
                    try self.glyph(desc_start + desc_drawn, 0x2026, desc_paint);
                }
            }

            if (reserved_close == 2 and tab_width >= 4) {
                const close_col = if (options.close_button_left) col else col + tab_width - 2;
                const show_close = tab.closeable and (is_active or hovered or tab.dirty);
                if (show_close) {
                    const close_icon = if (tab.dirty and !hovered)
                        icon_presentation.codicon(codicons.Codicon.circleFilled, "●")
                    else
                        icon_presentation.codicon(codicons.Codicon.close, "×");
                    const close_text = resolvedIconText(palette, close_icon);
                    const close_paint = if (tab.dirty and !hovered)
                        PaintStyle{ .fg = dirty_style.fg, .bg = paint.bg, .attrs = dirty_style.attrs }
                    else
                        PaintStyle{ .fg = paint.fg, .bg = paint.bg };
                    _ = try self.label(close_col, close_text, 1, close_paint);
                    try hits.append(.{
                        .start = self.x + col,
                        .end = self.x + col + tab_width,
                        .index = index,
                        .close_start = self.x + close_col,
                        .close_end = self.x + close_col + 1,
                    });
                    col += tab_width;
                    continue;
                }
            }

            try hits.append(.{ .start = self.x + col, .end = self.x + col + tab_width, .index = index });
            col += tab_width;
        }

        // Upstream `updateDropFeedback`: preview the insertion boundary of a live
        // tab drag. The title action keeps its right corner.
        if (options.drop_index) |drop_index| {
            try self.drawDropIndicator(layout_cols, hits.items, drop_index, drop_style, options.cell_borders);
        }

        if (use_toolbar) {
            var slot: usize = 0;
            for (primary_actions) |action| {
                if (!title_control.EditorTitleControl.actionVisible(action)) continue;
                if (slot == visible_primary) break;
                const start = layout_cols + slot * 3;
                const hovered = if (options.toolbar_hovered) |id| std.mem.eql(u8, id, action.id()) else false;
                var paint = if (action.checked() == true) title_action_active_style else if (hovered) title_action_hover_style else title_action_style;
                if (!action.enabled()) paint.fg = inactive_style.fg;
                try self.fill(start, 3, paint);
                const action_icon = title_control.EditorTitleControl.glyphIcon(action);
                const action_text = if (palette) |colors| colors.icon(action_icon) else action_icon.fallback;
                _ = try self.label(start + 1, action_text, 1, paint);
                if (options.toolbar_hits) |toolbar_hits| try toolbar_hits.append(.{ .start = self.x + start, .end = self.x + start + 3, .id = action.id(), .enabled = action.enabled() });
                slot += 1;
            }
            if (show_overflow) {
                const start = layout_cols + slot * 3;
                const hovered = if (options.toolbar_hovered) |id| std.mem.eql(u8, id, title_control.overflow_id) else false;
                const paint = if (hovered) title_action_hover_style else title_action_style;
                try self.fill(start, 3, paint);
                try self.glyph(start + 1, 0x2026, paint);
                if (options.toolbar_hits) |toolbar_hits| try toolbar_hits.append(.{ .start = self.x + start, .end = self.x + start + 3, .id = title_control.overflow_id, .enabled = true, .include_navigation = visible_primary < primary_count });
            }
            return null;
        }
        if (legacy_action) {
            const action = options.title_action.?;
            const start = cols - 2;
            const paint = if (action.active)
                title_action_active_style
            else if (action.hovered)
                title_action_hover_style
            else
                title_action_style;
            if (action.dropdown) |chevron| {
                try self.fill(layout_cols, legacy_width, paint);
                _ = try self.label(layout_cols + 1, action.glyphs, 1, paint);
                _ = try self.label(cols - 1, chevron, 1, paint);
                return .{ .start = self.x + layout_cols, .end = self.x + cols, .dropdown_start = self.x + cols - 2 };
            }
            try self.fill(start - 1, 3, paint);
            var offset: usize = 0;
            var cell = start;
            while (offset < action.glyphs.len and cell < cols) {
                const decoded = ui.dom.decodeAt(action.glyphs, offset);
                if (decoded.len == 0) break;
                try self.glyph(cell, decoded.cp, paint);
                cell += 1;
                offset += decoded.len;
            }
            return .{ .start = self.x + start, .end = self.x + cell };
        }
        return null;
    }
};

/// Upstream `.monaco-drag-image` caps the label image at 120px; the terminal
/// equivalent is this cell width (the old cell drag image used the same cap).
pub const drag_image_max_width: usize = 18;

/// Width of the label-only drag image: `min(text + 2, 18)`, like upstream
/// `applyDragImage` and the cell image it replaced.
pub fn dragImageWidth(label: []const u8) usize {
    var text_width: usize = 0;
    var offset: usize = 0;
    while (offset < label.len and text_width < drag_image_max_width) {
        const decoded = ui.dom.decodeAt(label, offset);
        text_width += ui.dom.defaultMeasureWidth(decoded.cp);
        offset += decoded.len;
    }
    return @min(text_width + 2, drag_image_max_width);
}

/// The drag image contents: either the dragged tab's row (upstream uses the
/// tab element as the drag image when sizing is not `shrink`) or a label-only
/// image (the `applyDragImage` path used for multiple selected editors).
pub const DragImage = struct {
    label: []const u8 = "",
    /// The tab's icon/label/dirty/close cells; null builds the label image.
    tab: ?TabInfo = null,
    width: usize,
    /// The dragged tab is the group's active tab.
    active: bool = true,
    close_button_left: bool = false,
};

/// Draws the one-row drag image under `root`, which the drop target already
/// positioned on the window overlay surface. This is the DOM replacement for
/// `editorTabsControl.applyDragImage` and for the captured tab row: the same
/// tab theme colors, icon, truncated label and dirty/close cell.
pub fn drawDragImage(
    doc: *ui.Document,
    root: *ui.Node,
    image: DragImage,
    palette: ?*const theme_colors_mod.ThemeColors,
    cell_borders: bool,
) !void {
    if (image.width == 0) return;
    var dom = TabDom.init(doc, root, 0, 0, image.width, 1);
    if (dom.width == 0) return;
    const width = dom.width;

    if (image.tab) |tab| {
        const paint = dragTabPaint(tab, image.active, palette);
        try dom.fill(0, width, paint);
        var cursor: usize = 1 + if (image.close_button_left) closeWidth(tab) else 0;
        if (cursor + 2 <= width -| (if (image.close_button_left) 0 else closeWidth(tab))) {
            if (tab.icon_text) |text| {
                const cells = textWidth(text);
                _ = try dom.label(cursor, text, cells, .{
                    .fg = ui.cell.packColor(tab.icon_fg orelse .{ .r = 204, .g = 204, .b = 204 }),
                    .bg = paint.bg,
                });
                cursor += cells;
                try dom.glyph(cursor, ' ', paint);
                cursor += 1;
            } else if (iconFor(tab)) |icon| {
                try dom.glyph(cursor, icon.glyph, .{
                    .fg = ui.cell.packColor(icon.color),
                    .bg = paint.bg,
                });
                cursor += 1;
                try dom.glyph(cursor, ' ', paint);
                cursor += 1;
            }
        }
        const reserved_close = closeWidth(tab);
        const label_end = if (image.close_button_left) width -| 1 else width -| reserved_close -| 1;
        const label_cells = label_end -| cursor;
        var label_paint = paint;
        if (!tab.pinned) label_paint.attrs |= ui.cell.Attr.italic;
        const drawn = try dom.label(cursor, tab.label, label_cells, label_paint);
        if (drawn < textWidth(tab.label) and cursor + drawn < label_end) {
            try dom.glyph(cursor + drawn, 0x2026, label_paint);
        }
        // The strip shows the close action on the active, hovered or dirty tab;
        // the drag image has no hover, so it mirrors the active/dirty states.
        if (reserved_close == 2 and width >= 4 and (image.active or tab.dirty)) {
            const close_col = if (image.close_button_left) 0 else width - 2;
            const close_icon = if (tab.dirty)
                icon_presentation.codicon(codicons.Codicon.circleFilled, "●")
            else
                icon_presentation.codicon(codicons.Codicon.close, "×");
            const close_text = resolvedIconText(palette, close_icon);
            const close_paint = if (tab.dirty)
                PaintStyle{
                    .fg = ui.cell.packColor(if (palette) |colors| colors.color("gitDecoration.modifiedResourceForeground", .{ 230, 170, 70 }) else .{ .r = 230, .g = 170, .b = 70 }),
                    .bg = paint.bg,
                    .attrs = ui.cell.Attr.bold,
                }
            else
                PaintStyle{ .fg = paint.fg, .bg = paint.bg };
            _ = try dom.label(close_col, close_text, 1, close_paint);
        }
        return;
    }

    const fg: ui.Color = if (palette) |colors| colors.color("list.activeSelectionForeground", .{ 255, 255, 255 }) else .{ .r = 255, .g = 255, .b = 255 };
    const bg: ui.Color = if (palette) |colors| colors.color("list.activeSelectionBackground", .{ 4, 57, 94 }) else .{ .r = 4, .g = 57, .b = 94 };
    const paint: PaintStyle = .{ .fg = ui.cell.packColor(fg), .bg = ui.cell.packColor(bg) };
    try dom.fill(0, width, paint);
    const drawn = try dom.label(1, image.label, width -| 2, paint);
    if (drawn < textWidth(image.label) and 1 + drawn < width) {
        try dom.glyph(1 + drawn, 0x2026, paint);
    }
    if (cell_borders) {
        // Upstream draws a 1px outline; the protocol stroke is one cell wide.
        var style = root.style().*;
        style.border = .all(1);
        style.border_style = .single;
        style.border_color = if (palette) |colors| colors.color("list.focusOutline", .{ 0, 127, 212 }) else ui.Color{ .r = 0, .g = 127, .b = 212 };
        root.setStyle(style);
    }
}

/// The tab's strip colors, reduced to the states a drag image can show: the
/// dragged tab is active or an inactive selected tab. Unfocused-group hover
/// variants are irrelevant because the drag starts in the focused group.
fn dragTabPaint(tab: TabInfo, active: bool, palette: ?*const theme_colors_mod.ThemeColors) PaintStyle {
    if (palette) |colors| {
        if (active) return .{
            .fg = ui.cell.packColor(colors.color("tab.activeForeground", .{ 245, 245, 245 })),
            .bg = ui.cell.packColor(colors.color("tab.activeBackground", .{ 30, 30, 30 })),
            .attrs = ui.cell.Attr.bold,
        };
        if (tab.selected) return .{
            .fg = ui.cell.packColor(colors.color("tab.selectedForeground", .{ 245, 245, 245 })),
            .bg = ui.cell.packColor(colors.color("tab.selectedBackground", .{ 55, 55, 61 })),
        };
        return .{
            .fg = ui.cell.packColor(colors.color("tab.inactiveForeground", .{ 150, 150, 150 })),
            .bg = ui.cell.packColor(colors.color("tab.inactiveBackground", .{ 37, 37, 38 })),
        };
    }
    if (active) return base_active_style;
    if (tab.selected) return .{
        .fg = ui.cell.packColor(.{ .r = 245, .g = 245, .b = 245 }),
        .bg = ui.cell.packColor(.{ .r = 55, .g = 55, .b = 61 }),
    };
    return base_inactive_style;
}

fn textPaint(paint: PaintStyle) ui.Style {
    return .{
        .color = if (paint.fg == 0) null else ui.cell.unpackColor(paint.fg),
        .bold = paint.attrs & ui.cell.Attr.bold != 0,
        .italic = paint.attrs & ui.cell.Attr.italic != 0,
        .underline = paint.attrs & ui.cell.Attr.underline != 0,
        .strikethrough = paint.attrs & ui.cell.Attr.strikethrough != 0,
        .dim = paint.attrs & ui.cell.Attr.dim != 0,
        .reverse = paint.attrs & ui.cell.Attr.inverse != 0,
    };
}

/// Drops the strip's retained subtree and hit caches, for a group whose title
/// row is hidden or has no editors.
pub fn clearDom(pane: TabStrip, doc: *ui.Document) void {
    pane.title_action_hit.* = null;
    pane.toolbar_hits.clearRetainingCapacity();
    pane.hits.clearRetainingCapacity();
    if (pane.tab_dom_root.*) |root| {
        doc.destroy(root);
        pane.tab_dom_root.* = null;
    }
}

pub fn redraw(pane: TabStrip, doc: *ui.Document, options: RedrawOptions) !void {
    if (!pane.visible) {
        clearDom(pane, doc);
        return;
    }
    const x = ui.cell.snap(pane.rect.x);
    const y = ui.cell.snap(pane.rect.y);
    const width = ui.cell.snap(pane.rect.w);
    if (y >= doc.rows or x >= doc.cols or width == 0) {
        pane.title_action_hit.* = null;
        pane.toolbar_hits.clearRetainingCapacity();
        pane.hits.clearRetainingCapacity();
        return;
    }
    var arena = std.heap.ArenaAllocator.init(pane.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var ordered: std.ArrayList(*Tab) = .empty;
    try pane.ordered_tabs(pane.context, scratch, &ordered);
    const close_button = stringSetting(options.configuration, "workbench.editor.tabCloseButton", "right");
    const infos = try computeTabLabels(scratch, pane, ordered.items, options, tabCloseButtonVisible(close_button));
    var hovered_index: ?usize = null;
    if (options.hovered_tab != null) {
        for (ordered.items, 0..) |tab, index| {
            if (tab == options.hovered_tab.?) {
                hovered_index = index;
                break;
            }
        }
    }
    const active_tab = pane.active;
    const title_action: ?TitleAction = if (active_tab) |tab| blk: {
        if (tab.terminal_control != null) {
            const add = resolvedIconText(options.palette, icon_presentation.codicon(codicons.Codicon.add, "+"));
            const chevron = resolvedIconText(options.palette, icon_presentation.codicon(codicons.Codicon.chevronDown, "⌄"));
            break :blk .{
                .glyphs = add,
                .dropdown = chevron,
                .hovered = options.title_hovered,
            };
        }
        if (tab.text_editor_header != null) break :blk .{
            .glyphs = resolvedIconText(options.palette, icon_presentation.codicon(codicons.Codicon.refresh, "↻")),
            .hovered = options.title_hovered,
        };
        if (tab.markdown_preview != null) break :blk .{
            .glyphs = resolvedIconText(options.palette, icon_presentation.codicon(codicons.Codicon.code, "<>")),
            .hovered = options.title_hovered,
        };
        if (!tab.isMarkdown()) break :blk null;
        break :blk .{
            .glyphs = resolvedIconText(options.palette, icon_presentation.codicon(codicons.Codicon.openPreview, "◫⌕")),
            .hovered = options.title_hovered,
        };
    } else null;

    // The group's title node owns the tab row; the retained strip root sits at
    // its top-left corner. `pane.dom` is created by the group's layout pass.
    const title = pane.title orelse {
        pane.title_action_hit.* = null;
        pane.toolbar_hits.clearRetainingCapacity();
        pane.hits.clearRetainingCapacity();
        return;
    };
    if (pane.tab_dom_root.* == null or pane.tab_dom_root.*.?.parent != title or pane.tab_dom_root.*.?.document != doc) {
        if (pane.tab_dom_root.*) |old| old.document.destroy(old);
        pane.tab_dom_root.* = try doc.createElement(.div);
        _ = try title.appendChild(pane.tab_dom_root.*.?);
    }
    const root = pane.tab_dom_root.*.?;
    doc.destroyChildren(root);

    var tab_dom = TabDom.init(doc, root, x, y, width, 1);
    if (tab_dom.width == 0) {
        pane.title_action_hit.* = null;
        pane.toolbar_hits.clearRetainingCapacity();
        pane.hits.clearRetainingCapacity();
        return;
    }
    const background = stripBackground(options.palette);
    const root_style = ui.Style{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(tab_dom.width) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
        .background = if (background.bg == 0) null else ui.cell.unpackColor(background.bg),
        .color = if (background.fg == 0) null else ui.cell.unpackColor(background.fg),
    };
    if (!std.meta.eql(root.asElement().style, root_style)) root.setStyle(root_style);

    pane.title_action_hit.* = try tab_dom.drawDom(
        infos,
        if (active_tab) |active| std.mem.indexOfScalar(*Tab, ordered.items, active) orelse 0 else 0,
        pane.hits,
        .{
            .group_active = options.group_active,
            .hovered = hovered_index,
            .close_button_left = std.mem.eql(u8, close_button, "left"),
            .tab_sizing = tabSizing(options.configuration),
            .title_action = title_action,
            .title_toolbar = pane.title_control,
            .toolbar_hits = pane.toolbar_hits,
            .toolbar_hovered = options.toolbar_hovered,
            .drop_index = options.drop_index,
            .cell_borders = options.cell_borders,
        },
        options.palette,
    );
}

fn computeTabLabels(scratch: std.mem.Allocator, pane: TabStrip, ordered: []const *Tab, options: RedrawOptions, close_visible: bool) ![]TabInfo {
    const format = stringSetting(options.configuration, "workbench.editor.labelFormat", "default");
    const verbosity: editor.Verbosity = if (std.mem.eql(u8, format, "short")) .SHORT else if (std.mem.eql(u8, format, "long")) .LONG else .MEDIUM;
    const shorten_duplicates = verbosity == .MEDIUM and !std.mem.eql(u8, format, "medium");
    const infos = try scratch.alloc(TabInfo, ordered.len);
    var duplicates: std.StringArrayHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    const icons: file_icon.FileIconThemeData = if (options.theme_service) |service| service.getFileIconTheme() else .{};
    for (ordered, infos, 0..) |tab, *info, index| {
        info.* = baseTabInfo(tab, options.palette, icons, close_visible);
        info.pinned = pane.group.model.isPinned(.{ .editor = tab.input });
        info.sticky = pane.group.model.isSticky(.{ .editor = tab.input });
        info.selected = pane.group.model.isSelected(.{ .editor = tab.input });
        const name = info.label;
        const description = (try tabDescription(scratch, tab, verbosity, options.workspace)) orelse continue;
        info.description = description;
        if (shorten_duplicates) {
            const names = try duplicates.getOrPut(scratch, name);
            if (!names.found_existing) names.value_ptr.* = .empty;
            try names.value_ptr.append(scratch, index);
        }
    }
    for (duplicates.values()) |indices| try shortenTabLabels(scratch, ordered, infos, indices.items, options.workspace);
    return infos;
}

fn tabDescription(scratch: std.mem.Allocator, tab: *const Tab, verbosity: editor.Verbosity, workspace: *const Workspace) !?[]const u8 {
    if (tab.input.getDescription(verbosity)) |description| return description;
    if (tab.text_editor_header != null or tab.markdown_panel != null or tab.terminal_control != null) return null;
    return resource_input.getDescription(scratch, tab.editor.path, verbosity, workspace);
}

fn shortenTabLabels(scratch: std.mem.Allocator, tabs: []const *Tab, infos: []TabInfo, indices: []const usize, workspace: *const Workspace) !void {
    const force_description = editor.EditorInputCapabilities.ForceDescription;
    if (indices.len == 1) {
        if (!tabs[indices[0]].input.hasCapability(force_description)) infos[indices[0]].description = "";
        return;
    }
    var descriptions: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var use_long = false;
    for (indices) |index| {
        const long = (try tabDescription(scratch, tabs[index], .LONG, workspace)) orelse "";
        const entry = try descriptions.getOrPut(scratch, infos[index].description);
        if (entry.found_existing and !std.mem.eql(u8, entry.value_ptr.*, long)) use_long = true;
        entry.value_ptr.* = long;
    }
    if (use_long) {
        descriptions.clearRetainingCapacity();
        for (indices) |index| {
            infos[index].description = (try tabDescription(scratch, tabs[index], .LONG, workspace)) orelse "";
            try descriptions.put(scratch, infos[index].description, "");
        }
    }
    if (descriptions.count() == 1) {
        for (indices) |index| {
            if (!tabs[index].input.hasCapability(force_description)) infos[index].description = "";
        }
        return;
    }
    const paths = try scratch.alloc(?[]const u8, descriptions.count());
    for (descriptions.keys(), paths) |key, *path| path.* = key;
    const shortened = try @import("../../../../base/common/labels.zig").shorten(scratch, paths, std.fs.path.sep);
    for (indices) |index| infos[index].description = shortened[descriptions.getIndex(infos[index].description).?] orelse "";
}

fn revealFirst(count: usize, widths: []const usize, active: usize, cols: usize) usize {
    // Keep the active tab visible even when it is wider than the available
    // cells; otherwise the leading tabs would win and the active one would be
    // clipped away.
    var first: usize = active;
    var used: usize = 0;
    var index = active + 1;
    while (index > 0) {
        index -= 1;
        const separator: usize = if (used > 0) 1 else 0;
        const extra = widths[index] + separator;
        if (used + extra > cols) break;
        used += extra;
        first = index;
    }
    _ = count;
    return first;
}

/// Returns the tab index at `col` in the strip painted by `draw`.
pub fn hitAt(hits: []const Hit, col: usize) ?usize {
    for (hits) |hit| {
        if (col >= hit.start and col < hit.end) return hit.index;
    }
    return null;
}

/// Returns the tab index whose close cell contains `col`.
pub fn closeHitAt(hits: []const Hit, col: usize) ?usize {
    for (hits) |hit| {
        const start = hit.close_start orelse continue;
        const end = hit.close_end orelse continue;
        if (col >= start and col < end) return hit.index;
    }
    return null;
}

/// Ordered insertion index for a tab drag at `col`, the terminal reduction of
/// upstream `getTabDragOverLocation` + `computeDropTarget`. The pointer's tab
/// half chooses before/after that tab; the leading ellipsis and the gaps map
/// to the next visible tab; the trailing strip maps to `tab_count`.
pub fn dropIndexAt(hits: []const Hit, col: usize, tab_count: usize) usize {
    if (hits.len == 0) return 0;
    for (hits) |hit| {
        if (col >= hit.start and col < hit.end) {
            const midpoint = (hit.end - hit.start) / 2;
            const after = col - hit.start > midpoint;
            return @min(hit.index + @as(usize, @intFromBool(after)), tab_count);
        }
        if (col < hit.start) return @min(hit.index, tab_count);
    }
    return tab_count;
}

const DropBoundary = struct {
    cell: usize,
    segment: u12,
    /// The first free cell after the boundary, used by the glyph fallback.
    free_cell: usize,
};

fn dropBoundary(hits: []const Hit, drop_index: usize) ?DropBoundary {
    if (hits.len == 0) return null;
    if (drop_index < hits[0].index) {
        return .{
            .cell = hits[0].start,
            .segment = ui.cell_border.Segment.left,
            .free_cell = hits[0].start,
        };
    }
    for (hits) |hit| {
        if (hit.index == drop_index) {
            return .{
                .cell = hit.start,
                .segment = ui.cell_border.Segment.left,
                .free_cell = hit.start,
            };
        }
        if (hit.index > drop_index) break;
    }
    const last = hits[hits.len - 1];
    if (last.end == 0) return null;
    return .{
        .cell = last.end - 1,
        .segment = ui.cell_border.Segment.right,
        .free_cell = last.end,
    };
}

pub fn tabCloseButtonVisible(setting: []const u8) bool {
    return !std.mem.eql(u8, setting, "off");
}
