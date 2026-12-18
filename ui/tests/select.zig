const std = @import("std");
const ui = @import("ui");
const Allocator = std.mem.Allocator;
const Document = ui.Document;
const Node = ui.Node;
const Select = ui.Select;
const SelectOption = ui.SelectOption;

fn addOption(
    doc: *Document,
    select: *Node,
    label: []const u8,
    value: ?[]const u8,
    disabled: bool,
) !*Node {
    const option = try doc.createElement(.option);
    if (value) |text| try option.setAttribute("value", text);
    if (disabled) try option.setAttribute("disabled", "");
    _ = try option.appendText(label);
    return select.appendChild(option);
}

fn buildScene(surface: *ui.Window, select: *Select, width: usize) !*Node {
    const doc = surface.document();
    doc.clear();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const row = try doc.createElement(.div);
    try row.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = @floatFromInt(width) },
    });
    _ = try root.appendChild(row);

    const element = try select.build(doc, width);
    _ = try row.appendChild(element);
    return element;
}

fn render(surface: *ui.Window) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try surface.render(&out.writer, .{});
}

fn rowText(surface: *ui.Window, allocator: Allocator, row: usize) ![]u8 {
    return surface.grid().rowText(allocator, row);
}

fn gridContains(surface: *ui.Window, allocator: Allocator, needle: []const u8) !bool {
    var row: usize = 0;
    while (row < surface.document().rows) : (row += 1) {
        const text = try rowText(surface, allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, needle) != null) return true;
    }
    return false;
}

test "DOM select: option list, selectedIndex and value follow HTML" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer doc.deinit();

    const select = try doc.createElement(.select);
    const auto = try addOption(&doc, select, "Auto", "auto", true);
    const light = try addOption(&doc, select, "Light", "light", false);
    const dark = try addOption(&doc, select, "Dark", null, false);

    try std.testing.expect(select.isSelect());
    try std.testing.expect(auto.isOption());
    try std.testing.expectEqual(@as(usize, 3), select.selectOptionCount());
    try std.testing.expectEqual(light, select.selectOptionAt(1).?);
    try std.testing.expect(select.selectOptionAt(3) == null);

    // The first enabled option is selected when the select is populated, even
    // when an earlier option is disabled.
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());
    try std.testing.expectEqualStrings("light", select.selectValue());
    try std.testing.expectEqualStrings("Light", select.selectedOption().?.optionText());
    try std.testing.expect(!auto.isOptionSelected());
    try std.testing.expect(light.isOptionSelected());

    try std.testing.expectEqual(@as(?usize, 0), auto.optionIndex());
    try std.testing.expectEqual(@as(?usize, 2), dark.optionIndex());
    try std.testing.expectEqualStrings("Auto", auto.optionLabel());
    try std.testing.expectEqualStrings("light", light.optionValue());
    // No value attribute: the DOM value falls back to the text.
    try std.testing.expectEqualStrings("Dark", dark.optionValue());
    try std.testing.expect(light.isDisabled() == false);
    try std.testing.expect(auto.isDisabled());

    // selectedIndex is a programmatic setter: it replaces the selection and
    // fires nothing.
    select.setSelectedIndex(2);
    try std.testing.expectEqual(@as(?usize, 2), select.selectedIndex());
    try std.testing.expectEqualStrings("Dark", select.selectValue());
    select.setSelectedIndex(null);
    try std.testing.expect(select.selectedIndex() == null);
    try std.testing.expectEqualStrings("", select.selectValue());

    try std.testing.expect(!select.setSelectValue("missing"));
    try std.testing.expect(select.setSelectValue("light"));
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());

    select.setSelectedIndex(42);
    try std.testing.expect(select.selectedIndex() == null);
}

test "DOM select: the selected attribute sets selectedness and deselects siblings" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer doc.deinit();

    const select = try doc.createElement(.select);
    const first = try addOption(&doc, select, "First", null, false);
    const second = try addOption(&doc, select, "Second", null, false);
    const third = try addOption(&doc, select, "Third", null, false);
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());

    try second.setAttribute("selected", "");
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());
    try std.testing.expect(!first.isOptionSelected());
    try std.testing.expect(second.isOptionSelected());

    try third.setAttribute("selected", "");
    try std.testing.expectEqual(@as(?usize, 2), select.selectedIndex());
    try std.testing.expect(!second.isOptionSelected());

    // Removing the content attribute clears defaultSelected, not selectedness.
    third.removeAttribute("selected");
    try std.testing.expect(third.isOptionSelected());

    // Removing the selected option applies the reset algorithm.
    select.removeChild(third).release();
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
    try std.testing.expect(first.isOptionSelected());
}

