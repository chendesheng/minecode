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

test "glyph atlas: skyline packing, padding, color separation, and reset on overflow" {
    const allocator = std.testing.allocator;
    var atlas = try ui.GlyphAtlas.init(allocator, 32, 32);
    defer atlas.deinit();

    const scale_q4 = ui.GlyphAtlas.quantizeScale(2.0);
    const k1 = ui.glyph_atlas.GlyphKey{ .font_id = 1, .glyph_id = 42, .scale_q4 = scale_q4 };
    const k2 = ui.glyph_atlas.GlyphKey{ .font_id = 1, .glyph_id = 43, .scale_q4 = scale_q4 };
    const k3 = ui.glyph_atlas.GlyphKey{ .font_id = 2, .glyph_id = 99, .scale_q4 = scale_q4 };

    const e1 = (try atlas.reserve(k1, .alpha8, 12, 14, 1, 12)).?;
    const e2 = (try atlas.reserve(k2, .alpha8, 12, 14, 0, 12)).?;
    try std.testing.expectEqual(ui.platform.types.AtlasKind.alpha8, e1.atlas_kind);
    try std.testing.expectEqual(ui.platform.types.AtlasKind.alpha8, e2.atlas_kind);
    // Packed side-by-side with 1px padding so regions never overlap.
    try std.testing.expect(e2.x >= e1.x + e1.w + 1);
    try std.testing.expectEqual(e1.x, atlas.get(k1).?.x);

    // Color glyph goes to the separate BGRA8 page.
    const e3 = (try atlas.reserve(k3, .bgra8, 16, 16, 0, 14)).?;
    try std.testing.expectEqual(ui.platform.types.AtlasKind.bgra8, e3.atlas_kind);
    try std.testing.expectEqual(@as(u16, 0), e3.x);
    try std.testing.expectEqual(@as(u16, 0), e3.y);

    // Oversized glyph fails packing cleanly, then reset() clears cache so fresh entries fit.
    const k_big = ui.glyph_atlas.GlyphKey{ .font_id = 1, .glyph_id = 50, .scale_q4 = scale_q4 };
    try std.testing.expectEqual(@as(?ui.glyph_atlas.CachedGlyph, null), try atlas.reserve(k_big, .alpha8, 24, 24, 0, 20));
    try atlas.reset();
    try std.testing.expectEqual(@as(?ui.glyph_atlas.CachedGlyph, null), atlas.get(k1));
    const after_reset = (try atlas.reserve(k_big, .alpha8, 24, 24, 0, 20)).?;
    try std.testing.expectEqual(@as(u16, 0), after_reset.x);
}

test "utf8_utf16: round-trip and offset mapping for ASCII, CJK, and emoji surrogate pairs" {
    const allocator = std.testing.allocator;
    const conv = ui.platform.utf8_utf16;
    const sample = "Hi你好🚀!";

    const u16s = try conv.utf8ToUtf16(allocator, sample);
    defer allocator.free(u16s);
    // 'H'(1) 'i'(1) '你'(1) '好'(1) '🚀'(2 surrogate units) '!'(1) = 7 UTF-16 code units.
    try std.testing.expectEqual(@as(usize, 7), u16s.len);

    const back = try conv.utf16ToUtf8(allocator, u16s);
    defer allocator.free(back);
    try std.testing.expectEqualStrings(sample, back);

    // Byte offsets: "Hi" = 2, "你" = 3 (5), "好" = 3 (8), "🚀" = 4 (12), "!" = 1 (13).
    try std.testing.expectEqual(@as(usize, 2), conv.utf8OffsetToUtf16(sample, 2));
    try std.testing.expectEqual(@as(usize, 3), conv.utf8OffsetToUtf16(sample, 5));
    try std.testing.expectEqual(@as(usize, 4), conv.utf8OffsetToUtf16(sample, 8));
    try std.testing.expectEqual(@as(usize, 6), conv.utf8OffsetToUtf16(sample, 12));
    try std.testing.expectEqual(@as(usize, 7), conv.utf8OffsetToUtf16(sample, 13));

    try std.testing.expectEqual(@as(usize, 2), conv.utf16OffsetToUtf8(sample, 2));
    try std.testing.expectEqual(@as(usize, 5), conv.utf16OffsetToUtf8(sample, 3));
    try std.testing.expectEqual(@as(usize, 8), conv.utf16OffsetToUtf8(sample, 4));
    // Mid-surrogate unit snaps cleanly without splitting the 4-byte emoji.
    try std.testing.expectEqual(@as(usize, 12), conv.utf16OffsetToUtf8(sample, 6));
    try std.testing.expectEqual(@as(usize, 13), conv.utf16OffsetToUtf8(sample, 7));
}

