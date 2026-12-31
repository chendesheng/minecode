//! Single-line input fields in both structural styles. The top "Filter" field
//! is the dense borderless one-row form used in toolbars; the framed fields
//! below it draw a one-cell border ring and use a focus border color, and the
//! last one is disabled. Tab moves between the enabled fields, typing edits the
//! focused one, Enter and Escape report through the input callbacks, and the
//! status line shows the last change event. `q` is text in this scene; press
//! Ctrl-Q to exit.
//!
//! Run with `cd ui && zig build example-inputbox`.

const std = @import("std");
const ui = @import("ui");
const common = @import("common.zig");

const Allocator = std.mem.Allocator;

const background = common.rgb(16, 16, 22);
const panel = common.rgb(24, 24, 32);
const focus_panel = common.rgb(34, 38, 54);
const foreground = common.rgb(220, 220, 235);
const dim = common.rgb(140, 140, 160);
const border = common.rgb(70, 70, 90);
const focus_border = common.rgb(120, 160, 245);
const accent = common.rgb(62, 82, 132);
const white = common.rgb(255, 255, 255);

const FieldKind = enum { filter, name, email, password, disabled };
const kinds = [_]FieldKind{ .filter, .name, .email, .password, .disabled };
const labels = [_][]const u8{ "Filter", "Name", "Email", "Password", "Disabled" };
const form_fields = [_]FieldKind{ .name, .email, .password, .disabled };

const field_width = 30;
const field_left = 18;
const form_top = 7;
const form_step = 4;

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const example = try inputboxExample(allocator);
    defer if (example.deinit) |destroy_scene| destroy_scene(example.context);
    try common.runInteractive(allocator, init.io, example);
}

pub fn inputboxExample(allocator: Allocator) !common.Example {
    const app = try allocator.create(App);
    app.* = .{ .allocator = allocator };
    errdefer app.destroy();
    try app.configure();
    return .{
        .title = "inputbox",
        .context = app,
        .build = build,
        .deinit = deinit,
        .wants_keys = true,
        .rebuild_after_event = true,
        // The scene types text, so only Ctrl-Q quits.
        .quit_on_q = false,
    };
}

fn deinit(context: ?*anyopaque) void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    app.destroy();
}

const Field = struct {
    app: *App,
    kind: FieldKind,
    label: []const u8,
    input: *ui.InputBox,
};

