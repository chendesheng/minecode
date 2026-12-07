//! A form of drop-down lists built from the DOM `select` and `option`
//! elements. Tab moves between the controls, Up/Down changes the value while a
//! control is focused, Enter/Space opens the list, Up/Down/Home/End move the
//! highlight, Enter/Space commits, Escape closes without committing and typing
//! a letter jumps to the next option with that initial. A pointer click opens a
//! control and clicking a row selects it; clicking elsewhere closes the list.
//!
//! The Density control uses the borderless one-row style; the bordered selects
//! below it are three rows including the frame. The status line shows the
//! last `input`/`change` event, which a listener on the select element receives
//! exactly as a browser form would. Press `q` (or
//! Ctrl-Q) to exit; the examples loop reads stdin so a pipe can drive it too.
//!
//! Run with `cd ui && zig build example-select`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const Allocator = std.mem.Allocator;

const background = common.rgb(16, 16, 22);
const panel = common.rgb(24, 24, 32);
const foreground = common.rgb(220, 220, 235);
const dim = common.rgb(140, 140, 160);
const border = common.rgb(70, 70, 90);
const focus_border = common.rgb(120, 160, 245);
const accent = common.rgb(62, 82, 132);
const popup_background = common.rgb(30, 30, 40);
const popup_selected = common.rgb(48, 54, 80);
const popup_hover = common.rgb(42, 42, 56);
const disabled_color = common.rgb(105, 105, 122);

const field_labels = [_][]const u8{ "Theme", "Font size", "Language" };
const select_width = 24;

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const example = try selectExample(allocator);
    defer if (example.deinit) |destroy_scene| destroy_scene(example.context);
    try common.runInteractive(allocator, init.io, example);
}

pub fn selectExample(allocator: Allocator) !common.Example {
    const app = try allocator.create(App);
    app.* = .{ .allocator = allocator };
    errdefer app.destroy();
    try app.configure();
    return .{
        .title = "select",
        .context = app,
        .build = build,
        .deinit = deinit,
        .wants_keys = true,
    };
}

fn deinit(context: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    app.destroy();
}

const Field = struct {
    app: *App,
    label: []const u8,
    select: *ui.Select,
};

const App = struct {
    allocator: Allocator,
    theme: ui.Select = undefined,
    size: ui.Select = undefined,
    language: ui.Select = undefined,
    sync: ui.Select = undefined,
    density: ui.Select = undefined,
    fields: [field_labels.len]Field = undefined,
    density_field: Field = undefined,
    status: *ui.Node = undefined,
    status_buffer: [192]u8 = undefined,
    index_buffer: [16]u8 = undefined,
    changes: usize = 0,
    last_kind: ui.UiEventKind = .change,
    last_label: []const u8 = "none",

    fn configure(self: *App) !void {
        // Initialize every widget before the first fallible call so `destroy`
        // can always deinitialize them.
        self.theme = ui.Select.init(self.allocator);
        self.size = ui.Select.init(self.allocator);
        self.language = ui.Select.init(self.allocator);
        self.sync = ui.Select.init(self.allocator);
        self.density = ui.Select.init(self.allocator);

        try self.theme.setOptions(&.{
            .{ .label = "Auto", .value = "auto" },
            .{ .label = "Light", .value = "light" },
            .{ .label = "Dark", .value = "dark" },
            .{ .label = "High contrast", .value = "hc", .disabled = true },
        });
        _ = self.theme.select(2);

        try self.size.setOptions(&.{
            .{ .label = "12 px", .value = "12" },
            .{ .label = "13 px", .value = "13" },
            .{ .label = "14 px", .value = "14" },
            .{ .label = "16 px", .value = "16" },
            .{ .label = "18 px", .value = "18" },
            .{ .label = "24 px", .value = "24" },
        });
        _ = self.size.select(2);

        try self.language.setOptions(&.{
            .{ .label = "TypeScript", .value = "ts" },
            .{ .label = "Rust", .value = "rust" },
            .{ .label = "Zig", .value = "zig" },
            .{ .label = "C++", .value = "cpp" },
            .{ .label = "COBOL", .value = "cobol", .disabled = true },
        });
        _ = self.language.select(2);

        try self.sync.setOptions(&.{
            .{ .label = "Off", .value = "off" },
        });
        self.sync.setEnabled(false);

        try self.density.setOptions(&.{
            .{ .label = "Compact", .value = "compact" },
            .{ .label = "Cozy", .value = "cozy" },
            .{ .label = "Spacious", .value = "spacious" },
        });
        _ = self.density.select(1);

        for ([_]*ui.Select{ &self.theme, &self.size, &self.language, &self.sync, &self.density }, 0..) |select, index| {
            select.color = foreground;
            select.background = panel;
            select.border_color = border;
            select.focus_border_color = focus_border;
            select.disabled_color = disabled_color;
            select.marker_color = dim;
            select.popup_background = popup_background;
            select.popup_color = foreground;
            select.popup_border_color = border;
            select.popup_selected_background = popup_selected;
            select.popup_selected_color = foreground;
            select.popup_active_background = accent;
            select.popup_active_color = common.rgb(255, 255, 255);
            select.popup_hover_background = popup_hover;
            select.popup_disabled_color = disabled_color;
            if (index < field_labels.len) {
                self.fields[index] = .{ .app = self, .label = field_labels[index], .select = select };
            }
        }

        // The borderless control is one row high with no border; it uses a
        // focused background instead of a focus border.
        self.density.borderless = true;
        self.density.focus_background = common.rgb(46, 52, 76);
        self.density_field = .{ .app = self, .label = "Density", .select = &self.density };
    }

    fn destroy(self: *App) void {
        self.theme.deinit();
        self.size.deinit();
        self.language.deinit();
        self.sync.deinit();
        self.density.deinit();
        self.allocator.destroy(self);
    }

    fn updateStatus(self: *App) void {
        const index = self.theme.selectedIndex();
        const index_text = if (index) |value|
            std.fmt.bufPrint(&self.index_buffer, "{d}", .{value}) catch "?"
        else
            "-1";
        const label = if (index) |value|
            self.theme.items.items[value].label
        else
            "-";
        const text = std.fmt.bufPrint(
            &self.status_buffer,
            " theme={s} ({s})  selectedIndex={s}  changes={d}  last: {s} {s}",
            .{
                label,
                self.theme.value(),
                index_text,
                self.changes,
                @tagName(self.last_kind),
                self.last_label,
            },
        ) catch return;
        self.status.setTextBorrowed(text);
    }

    fn onChange(self: *App, field: *Field, event: *ui.UiEvent) void {
        if (event.kind == .change) self.changes += 1;
        self.last_kind = event.kind;
        self.last_label = field.label;
        self.updateStatus();
    }
};