test "InputBox: IME composition, single undo step, Cmd shortcuts, clipboard, and GUI caret rect" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "InputBox GUI", .width = 600, .height = 200 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .padding = ui.EdgeDecl.allPx(12),
    });
    doc.setRoot(root);

    var input = ui.InputBox.init(allocator);
    defer input.deinit();
    try input.setValue("hello ");
    input.focused = true;

    const node = try input.build(doc, 40);
    _ = try root.appendChild(node);
    try std.testing.expect(doc.focus(node));

    // IME composition start -> update -> end commits as a single undoable step.
    host.dispatchOsEvent(.{ .composition = .{ .kind = .start } });
    try std.testing.expect(input.isComposing());

    host.dispatchOsEvent(.{ .composition = .{
        .kind = .update,
        .data = "nihao",
        .selected_start = 2,
        .selected_end = 5,
    } });
    try std.testing.expect(input.isComposing());
    try std.testing.expectEqualStrings("nihao", input.compositionText());
    try std.testing.expectEqualStrings("hello ", input.getValue());

    // Caret rect resolves inside the laid-out input box and includes preedit text.
    _ = try host.renderFrame();
    const ime_state = doc.textInputState().?;
    try std.testing.expect(ime_state.marked_range != null);
    try std.testing.expect(ime_state.caret_rect.floatX() > 12.0);
    try std.testing.expect(ime_state.caret_rect.floatH() > 0.0);

    host.dispatchOsEvent(.{ .composition = .{ .kind = .end, .data = "你好" } });
    try std.testing.expect(!input.isComposing());
    try std.testing.expectEqualStrings("hello 你好", input.getValue());

    // Cmd+Z undoes the entire committed composition in one step.
    host.dispatchOsEvent(.{ .key = .{ .key = .{ .char = 'z' }, .mods = .{ .meta = true } } });
    try std.testing.expectEqualStrings("hello ", input.getValue());

    // Cmd+Shift+Z redoes it.
    host.dispatchOsEvent(.{ .key = .{ .key = .{ .char = 'z' }, .mods = .{ .meta = true, .shift = true } } });
    try std.testing.expectEqualStrings("hello 你好", input.getValue());

    // Cmd+A, Cmd+C, Cmd+Backspace, Cmd+V round-trip through GuiHost clipboard.
    host.dispatchOsEvent(.{ .key = .{ .key = .{ .char = 'a' }, .mods = .{ .meta = true } } });
    host.dispatchOsEvent(.{ .key = .{ .key = .{ .char = 'c' }, .mods = .{ .meta = true } } });
    host.dispatchOsEvent(.{ .key = .{ .key = .backspace, .mods = .{ .meta = true } } });
    try std.testing.expectEqualStrings("", input.getValue());
    host.dispatchOsEvent(.{ .key = .{ .key = .{ .char = 'v' }, .mods = .{ .meta = true } } });
    try std.testing.expectEqualStrings("hello 你好", input.getValue());
}