test "DOM select: multiple keeps independent selectedness" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer doc.deinit();

    const select = try doc.createElement(.select);
    try select.setMultiple(true);
    try std.testing.expect(select.isMultiple());

    const a = try addOption(&doc, select, "A", null, false);
    const b = try addOption(&doc, select, "B", null, false);
    const c = try addOption(&doc, select, "C", null, false);
    // A multiple select does not auto-select the first option.
    try std.testing.expect(select.selectedIndex() == null);

    a.setOptionSelected(true);
    c.setOptionSelected(true);
    try std.testing.expect(a.isOptionSelected());
    try std.testing.expect(!b.isOptionSelected());
    try std.testing.expect(c.isOptionSelected());
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());

    // The selectedIndex setter follows the single-selection DOM algorithm even
    // on a multiple select.
    select.setSelectedIndex(1);
    try std.testing.expect(!a.isOptionSelected());
    try std.testing.expect(b.isOptionSelected());
    try std.testing.expect(!c.isOptionSelected());

    try select.setMultiple(false);
    try std.testing.expect(!select.isMultiple());
}

test "DOM select: input and change events bubble in order" {
    var doc = try Document.init(std.testing.allocator, .{ .cols = 40, .rows = 12 });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const select = try doc.createElement(.select);
    _ = try root.appendChild(select);

    const Log = struct {
        sequence: [16]u8 = undefined,
        len: usize = 0,
        phases: [16]ui.event.Phase = undefined,

        fn record(self: *@This(), event: *ui.UiEvent) void {
            if (self.len >= self.sequence.len) return;
            self.sequence[self.len] = switch (event.kind) {
                .input => 'i',
                .change => 'c',
                .toggle => 't',
            };
            self.phases[self.len] = event.phase;
            self.len += 1;
        }

        fn onEvent(context: ?*anyopaque, event: *ui.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.record(event);
        }
    };

    var log = Log{};
    try root.addEventListener(.{ .context = &log, .capture = true, .input = Log.onEvent, .change = Log.onEvent });
    try root.addEventListener(.{ .context = &log, .capture = false, .input = Log.onEvent, .change = Log.onEvent });
    try select.addEventListener(.{ .context = &log, .input = Log.onEvent, .change = Log.onEvent });

    ui.event.dispatchInputChange(select);
    try std.testing.expectEqualStrings("iiiccc", log.sequence[0..6]);
    // Capture on root, target on the select, then bubbling on root, for each
    // event; input runs before change.
    try std.testing.expectEqual(ui.event.Phase.capture, log.phases[0]);
    try std.testing.expectEqual(ui.event.Phase.target, log.phases[1]);
    try std.testing.expectEqual(ui.event.Phase.bubble, log.phases[2]);
    try std.testing.expectEqual(ui.event.Phase.capture, log.phases[3]);
}

test "Select widget: closed control paints the selected label and marker" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
        .{ .label = "Dark", .value = "dark" },
    });
    _ = select.select(1);

    const element = try buildScene(&surface, &select, 18);
    try render(&surface);
    try std.testing.expectEqualStrings("light", element.selectValue());
    try std.testing.expect(try gridContains(&surface, allocator, "Light"));
    try std.testing.expect(try gridContains(&surface, allocator, "\u{25be}"));
    // The option elements are model only; the control does not paint them all.
    try std.testing.expect(!try gridContains(&surface, allocator, "Dark"));
}