const App = struct {
    allocator: Allocator,
    inputs: [kinds.len]ui.InputBox = undefined,
    fields: [kinds.len]Field = undefined,
    active: FieldKind = .filter,
    changes: usize = 0,
    last_event: []const u8 = "none",
    last_field: []const u8 = "-",
    value_buffer: [96]u8 = undefined,
    value_len: usize = 0,
    status_buffer: [192]u8 = undefined,
    configured: bool = false,

    fn configure(self: *App) !void {
        for (&self.inputs, 0..) |*input, index| {
            input.* = ui.InputBox.init(self.allocator);
            self.fields[index] = .{
                .app = self,
                .kind = kinds[index],
                .label = labels[index],
                .input = input,
            };
        }
        self.configured = true;

        for (&self.inputs, 0..) |*input, index| {
            input.color = foreground;
            input.placeholder_color = dim;
            input.selection_background = accent;
            input.selection_foreground = white;
            input.callback_context = &self.fields[index];
            input.on_change = onChange;
            input.on_enter = onEnter;
            input.on_escape = onEscape;
        }

        // The dense default: one row, no border, and a focus background.
        self.inputs[0].placeholder = "Filter commands";
        self.inputs[0].placeholder_when_focused = true;
        self.inputs[0].background = panel;
        self.inputs[0].focus_background = focus_panel;

        // Framed form controls: border ring, padding and a focus border.
        for (self.inputs[1..]) |*input| {
            input.borderless = false;
            input.background = panel;
            input.border_color = border;
            input.focus_border_color = focus_border;
        }
        self.inputs[2].placeholder = "ada@example.com";
        self.inputs[2].placeholder_when_focused = true;
        self.inputs[3].placeholder = "Password";
        self.inputs[3].placeholder_when_focused = true;
        self.inputs[3].password = true;
        try self.inputs[1].setValue("Ada Lovelace");

        // A disabled field rejects keys and pointer input, like the DOM
        // attribute; Tab skips it.
        try self.inputs[4].setValue("Read-only value");
        self.inputs[4].setEnabled(false);
        // Seed the initial value without reporting it as a user change.
        self.changes = 0;
        self.last_event = "none";
        self.last_field = "-";
        self.value_len = 0;
    }

    fn destroy(self: *App) void {
        if (self.configured) {
            for (&self.inputs) |*input| input.deinit();
        }
        self.allocator.destroy(self);
    }

    fn record(self: *App, field: *Field, event: []const u8, value: []const u8) void {
        self.last_event = event;
        self.last_field = field.label;
        self.value_len = 0;
        // A password value is masked in the model, but never echo it anyway.
        if (field.input.password) return;
        const length = @min(value.len, self.value_buffer.len);
        @memcpy(self.value_buffer[0..length], value[0..length]);
        self.value_len = length;
    }

    fn statusText(self: *App) []const u8 {
        const active = labelOf(self.active);
        if (self.value_len > 0) {
            return std.fmt.bufPrint(
                &self.status_buffer,
                " last: {s} {s} \"{s}\"   changes={d}   active: {s}   \u{00b7}   Ctrl-Q quit",
                .{
                    self.last_event,
                    self.last_field,
                    self.value_buffer[0..self.value_len],
                    self.changes,
                    active,
                },
            ) catch "";
        }
        return std.fmt.bufPrint(
            &self.status_buffer,
            " last: {s} {s}   changes={d}   active: {s}   \u{00b7}   Ctrl-Q quit",
            .{ self.last_event, self.last_field, self.changes, active },
        ) catch "";
    }
};

fn labelOf(kind: FieldKind) []const u8 {
    return labels[@backingInt(kind)];
}

fn onChange(context: ?*anyopaque, value: []const u8) void {
    const field: *Field = @ptrCast(@alignCast(context orelse return));
    field.app.changes += 1;
    field.app.record(field, "change", value);
}

fn onEnter(context: ?*anyopaque) void {
    const field: *Field = @ptrCast(@alignCast(context orelse return));
    field.app.record(field, "enter", field.input.getValue());
}

fn onEscape(context: ?*anyopaque) void {
    const field: *Field = @ptrCast(@alignCast(context orelse return));
    field.app.record(field, "escape", "");
}

fn onFieldFocus(context: ?*anyopaque, _: *ui.FocusEvent) void {
    const field: *Field = @ptrCast(@alignCast(context orelse return));
    field.app.active = field.kind;
}

fn build(
    context: ?*anyopaque,
    doc: *ui.Document,
    parent: *ui.Node,
    size: common.Size,
) !void {
    const app: *App = @ptrCast(@alignCast(context orelse return));
    if (doc.viewport.mode == .gui) {
        try buildGui(app, doc, parent);
        return;
    }

    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = background,
        .overflow = .hidden,
    });

    _ = try common.addLabel(doc, root, "input box", .{
        .position = .absolute,
        .left = .{ .cells = 3 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 40 },
        .height = .{ .cells = 1 },
    }, .{
        .color = foreground,
        .bold = true,
    });

    _ = try common.addLabel(doc, root, "dense and framed single-line fields", .{
        .position = .absolute,
        .left = .{ .cells = 3 },
        .top = .{ .cells = 2 },
        .width = .{ .cells = 60 },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
    }, .{ .color = dim });

    _ = try common.addLabel(
        doc,
        root,
        "Tab focus  \u{00b7}  type to edit  \u{00b7}  Enter/Esc report events  \u{00b7}  Ctrl-Q quit",
        .{
            .position = .absolute,
            .left = .{ .cells = 3 },
            .top = .{ .cells = 3 },
            .width = .{ .cells = 80 },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
        },
        .{ .color = dim, .dim = true },
    );

    const field_cells = @max(@min(field_width, size.width -| field_left), 8);
    const dense_top = 5;
    try appendField(app, doc, root, .filter, dense_top, 1, field_cells);

    for (form_fields, 0..) |kind, offset| {
        const top = form_top + offset * form_step;
        // Keep the fields clear of the status bar on short terminals.
        if (top + 3 > size.height -| 1) break;
        try appendField(app, doc, root, kind, top, 3, field_cells);
    }

    const status_bar = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = @floatFromInt(size.height -| 1) },
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
        .background = common.rgb(40, 40, 52),
    });
    _ = try common.addText(doc, status_bar, app.statusText(), .{ .color = foreground });
}

