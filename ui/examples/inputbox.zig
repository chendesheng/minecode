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