test "Select widget: keyboard changes the value and fires input then change" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
        .{ .label = "Dark", .value = "dark" },
    });

    const Counters = struct {
        inputs: usize = 0,
        changes: usize = 0,
        last_value: [16]u8 = undefined,
        last_len: usize = 0,

        fn onInput(context: ?*anyopaque, _: *ui.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.inputs += 1;
        }

        fn onChange(context: ?*anyopaque, event: *ui.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.changes += 1;
            const target = event.target orelse return;
            const value = target.selectValue();
            const length = @min(value.len, self.last_value.len);
            @memcpy(self.last_value[0..length], value[0..length]);
            self.last_len = length;
        }
    };

    const element = try buildScene(&surface, &select, 18);
    var counters = Counters{};
    try element.addEventListener(.{ .context = &counters, .input = Counters.onInput, .change = Counters.onChange });
    try std.testing.expect(surface.document().focus(element));
    try render(&surface);

    const event = surface.document().dispatchKey(.down, .{});
    try std.testing.expect(event.default_prevented);
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());
    try std.testing.expectEqual(@as(usize, 1), counters.inputs);
    try std.testing.expectEqual(@as(usize, 1), counters.changes);
    try std.testing.expectEqualStrings("light", counters.last_value[0..counters.last_len]);
    try render(&surface);
    try std.testing.expect(try gridContains(&surface, allocator, "Light"));

    // Home/End select the first and last *enabled* option.
    _ = surface.document().dispatchKey(.end, .{});
    try std.testing.expectEqual(@as(?usize, 2), select.selectedIndex());
    _ = surface.document().dispatchKey(.home, .{});
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
    try std.testing.expectEqual(@as(usize, 3), counters.changes);

    // The select owns the arrows even when no enabled option remains in that
    // direction: the event is consumed without a value change.
    const edge = surface.document().dispatchKey(.up, .{});
    try std.testing.expect(edge.default_prevented);
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
    try std.testing.expectEqual(@as(usize, 3), counters.changes);
}

test "Select widget: a detached popup can be replaced and a detached control cannot open one" {
    var surface = try ui.Window.init(std.testing.allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();
    var select = Select.init(std.testing.allocator);
    defer select.deinit();
    try select.setOptions(&.{ .{ .label = "First" }, .{ .label = "Second" } });
    const element = try buildScene(&surface, &select, 18);
    try render(&surface);
    try std.testing.expect(select.select(1));
    const old_label = select.label_node.?.retain();
    defer old_label.release();
    try std.testing.expect(select.openPopup());
    const first_popup = select.popup.?.retain();
    defer first_popup.release();
    first_popup.remove();
    try std.testing.expect(!select.isOpen());
    try std.testing.expect(surface.document().focus(element));
    _ = surface.document().dispatchKey(.enter, .{});
    try std.testing.expect(select.isOpen());
    try std.testing.expect(first_popup != select.popup.?);
    select.closePopup();
    element.remove();
    try std.testing.expect(!select.openPopup());

    _ = try select.build(surface.document(), 18);
    try select.setOptions(&.{.{ .label = "Replacement" }});
    try std.testing.expectEqualStrings("Second", old_label.textData());
}

test "Select widget: document reset discards all control and popup pointers" {
    var surface = try ui.Window.init(std.testing.allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();
    var select = Select.init(std.testing.allocator);
    defer select.deinit();
    try select.setOptions(&.{.{ .label = "Old" }});
    _ = try buildScene(&surface, &select, 18);
    try render(&surface);
    try std.testing.expect(select.openPopup());

    const doc = surface.document();
    doc.clear();
    const replacement = try doc.createElement(.div);
    doc.setRoot(replacement);
    const marker = try replacement.appendText("new tree");
    try std.testing.expect(select.currentElement() == null);
    try std.testing.expect(!select.isOpen());
    try select.setOptions(&.{.{ .label = "New" }});
    try std.testing.expectEqual(marker, replacement.firstChild().?);
    const control = try replacement.appendChild(try select.build(doc, 18));
    try std.testing.expectEqual(control, select.currentElement().?);
    try std.testing.expectEqualStrings("New", select.label_node.?.textData());
}

test "Select widget: popup navigation commits on Enter and cancels on Escape" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
        .{ .label = "Dark", .value = "dark" },
    });
    select.popup_active_background = .{ .r = 40, .g = 40, .b = 60 };

    const element = try buildScene(&surface, &select, 18);
    const doc = surface.document();
    try std.testing.expect(doc.focus(element));
    try render(&surface);

    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expect(select.isOpen());
    try std.testing.expect(select.popup != null);
    try render(&surface);
    try std.testing.expect(try gridContains(&surface, allocator, "Auto"));
    try std.testing.expect(try gridContains(&surface, allocator, "Dark"));

    _ = doc.dispatchKey(.down, .{});
    try std.testing.expectEqual(@as(?usize, 1), select.active);
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expect(!select.isOpen());
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());
    try std.testing.expectEqualStrings("light", select.value());

    // Escape closes without committing the highlighted row.
    _ = doc.dispatchKey(.enter, .{});
    _ = doc.dispatchKey(.down, .{});
    _ = doc.dispatchKey(.escape, .{});
    try std.testing.expect(!select.isOpen());
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());
    try render(&surface);
    try std.testing.expect(!try gridContains(&surface, allocator, "Dark"));
}