/// Adds one labeled field in a positioned holder. The holder bounds the dense
/// field (whose built root is `width: 100%`); a framed field spends four of
/// the cells on its border ring and padding.
fn appendField(
    app: *App,
    doc: *ui.Document,
    root: *ui.Node,
    kind: FieldKind,
    top: usize,
    height: usize,
    field_cells: usize,
) !void {
    const index = @backingInt(kind);
    const label_top = if (height > 1) top + 1 else top;

    _ = try common.addLabel(doc, root, labels[index], .{
        .position = .absolute,
        .left = .{ .cells = 4 },
        .top = .{ .cells = @floatFromInt(label_top) },
        .width = .{ .cells = 12 },
        .height = .{ .cells = 1 },
    }, .{ .color = foreground });

    const holder = try common.addBox(doc, root, .{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(field_left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(field_cells) },
        .height = .{ .cells = @floatFromInt(height) },
        .overflow = .hidden,
    });

    const field = &app.fields[index];
    app.inputs[index].focused = app.active == kind;
    const node = try app.inputs[index].build(doc, field_cells);
    _ = try holder.appendChild(node);
    try node.addEventListener(.{ .context = field, .focus = onFieldFocus });
    // Restore keyboard focus after a rebuild; the runner rebuilds after each
    // handled key or mouse action.
    if (app.active == kind) _ = doc.focus(node);
}

