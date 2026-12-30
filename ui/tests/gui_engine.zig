const std = @import("std");
const ui = @import("ui");

test "gui style: StoredStyle round-trips alpha, px units, typography, border_radius, and opacity" {
    const sample = ui.Style{
        .width = .{ .px = 320.5 },
        .height = .{ .cells = 12 },
        .margin = .{ .top = .{ .px = 8 }, .right = .auto, .bottom = .{ .cells = 1 }, .left = .{ .px = 12.5 } },
        .padding = ui.EdgeDecl.allPx(10),
        .border = ui.EdgeDecl.allPx(2),
        .border_style = .rounded,
        .border_color = ui.Color.rgba(40, 80, 120, 200),
        .border_radius = ui.CornerRadiiDecl.all(6.0),
        .gap = ui.GapDecl.allPx(8),
        .font_family = .monospace,
        .font_size = 15.5,
        .font_weight = .semi_bold,
        .font_style = .italic,
        .line_height = .{ .multiplier = 1.4 },
        .color = ui.Color.rgba(230, 235, 245, 255),
        .background = ui.Color.rgba(10, 12, 16, 180),
        .opacity = 0.75,
    };

    const stored = ui.style.StoredStyle.fromStyle(sample);
    try std.testing.expectEqualDeep(sample, stored.toStyle());

    const metrics = ui.ViewportMetrics.gui(800, 600, 2.0, 8.0, 16.0);
    var from_style = ui.ComputedStyle.initial(.block);
    var from_stored = ui.ComputedStyle.initial(.block);
    sample.applyToMaskedWithMetrics(sample.computeMask(), &from_style, metrics);
    stored.applyToMaskedWithMetrics(sample.computeMask(), &from_stored, metrics);
    try std.testing.expectEqualDeep(from_style, from_stored);

    // Pixel edges stay exact; cell bottom margin scales by cell_height (16px).
    try std.testing.expectEqual(@as(f64, 10.0), from_stored.padding.left.toFloat());
    try std.testing.expectEqual(@as(f64, 8.0), from_stored.margin.top.toFloat());
    try std.testing.expectEqual(@as(f64, 16.0), from_stored.margin.bottom.toFloat());
    try std.testing.expectEqual(@as(f64, 6.0), from_stored.border_radius.top_left);
    try std.testing.expectEqual(@as(f32, 0.75), from_stored.opacity);
    try std.testing.expectEqual(ui.FontFamilyId.monospace, from_stored.font_family);
    try std.testing.expectEqual(@as(f32, 15.5), from_stored.font_size);
    try std.testing.expectEqual(ui.FontWeight.semi_bold, from_stored.font_weight);
    try std.testing.expectEqual(ui.FontStyle.italic, from_stored.font_style);
}

test "gui events: meta modifier, key_up, repeat, physical_code, and IME composition" {
    const allocator = std.testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .viewport = ui.ViewportMetrics.gui(640, 480, 2.0, 8, 16) });
    defer doc.deinit();

    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const input = try doc.createElement(.input);
    input.setFocusable(true);
    _ = try root.appendChild(input);
    try std.testing.expect(doc.focus(input));

    const State = struct {
        key_down_count: usize = 0,
        key_up_count: usize = 0,
        comp_starts: usize = 0,
        comp_updates: usize = 0,
        comp_ends: usize = 0,
        last_comp_len: usize = 0,
        saw_meta: bool = false,
        saw_repeat: bool = false,

        fn onKeyDown(ctx: ?*anyopaque, ev: *ui.KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.key_down_count += 1;
            const kb = ev.asKeyboardEvent();
            if (kb.meta_key) self.saw_meta = true;
            if (kb.repeat) self.saw_repeat = true;
        }

        fn onKeyUp(ctx: ?*anyopaque, ev: *ui.KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.key_up_count += 1;
            _ = ev;
        }

        fn onCompStart(ctx: ?*anyopaque, _: *ui.CompositionEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.comp_starts += 1;
        }

        fn onCompUpdate(ctx: ?*anyopaque, ev: *ui.CompositionEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.comp_updates += 1;
            self.last_comp_len = ev.data.len;
        }

        fn onCompEnd(ctx: ?*anyopaque, ev: *ui.CompositionEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.comp_ends += 1;
            self.last_comp_len = ev.data.len;
        }
    };

    var state = State{};
    try input.addEventListener(.{
        .context = &state,
        .key_down = State.onKeyDown,
        .key_up = State.onKeyUp,
        .composition_start = State.onCompStart,
        .composition_update = State.onCompUpdate,
        .composition_end = State.onCompEnd,
    });

    var kd = ui.KeyEvent{
        .key = .{ .char = 'c' },
        .mods = .{ .meta = true },
        .repeat = true,
        .physical_code = "KeyC",
    };
    doc.dispatchEvent(&kd);
    _ = doc.dispatchKeyUp(.{ .char = 'c' }, .{ .meta = true });

    try std.testing.expectEqual(@as(usize, 1), state.key_down_count);
    try std.testing.expectEqual(@as(usize, 1), state.key_up_count);
    try std.testing.expect(state.saw_meta);
    try std.testing.expect(state.saw_repeat);
    try std.testing.expectEqualStrings("KeyC", kd.asKeyboardEvent().code);

    var c_start = ui.CompositionEvent{ .kind = .start };
    _ = doc.dispatchComposition(&c_start);
    var c_update = ui.CompositionEvent{ .kind = .update, .data = "ni'hao", .selected_start = 0, .selected_end = 6 };
    _ = doc.dispatchComposition(&c_update);
    var c_end = ui.CompositionEvent{ .kind = .end, .data = "你好" };
    _ = doc.dispatchComposition(&c_end);

    try std.testing.expectEqual(@as(usize, 1), state.comp_starts);
    try std.testing.expectEqual(@as(usize, 1), state.comp_updates);
    try std.testing.expectEqual(@as(usize, 1), state.comp_ends);
    try std.testing.expectEqual(@as(usize, "你好".len), state.last_comp_len);
}