test "Select widget: option details follow keyboard and pointer focus without committing" {
    const a = std.testing.allocator;
    var surface = try ui.Window.init(a, .{ .cols = 36, .rows = 15 });
    defer surface.deinit();
    var select = Select.init(a);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .description = "First line\nSecond line", .decorator_right = "default" },
        .{ .label = "Fixed", .description = "Always fixed" },
    });
    const element = try buildScene(&surface, &select, 24);
    const doc = surface.document();
    try std.testing.expect(doc.focus(element));
    try render(&surface);
    _ = doc.dispatchKey(.enter, .{});
    try render(&surface);
    try std.testing.expect(try gridContains(&surface, a, "default"));
    try std.testing.expect(try gridContains(&surface, a, "Second line"));
    _ = doc.dispatchKey(.down, .{});
    try render(&surface);
    try std.testing.expect(try gridContains(&surface, a, "Always fixed"));
    try std.testing.expect(!try gridContains(&surface, a, "Second line"));
    const rect = select.popup_rows.items[0].boundingRect();
    var move = ui.MouseEvent{ .kind = .move, .x = rect.x.snap() + 1, .y = rect.y.snap() };
    doc.dispatchMouse((try surface.elementFromPoint(move.x, move.y)).?, &move);
    try render(&surface);
    try std.testing.expect(try gridContains(&surface, a, "First line"));
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
    _ = doc.dispatchKey(.escape, .{});
    try render(&surface);
    try std.testing.expect(!try gridContains(&surface, a, "default"));
}

test "Select widget: flipped details do not shift the pointer target in a short window" {
    const a = std.testing.allocator;
    var surface = try ui.Window.init(a, .{ .cols = 34, .rows = 9 });
    defer surface.deinit();
    var select = Select.init(a);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .description = "Choose automatically" },
        .{ .label = "Off", .description = "Disable" },
    });
    const element = try buildScene(&surface, &select, 22);
    try element.parent.?.setStyleField(.top, .{ .cells = 6 });
    try render(&surface);
    try std.testing.expect(select.openPopup());
    try render(&surface);
    try std.testing.expect(select.details_above);
    const rect = select.popup_rows.items[1].boundingRect();
    var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = rect.x.snap() + 1, .y = rect.y.snap() };
    surface.document().dispatchMouse((try surface.elementFromPoint(press.x, press.y)).?, &press);
    try std.testing.expectEqualStrings("Off", select.value());
}

test "Select widget: disabled options are skipped by navigation and typeahead" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light", .disabled = true },
        .{ .label = "Dark", .value = "dark" },
        .{ .label = "Deep", .value = "deep" },
    });

    const element = try buildScene(&surface, &select, 18);
    const doc = surface.document();
    try std.testing.expect(doc.focus(element));
    try render(&surface);

    _ = doc.dispatchKey(.down, .{});
    try std.testing.expectEqual(@as(?usize, 2), select.selectedIndex());

    // 'd' searches from the current option and wraps.
    const key = doc.dispatchKey(.{ .char = 'd' }, .{});
    try std.testing.expect(key.default_prevented);
    try std.testing.expectEqual(@as(?usize, 3), select.selectedIndex());
    _ = doc.dispatchKey(.{ .char = 'd' }, .{});
    try std.testing.expectEqual(@as(?usize, 2), select.selectedIndex());

    // Disabled options remain programmatically selectable, like the DOM.
    try std.testing.expect(select.select(1));
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());
}