test "macOS CoreText native backend: font resolution, shaping, caret hit-test, and glyph rasterization" {
    if (!ui.platform.native_gui_enabled) return;

    const allocator = std.testing.allocator;
    var text = try ui.platform.Native.Text.init(allocator);
    defer text.deinit();

    const eng = text.textEngine();
    const font = ui.FontDesc{ .family = .system_ui, .size_px = 15.0 };
    const metrics = eng.fontMetrics(font);
    try std.testing.expect(metrics.ascent.toFloat() > 0.0);
    try std.testing.expect(metrics.line_height.toFloat() >= 15.0);

    const sample = "Hello 你好 🚀";
    const shaped = try eng.shapeFragment(allocator, font, sample);
    defer allocator.free(shaped.glyphs);
    try std.testing.expect(shaped.glyphs.len > 0);
    try std.testing.expect(shaped.width.toFloat() > 0.0);

    // Caret offset round-trips through hit testing for ASCII and CJK boundaries.
    const x_hello = eng.caretOffsetForByte(font, sample, 6);
    try std.testing.expectEqual(@as(usize, 6), eng.byteIndexForX(font, sample, x_hello));

    // Rasterize first shaped glyph at Retina 2x scale.
    const first = shaped.glyphs[0];
    var bmp = try text.rasterizeGlyph(allocator, first.font_id, first.glyph_id, 2.0);
    defer bmp.deinit(allocator);
    try std.testing.expect(bmp.width > 0 and bmp.height > 0);
    try std.testing.expect(bmp.pixels.len > 0);
}

test "GuiHost(Headless): proportional drag text selection, highlight DisplayList, and Cmd+C copy" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Selection GUI", .width = 640, .height = 300 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .padding = ui.EdgeDecl.allPx(16),
        .user_select = .text,
        .font_family = .system_ui,
        .font_size = 14.0,
    });
    doc.setRoot(root);

    const p = try doc.createElement(.p);
    _ = try p.appendText("Hello proportional world");
    _ = try root.appendChild(p);

    const before_list = try host.renderFrame();
    const fills_before = before_list.countKind(.fill_rect);

    // Double-click inside "proportional" (around x = 16 + width("Hello pro")) selects the word.
    const p_rect = p.boundingRect();
    const font = ui.FontDesc{ .family = .system_ui, .size_px = 14.0 };
    const click_x: f32 = @floatCast(p_rect.floatX() + doc.measureTextLogical(font, "Hello pro").toFloat());
    const click_y: f32 = @floatCast(p_rect.floatY() + p_rect.floatH() * 0.5);

    host.dispatchOsEvent(.{ .mouse = .{
        .kind = .down,
        .button = .left,
        .client_x = click_x,
        .client_y = click_y,
        .has_client_coords = true,
        .detail = 2,
    } });
    host.dispatchOsEvent(.{ .mouse = .{
        .kind = .up,
        .button = .left,
        .client_x = click_x,
        .client_y = click_y,
        .has_client_coords = true,
        .detail = 2,
    } });

    // Selection emits a highlight fill_rect in the GUI DisplayList.
    const after_list = try host.renderFrame();
    try std.testing.expect(after_list.countKind(.fill_rect) > fills_before);

    // Cmd+C copies the exact selected word into the host clipboard.
    host.dispatchOsEvent(.{ .key = .{ .key = .{ .char = 'c' }, .mods = .{ .meta = true } } });
    const copied = (try host.clipboardRead(allocator)).?;
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("proportional", copied);
}

test "GuiHost(Headless): ScrollView wheel scrolling and GUI track hit coordinates" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "ScrollView GUI", .width = 400, .height = 240 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    var sv: ui.ScrollView = undefined;
    try sv.init(doc, root, .{
        .width = doc.cols,
        .height = doc.rows,
        .content_height = doc.rows * 3,
    });
    for (0..doc.rows * 3) |_| {
        const line = try doc.createElement(.p);
        _ = try line.appendText("Scrollable markdown paragraph line");
        _ = try sv.contentNode().appendChild(line);
    }

    _ = try host.renderFrame();
    try std.testing.expect(sv.hasVerticalScrollbar());
    try std.testing.expectEqual(@as(usize, 0), sv.scrollTop());

    host.dispatchOsEvent(.{ .mouse = .{
        .kind = .wheel,
        .client_x = 100,
        .client_y = 100,
        .has_client_coords = true,
        .delta_y = 3,
    } });
    try std.testing.expectEqual(@as(usize, 3), sv.scrollTop());
}