fn onFieldEvent(context: ?*anyopaque, event: *ui.UiEvent) void {
    const field: *Field = @ptrCast(@alignCast(context orelse return));
    field.app.onChange(field, event);
}

fn build(
    context: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    size: common.Size,
) !void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    app.changes = 0;
    app.last_label = "none";

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = background,
        .overflow = .hidden,
    });

    _ = try common.addLabel(doc, root, "select / option", .{
        .position = .absolute,
        .left = .{ .cells = 3 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 40 },
        .height = .{ .cells = 1 },
    }, .{
        .color = foreground,
        .bold = true,
    });

    _ = try common.addLabel(doc, root, "DOM select and option elements with a terminal drop-down", .{
        .position = .absolute,
        .left = .{ .cells = 3 },
        .top = .{ .cells = 2 },
        .width = .{ .cells = 70 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{
        .color = dim,
    });

    _ = try common.addLabel(
        doc,
        root,
        "Tab focus  \u{00b7}  \u{2191}/\u{2193} change  \u{00b7}  Enter/Space open  \u{00b7}  Esc cancel  \u{00b7}  letter jump  \u{00b7}  q quit",
        .{
            .position = .absolute,
            .left = .{ .cells = 3 },
            .top = .{ .cells = 3 },
            .width = .{ .cells = 90 },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        },
        .{ .color = dim, .dim = true },
    );

    const form_top: usize = 6;
    for (&app.fields, 0..) |*field, index| {
        const top = form_top + index * 3;
        _ = try common.addLabel(doc, root, field.label, .{
            .position = .absolute,
            .left = .{ .cells = 4 },
            .top = .{ .cells = @floatFromInt(top + 1) },
            .width = .{ .cells = 12 },
            .height = .{ .cells = 1 },
        }, .{
            .color = if (field.select.enabled) foreground else disabled_color,
        });

        const element = try field.select.build(doc, select_width);
        try element.setStyle(element.style().merge(.{
            .position = .absolute,
            .left = .{ .cells = 18 },
            .top = .{ .cells = @floatFromInt(top) },
        }));
        _ = try root.appendChild(element);
        try element.addEventListener(.{
            .context = field,
            .input = onFieldEvent,
            .change = onFieldEvent,
        });
    }

    // A disabled select is not focusable and ignores pointer and keyboard
    // input, like the DOM attribute.
    _ = try common.addLabel(doc, root, "Sync", .{
        .position = .absolute,
        .left = .{ .cells = 4 },
        .top = .{ .cells = @floatFromInt(form_top + app.fields.len * 3 + 1) },
        .width = .{ .cells = 12 },
        .height = .{ .cells = 1 },
    }, .{ .color = disabled_color });

    const sync_element = try app.sync.build(doc, select_width);
    try sync_element.setStyle(sync_element.style().merge(.{
        .position = .absolute,
        .left = .{ .cells = 18 },
        .top = .{ .cells = @floatFromInt(form_top + app.fields.len * 3) },
    }));
    _ = try root.appendChild(sync_element);

    // A borderless select occupies exactly one row, for toolbars and compact
    // rows; the focused background is its focus cue.
    _ = try common.addLabel(doc, root, "Density", .{
        .position = .absolute,
        .left = .{ .cells = 4 },
        .top = .{ .cells = 4 },
        .width = .{ .cells = 12 },
        .height = .{ .cells = 1 },
    }, .{ .color = foreground });

    // The borderless control adds no border cells, so two extra content cells
    // keep its outer width aligned with the bordered selects above.
    const density_element = try app.density.build(doc, select_width + 2);
    try density_element.setStyle(density_element.style().merge(.{
        .position = .absolute,
        .left = .{ .cells = 18 },
        .top = .{ .cells = 4 },
    }));
    _ = try root.appendChild(density_element);
    try density_element.addEventListener(.{
        .context = &app.density_field,
        .input = onFieldEvent,
        .change = onFieldEvent,
    });

    const status_bar = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = @floatFromInt(size.height -| 1) },
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
        .background = common.rgb(36, 36, 48),
    });
    app.status = try common.addText(doc, status_bar, "", .{
        .color = foreground,
    });
    app.updateStatus();

    // Start on the first field so a keyboard user can drive the form at once.
    app.fields[0].select.focused = true;
    _ = doc.focus(app.fields[0].select.currentElement() orelse return);
}