fn buildGui(
    app: *App,
    doc: *ui.Document,
    parent: *ui.Node,
) !void {
    const in_gallery = parent.getAttribute("data-gallery-chrome") != null;
    const root = try common.addBox(doc, parent, .{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .display = .flex,
        .flex_direction = .column,
        .background = common.rgb(18, 18, 22),
        .font_family = .system_ui,
        .font_size = 13.5,
        .overflow = .hidden,
    });

    const page = try common.addBox(doc, root, .{
        .display = .flex,
        .flex_direction = .column,
        .flex_grow = 1,
        .padding = .{ .top = if (in_gallery) 20 else 24, .right = 28, .bottom = 20, .left = 28, .unit = .px },
        .overflow = .hidden,
    });

    if (!in_gallery) {
        const title = try doc.createElement(.h1);
        try title.setStyle(.{
            .margin = .{ .bottom = .{ .px = 16 } },
            .color = common.rgb(242, 242, 248),
            .font_family = .system_ui,
            .flex_shrink = 0,
        });
        _ = try title.appendText("Text");
        _ = try page.appendChild(title);
    }

    // Native macOS Form card
    const card = try common.addBox(doc, page, .{
        .display = .flex,
        .flex_direction = .column,
        .max_width = .{ .px = 680 },
        .padding = .{ .top = 20, .right = 22, .bottom = 20, .left = 22, .unit = .px },
        .border = ui.EdgeDecl.allPx(1),
        .border_style = .rounded,
        .border_color = common.rgb(46, 46, 56),
        .border_radius = ui.style.CornerRadiiDecl.all(10),
        .box_shadow = .{
            .offset_y = 4.0,
            .blur_radius = 18.0,
            .color = .{ .r = 0, .g = 0, .b = 0, .a = 90 },
        },
        .background = common.rgb(24, 24, 30),
        .flex_shrink = 0,
    });

    const sec_form = try common.addBox(doc, card, .{
        .margin = .{ .bottom = .{ .px = 14 } },
        .flex_shrink = 0,
    });
    _ = try common.addText(doc, sec_form, "Form", .{
        .color = common.rgb(236, 236, 244),
        .bold = true,
        .font_family = .system_ui,
        .font_size = 14.0,
    });

    try appendGuiField(app, doc, card, .filter, "Compact dense toolbar field — Tab to move focus, Enter/Esc to report.");

    const divider = try common.addBox(doc, card, .{
        .height = .{ .px = 1 },
        .background = common.rgb(42, 42, 52),
        .margin = .{ .top = .{ .px = 4 }, .bottom = .{ .px = 14 } },
        .flex_shrink = 0,
    });
    _ = divider;

    for (form_fields) |kind| {
        const hint: ?[]const u8 = switch (kind) {
            .email => "Press Enter to submit or Escape to report cancel.",
            else => null,
        };
        try appendGuiField(app, doc, card, kind, hint);
    }

    // Bottom status bar
    const status_bar = try common.addBox(doc, root, .{
        .height = .{ .px = 28 },
        .display = .flex,
        .flex_direction = .row,
        .align_items = .center,
        .padding = .{ .left = 16, .right = 16, .unit = .px },
        .border = .{ .top = 1, .unit = .px },
        .border_color = common.rgb(42, 42, 52),
        .background = common.rgb(22, 22, 28),
        .font_family = .system_ui,
        .font_size = 12.0,
        .flex_shrink = 0,
    });
    _ = try common.addText(doc, status_bar, app.statusText(), .{
        .color = common.rgb(164, 164, 180),
        .white_space = .nowrap,
    });
}

fn appendGuiField(
    app: *App,
    doc: *ui.Document,
    card: *ui.Node,
    kind: FieldKind,
    helper_text: ?[]const u8,
) !void {
    const index = @backingInt(kind);
    const field = &app.fields[index];
    const is_dense = kind == .filter;
    const is_disabled = kind == .disabled;

    const row = try common.addBox(doc, card, .{
        .display = .flex,
        .flex_direction = .row,
        .align_items = .center,
        .margin = .{ .bottom = .{ .px = if (helper_text != null) 4 else 12 } },
        .flex_shrink = 0,
    });

    const lbl = try common.addBox(doc, row, .{
        .width = .{ .px = 84 },
        .flex_shrink = 0,
        .margin = .{ .right = .{ .px = 14 } },
        .text_align = .right,
    });
    _ = try common.addText(doc, lbl, labels[index], .{
        .color = if (is_disabled) common.rgb(120, 120, 134) else common.rgb(218, 218, 230),
        .font_family = .system_ui,
        .font_size = if (is_dense) 12.5 else 13.5,
    });

    const input_wrap = try common.addBox(doc, row, .{
        .flex_grow = 1,
        .min_width = .{ .px = 120 },
    });

    app.inputs[index].focused = app.active == kind;
    const node = try app.inputs[index].build(doc, 64);
    _ = try input_wrap.appendChild(node);
    try node.addEventListener(.{ .context = field, .focus = onFieldFocus });
    if (app.active == kind) _ = doc.focus(node);

    if (helper_text) |hint| {
        const helper_row = try common.addBox(doc, card, .{
            .margin = .{ .left = .{ .px = 98 }, .bottom = .{ .px = 12 } },
            .font_family = .system_ui,
            .font_size = 11.5,
            .flex_shrink = 0,
        });
        _ = try common.addText(doc, helper_row, hint, .{
            .color = common.rgb(132, 132, 148),
        });
    }
}