test "text engine: CellShaper and Headless TextEngine shaping, metrics, and caret hit-testing" {
    const allocator = std.testing.allocator;

    var cell_shaper = ui.CellShaper{};
    const cell_eng = cell_shaper.textEngine();
    try std.testing.expect(cell_eng.is_cell_based);
    try std.testing.expectEqual(@as(f64, 5.0), cell_eng.measureSpan(.{}, "hello").toFloat());
    try std.testing.expectEqual(@as(f64, 4.0), cell_eng.measureSpan(.{}, "你好").toFloat());
    try std.testing.expectEqual(@as(usize, 3), cell_eng.byteIndexForX(.{}, "你好", ui.LayoutUnit.fromFloat(2.1)));

    var gui_text = try ui.HeadlessPlatform.Text.init(allocator);
    defer gui_text.deinit();
    const gui_eng = gui_text.textEngine();
    try std.testing.expect(!gui_eng.is_cell_based);

    const font = ui.FontDesc{ .family = .system_ui, .size_px = 14.0 };
    const narrow = gui_eng.measureSpan(font, "iii");
    const wide = gui_eng.measureSpan(font, "mmm");
    try std.testing.expect(wide.raw > narrow.raw);

    const shaped = try gui_eng.shapeFragment(allocator, font, "hi!");
    defer allocator.free(shaped.glyphs);
    try std.testing.expectEqual(@as(usize, 3), shaped.glyphs.len);
    try std.testing.expect(shaped.metrics.line_height.toFloat() >= 14.0);
    const mid_x = gui_eng.caretOffsetForByte(font, "hello", 2);
    try std.testing.expectEqual(@as(usize, 2), gui_eng.byteIndexForX(font, "hello", mid_x));
}