test "GuiHost(Headless): pre preserves newlines, table cells fit code pills, and links open URLs" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Markdown Fixes", .width = 640, .height = 480 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .padding = ui.EdgeDecl.allPx(16),
        .font_family = .system_ui,
        .font_size = 14.0,
    });
    doc.setRoot(root);

    // 1. `<pre>` preserves explicit `\n` newlines on distinct vertical lines.
    const pre = try doc.createElement(.pre);
    try pre.setStyle(.{ .white_space = .pre_wrap });
    const code = try doc.createElement(.code);
    _ = try code.appendText("line1();\nline2();\nline3();");
    _ = try pre.appendChild(code);
    _ = try root.appendChild(pre);

    // 2. Table cell with monospace inline `<code>` pill does not overflow its column.
    const tbl = try doc.createElement(.table);
    const tbody = try doc.createElement(.tbody);
    const tr = try doc.createElement(.tr);
    const td1 = try doc.createElement(.td);
    const pill = try doc.createElement(.code);
    try pill.setStyle(.{ .padding = .{ .left = 4, .right = 4, .unit = .px }, .font_size = 13.0 });
    _ = try pill.appendText("renders");
    _ = try td1.appendChild(pill);
    const td2 = try doc.createElement(.td);
    _ = try td2.appendText("nicely");
    _ = try tr.appendChild(td1);
    _ = try tr.appendChild(td2);
    _ = try tbody.appendChild(tr);
    _ = try tbl.appendChild(tbody);
    _ = try root.appendChild(tbl);

    // 3. `<a href="...">` has pointing-hand cursor on hover and opens URL on click.
    const p = try doc.createElement(.p);
    const link = try doc.createElement(.a);
    try link.setAttribute("href", "https://example.com");
    _ = try link.appendText("Open docs");
    _ = try p.appendChild(link);
    _ = try root.appendChild(p);

    const list = try host.renderFrame();

    // Verify `<pre>` produced 3 text commands on strictly increasing Y coordinates.
    var pre_ys: [3]f64 = undefined;
    var pre_count: usize = 0;
    for (list.items()) |cmd| {
        if (cmd == .draw_text) {
            const t = cmd.draw_text;
            if (std.mem.startsWith(u8, t.text, "line")) {
                try std.testing.expect(pre_count < 3);
                pre_ys[pre_count] = t.y.toFloat();
                pre_count += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 3), pre_count);
    try std.testing.expect(pre_ys[1] > pre_ys[0]);
    try std.testing.expect(pre_ys[2] > pre_ys[1]);

    // Verify `renders` pill stays inside td1's bounding box.
    const td1_rect = td1.boundingRect();
    const pill_rect = pill.boundingRect();
    try std.testing.expect(pill_rect.floatRight() <= td1_rect.floatRight() + 0.5);

    // Verify hovering link sets `.pointer` cursor and clicking opens the URL.
    const link_rect = link.boundingRect();
    const lx: f32 = @floatCast(link_rect.floatX() + link_rect.floatW() * 0.5);
    const ly: f32 = @floatCast(link_rect.floatY() + link_rect.floatH() * 0.5);
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .move, .client_x = lx, .client_y = ly, .has_client_coords = true } });
    try std.testing.expectEqual(ui.Pointer.pointer, host.native_window.cursor);

    host.dispatchOsEvent(.{ .mouse = .{ .kind = .down, .button = .left, .client_x = lx, .client_y = ly, .has_client_coords = true, .detail = 1 } });
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .up, .button = .left, .client_x = lx, .client_y = ly, .has_client_coords = true, .detail = 1 } });
    try std.testing.expectEqualStrings("https://example.com", host.app.last_opened_url.?);
}