test "Select widget: clicking a popup row commits and clicking outside dismisses" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
        .{ .label = "Dark", .value = "dark" },
        .{ .label = "Unavailable", .disabled = true },
    });

    const element = try buildScene(&surface, &select, 18);
    const doc = surface.document();
    try std.testing.expect(doc.focus(element));
    try render(&surface);

    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expect(select.isOpen());
    try render(&surface);

    const popup = select.popup.?;
    const rect = popup.boundingRect();
    const x = @as(usize, @intFromFloat(rect.floatX())) + 3;
    const y = @as(usize, @intFromFloat(rect.floatY())) + 1 + 1;
    const target = (try surface.elementFromPoint(x, y)) orelse return error.NoHitTarget;
    var hover = ui.MouseEvent{ .kind = .move, .x = x, .y = y };
    doc.dispatchMouse(target, &hover);
    try std.testing.expectEqual(@as(?usize, 1), select.active);
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
    hover.y += 2;
    const disabled = (try surface.elementFromPoint(x, hover.y)) orelse return error.NoHitTarget;
    doc.dispatchMouse(disabled, &hover);
    try std.testing.expectEqual(@as(?usize, 1), select.active);
    var press = ui.MouseEvent{ .kind = .down, .x = x, .y = y, .button = .left };
    doc.dispatchMouse(target, &press);
    try std.testing.expect(!select.isOpen());
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());

    // Open again and press outside: the row highlight is not committed.
    _ = doc.dispatchKey(.enter, .{});
    _ = doc.dispatchKey(.down, .{});
    try std.testing.expectEqual(@as(?usize, 2), select.active);
    var outside = ui.MouseEvent{ .kind = .down, .x = 0, .y = 0, .button = .left };
    doc.dispatchMouse(doc.root.?, &outside);
    try std.testing.expect(!select.isOpen());
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());
}

test "Select widget: clicking the select box while open closes it" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
        .{ .label = "Dark", .value = "dark" },
    });

    const element = try buildScene(&surface, &select, 18);
    try render(&surface);
    const rect = element.boundingRect();
    const x = rect.x.snap() + 2;
    const y = rect.y.snap();
    var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = x, .y = y };

    const target = (try surface.elementFromPoint(x, y)) orelse return error.NoHitTarget;
    surface.document().dispatchMouse(target, &press);
    try std.testing.expect(select.isOpen());
    try render(&surface);

    const box = (try surface.elementFromPoint(x, y)) orelse return error.NoHitTarget;
    surface.document().dispatchMouse(box, &press);
    try std.testing.expect(!select.isOpen());
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());

    surface.document().dispatchMouse(box, &press);
    try std.testing.expect(select.isOpen());
}

test "Select widget: blur closes the popup and a disabled select ignores input" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
    });

    const element = try buildScene(&surface, &select, 18);
    const doc = surface.document();
    try std.testing.expect(doc.focus(element));
    try render(&surface);
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expect(select.isOpen());

    doc.blur();
    try std.testing.expect(!select.isOpen());
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());

    select.setEnabled(false);
    try std.testing.expect(element.isDisabled());
    try std.testing.expect(!doc.focus(element));
    _ = doc.dispatchKey(.down, .{});
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
    try std.testing.expect(!select.isOpen());
}

test "Select widget: programmatic changes do not fire events" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
    });

    const element = try buildScene(&surface, &select, 18);
    var changes: usize = 0;
    const Counter = struct {
        fn onChange(context: ?*anyopaque, _: *ui.UiEvent) void {
            const count: *usize = @ptrCast(@alignCast(context orelse return));
            count.* += 1;
        }
    };
    try element.addEventListener(.{ .context = &changes, .change = Counter.onChange });
    try render(&surface);

    try std.testing.expect(select.select(1));
    try std.testing.expectEqual(@as(?usize, 1), element.selectedIndex());
    _ = select.setSelectedIndex(0);
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
    try std.testing.expectEqual(@as(usize, 0), changes);

    try select.setOptions(&.{
        .{ .label = "One", .value = "one" },
        .{ .label = "Two", .value = "two" },
    });
    try render(&surface);
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
    try std.testing.expectEqualStrings("one", element.selectValue());
    try std.testing.expectEqual(@as(usize, 2), element.selectOptionCount());
    try std.testing.expect(try gridContains(&surface, allocator, "One"));
    try std.testing.expectEqual(@as(usize, 0), changes);
}