test "GuiHost(Headless): Todo-like scene layout, DisplayList, fractional hit-test, cursors, and IME rect" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Todo GUI", .width = 800, .height = 600 });
    defer host.destroy();

    const doc = host.document();
    const fam = try doc.registerFontFamily("Inter");
    try std.testing.expectEqualStrings("Inter", doc.fontFamilyName(fam).?);

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = .{ .r = 14, .g = 14, .b = 20 },
        .display = .flex,
        .flex_direction = .column,
        .padding = ui.EdgeDecl.allPx(16),
        .gap = ui.GapDecl.allPx(8),
        .font_family = fam,
    });
    doc.setRoot(root);

    const title = try doc.createElement(.h1);
    try title.setStyle(.{ .color = .{ .r = 240, .g = 240, .b = 250 } });
    _ = try title.appendText("todos");
    _ = try root.appendChild(title);

    const input_box = try doc.createElement(.input);
    input_box.setFocusable(true);
    try input_box.setStyle(.{
        .width = .{ .px = 400 },
        .height = .{ .px = 32 },
        .background = .{ .r = 32, .g = 32, .b = 44 },
        .border = ui.EdgeDecl.allPx(1),
        .border_style = .rounded,
        .border_color = .{ .r = 92, .g = 132, .b = 222 },
        .pointer = .text,
        .overflow = .hidden,
    });
    _ = try input_box.appendText("Buy milk");
    _ = try root.appendChild(input_box);

    const btn = try doc.createElement(.button);
    btn.setFocusable(true);
    try btn.setStyle(.{
        .width = .{ .px = 120 },
        .height = .{ .px = 28 },
        .background = .{ .r = 52, .g = 66, .b = 104 },
        .border_radius = ui.CornerRadiiDecl.all(6),
        .pointer = .pointer,
    });
    _ = try btn.appendText("Clear completed");
    _ = try root.appendChild(btn);

    try std.testing.expect(doc.focus(input_box));
    doc.setTextInputState(.{
        .owner = input_box,
        .caret_rect = ui.Rect.fromFloats(40, 60, 2, 18),
        .selected_range = .{ .start = 8, .end = 8 },
    });

    const list = try host.renderFrame();
    try std.testing.expectEqual(@as(usize, 1), host.renderer.submitted_frames);
    try std.testing.expect(list.countKind(.fill_rect) >= 3);
    try std.testing.expect(list.countKind(.stroke_border) >= 1);
    try std.testing.expect(list.countKind(.draw_text) >= 3);
    try std.testing.expectEqual(@as(usize, 1), list.countKind(.draw_caret));
    try std.testing.expectEqual(list.countKind(.push_clip), list.countKind(.pop_clip));
    try std.testing.expect(host.native_window.ime_enabled);
    try std.testing.expectEqual(@as(f64, 40.0), host.native_window.ime_cursor_rect.floatX());

    // Fractional mouse move over the button updates native cursor to `.pointer`.
    const btn_rect = btn.boundingRect();
    host.dispatchOsEvent(.{ .mouse = .{
        .kind = .move,
        .client_x = @floatCast(btn_rect.floatX() + 10.0),
        .client_y = @floatCast(btn_rect.floatY() + 10.0),
        .has_client_coords = true,
    } });
    try std.testing.expectEqual(ui.Pointer.pointer, host.native_window.cursor);

    // Resize event updates logical viewport and renderer dimensions.
    host.dispatchOsEvent(.{ .resize = ui.ViewportMetrics.gui(1024, 768, 2.0, 8, 16) });
    try std.testing.expectEqual(@as(u32, 2048), host.renderer.width_px);
    try std.testing.expectEqual(@as(u32, 1536), host.renderer.height_px);
}

test "GuiHost(Headless): Markdown-like scene with headings, lists, table, details, hr, and image DisplayList" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Markdown GUI", .width = 720, .height = 600 });
    defer host.destroy();

    const doc = host.document();
    try std.testing.expect(doc.supportsImages());

    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .background = .{ .r = 24, .g = 26, .b = 34 },
        .padding = ui.EdgeDecl.allPx(16),
        .overflow = .hidden,
    });
    doc.setRoot(root);

    const h1 = try doc.createElement(.h1);
    _ = try h1.appendText("GUI Markdown");
    _ = try root.appendChild(h1);

    const p = try doc.createElement(.p);
    _ = try p.appendText("Hello ");
    const em = try doc.createElement(.em);
    _ = try em.appendText("proportional");
    _ = try p.appendChild(em);
    _ = try p.appendText(" text.");
    _ = try root.appendChild(p);

    const details = try doc.createElement(.details);
    try details.setAttribute("open", "");
    const summary = try doc.createElement(.summary);
    _ = try summary.appendText("Expandable section");
    _ = try details.appendChild(summary);
    const body = try doc.createElement(.p);
    _ = try body.appendText("Inside details");
    _ = try details.appendChild(body);
    _ = try root.appendChild(details);

    const rule = try doc.createElement(.hr);
    try rule.setStyle(.{ .border_color = .{ .r = 90, .g = 90, .b = 90 } });
    _ = try root.appendChild(rule);

    // Inline 1x1 PNG data URL decoded through backend-neutral ImageStore + Headless ImageSink.
    const png_data_url = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=";
    const img = try doc.createElement(.img);
    try img.setSrc(png_data_url, std.testing.io);
    _ = try root.appendChild(img);

    const ul = try doc.createElement(.ul);
    const li = try doc.createElement(.li);
    _ = try li.appendText("List item");
    _ = try ul.appendChild(li);
    _ = try root.appendChild(ul);

    const list = try host.renderFrame();
    try std.testing.expect(list.countKind(.draw_text) >= 5);
    try std.testing.expect(list.countKind(.draw_rule) >= 1);
    try std.testing.expectEqual(@as(usize, 1), list.countKind(.draw_image));
    try std.testing.expectEqual(list.countKind(.push_clip), list.countKind(.pop_clip));
    try std.testing.expectEqual(@as(usize, 1), host.image_sink.ready_count);

    // Verify GUI UA heading font size is larger than paragraph font size.
    const h1_rect = h1.boundingRect();
    const p_rect = p.boundingRect();
    try std.testing.expect(h1_rect.floatH() > p_rect.floatH());
}