test "Select widget: list windows to the space below and scrolls" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 10 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    const options = [_]SelectOption{
        .{ .label = "Option 0" },
        .{ .label = "Option 1" },
        .{ .label = "Option 2" },
        .{ .label = "Option 3" },
        .{ .label = "Option 4" },
        .{ .label = "Option 5" },
        .{ .label = "Option 6" },
        .{ .label = "Option 7" },
        .{ .label = "Option 8" },
        .{ .label = "Option 9" },
    };
    try select.setOptions(&options);

    const element = try buildScene(&surface, &select, 18);
    const doc = surface.document();
    try std.testing.expect(doc.focus(element));
    try render(&surface);

    // The control occupies rows 1-3; four rows plus a border fit below.
    _ = doc.dispatchKey(.enter, .{});
    try std.testing.expect(select.isOpen());
    try std.testing.expectEqual(@as(usize, 4), select.visible_rows);
    try render(&surface);

    const control_rect = element.boundingRect();
    const popup_rect = select.popup.?.boundingRect();
    try std.testing.expectEqual(ui.cell.snap(control_rect.floatW()), ui.cell.snap(popup_rect.floatW()));
    try std.testing.expect(ui.cell.snap(popup_rect.floatY()) >= ui.cell.snap(control_rect.floatY()) + ui.cell.snap(control_rect.floatH()));
    try std.testing.expectEqual(@as(usize, 4), select.popup_rows.items.len);
    try std.testing.expect(try gridContains(&surface, allocator, "Option 3"));
    try std.testing.expect(!try gridContains(&surface, allocator, "Option 4"));

    for (0..9) |_| _ = doc.dispatchKey(.down, .{});
    try std.testing.expectEqual(@as(?usize, 9), select.active);
    try std.testing.expectEqual(@as(usize, 6), select.first_visible);
    try std.testing.expectEqual(@as(usize, 4), select.popup_rows.items.len);
    try render(&surface);
    try std.testing.expect(try gridContains(&surface, allocator, "Option 9"));
    try std.testing.expect(!try gridContains(&surface, allocator, "Option 5"));

    // A wheel notch moves the window without changing the committed value.
    const wheel_x = ui.cell.snap(popup_rect.floatX()) + 3;
    const wheel_y = ui.cell.snap(popup_rect.floatY()) + 2;
    const target = (try surface.elementFromPoint(wheel_x, wheel_y)) orelse return error.NoHitTarget;
    var wheel = ui.MouseEvent{ .kind = .wheel, .x = wheel_x, .y = wheel_y, .delta_y = -1 };
    doc.dispatchMouse(target, &wheel);
    try std.testing.expectEqual(@as(usize, 5), select.first_visible);
    try std.testing.expectEqual(@as(?usize, 0), select.selectedIndex());
}

test "Select widget: Tab commits the highlighted option and moves on" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
        .{ .label = "Dark", .value = "dark" },
    });

    const element = try buildScene(&surface, &select, 18);
    const doc = surface.document();
    try std.testing.expect(doc.focus(element));
    try render(&surface);

    _ = doc.dispatchKey(.enter, .{});
    _ = doc.dispatchKey(.down, .{});
    const tab = doc.dispatchKey(.tab, .{});
    try std.testing.expect(!tab.default_prevented);
    try std.testing.expect(!select.isOpen());
    try std.testing.expectEqual(@as(?usize, 1), select.selectedIndex());
    try std.testing.expectEqualStrings("light", select.value());
}

test "Select widget: borderless style is one row high and focuses with a background" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 32, .rows = 12 });
    defer surface.deinit();

    var select = Select.init(allocator);
    defer select.deinit();
    try select.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
        .{ .label = "Dark", .value = "dark" },
    });
    select.borderless = true;
    const base_background = ui.Color{ .r = 24, .g = 24, .b = 32 };
    const focus_background = ui.Color{ .r = 46, .g = 52, .b = 76 };
    select.background = base_background;
    select.focus_background = focus_background;

    const element = try buildScene(&surface, &select, 18);
    const doc = surface.document();
    try std.testing.expect(doc.focus(element));
    try render(&surface);

    const rect = element.boundingRect();
    try std.testing.expectEqual(@as(usize, 1), ui.cell.snap(rect.floatH()));
    try std.testing.expect(element.style().border == null);
    // The focus cue is the background rather than a border.
    try std.testing.expect(std.meta.eql(focus_background, element.style().background.?));

    const row = try rowText(&surface, allocator, ui.cell.snap(rect.floatY()));
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "Auto") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "\u{250c}") == null);

    doc.blur();
    try std.testing.expect(std.meta.eql(base_background, element.style().background.?));
    try std.testing.expect(doc.focus(element));

    _ = doc.dispatchKey(.enter, .{});
    try render(&surface);
    const popup_rect = select.popup.?.boundingRect();
    try std.testing.expectEqual(ui.cell.snap(rect.floatY()) + 1, ui.cell.snap(popup_rect.floatY()));
    try std.testing.expectEqual(ui.cell.snap(rect.floatW()), ui.cell.snap(popup_rect.floatW()));
}
