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

test "GuiHost(Headless): Select opens logical-pixel popup, hovers, selects, and dismisses outside" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Select GUI", .width = 640, .height = 480 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .font_family = .system_ui,
        .font_size = 14.0,
    });
    doc.setRoot(root);

    var sel = ui.Select.init(allocator);
    defer sel.deinit();
    try sel.setOptions(&.{
        .{ .label = "Auto", .value = "auto" },
        .{ .label = "Light", .value = "light" },
        .{ .label = "Dark", .value = "dark" },
        .{ .label = "Disabled", .value = "disabled", .disabled = true },
    });
    _ = sel.select(0);

    const Tracker = struct {
        changes: usize = 0,
        fn onChange(ctx: ?*anyopaque, _: *ui.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.changes += 1;
        }
    };
    var tracker = Tracker{};

    const el = try sel.build(doc, 22);
    try el.setStyle(el.style().merge(.{
        .position = .absolute,
        .left = .{ .px = 120 },
        .top = .{ .px = 60 },
    }));
    _ = try root.appendChild(el);
    try el.addEventListener(.{ .context = &tracker, .change = Tracker.onChange });

    _ = try host.renderFrame();
    const ctrl_rect = el.boundingRect();
    try std.testing.expect(ctrl_rect.floatH() >= 26.0);
    try std.testing.expect(!sel.isOpen());

    // Click the select trigger to open the logical-pixel popup below it.
    const cx: f32 = @floatCast(ctrl_rect.floatX() + ctrl_rect.floatW() * 0.5);
    const cy: f32 = @floatCast(ctrl_rect.floatY() + ctrl_rect.floatH() * 0.5);
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .down, .button = .left, .client_x = cx, .client_y = cy, .has_client_coords = true, .detail = 1 } });
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .up, .button = .left, .client_x = cx, .client_y = cy, .has_client_coords = true, .detail = 1 } });
    try std.testing.expect(sel.isOpen());

    _ = try host.renderFrame();
    const popup_node = sel.popup.?;
    const popup_rect = popup_node.boundingRect();
    try std.testing.expect(popup_rect.floatY() > ctrl_rect.floatBottom());

    // Click the third row ("Dark", index 2) inside the popup.
    const opt2_x: f32 = @floatCast(popup_rect.floatX() + popup_rect.floatW() * 0.5);
    const opt2_y: f32 = @floatCast(popup_rect.floatY() + 1.0 + 4.0 + 28.0 * 2.5);
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .move, .client_x = opt2_x, .client_y = opt2_y, .has_client_coords = true } });
    try std.testing.expectEqual(@as(?usize, 2), sel.active);

    host.dispatchOsEvent(.{ .mouse = .{ .kind = .down, .button = .left, .client_x = opt2_x, .client_y = opt2_y, .has_client_coords = true, .detail = 1 } });
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .up, .button = .left, .client_x = opt2_x, .client_y = opt2_y, .has_client_coords = true, .detail = 1 } });
    try std.testing.expect(!sel.isOpen());
    try std.testing.expectEqual(@as(?usize, 2), sel.selectedIndex());
    try std.testing.expectEqual(@as(usize, 1), tracker.changes);

    // Reopen and click outside to dismiss without changing selection.
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .down, .button = .left, .client_x = cx, .client_y = cy, .has_client_coords = true, .detail = 1 } });
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .up, .button = .left, .client_x = cx, .client_y = cy, .has_client_coords = true, .detail = 1 } });
    try std.testing.expect(sel.isOpen());
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .down, .button = .left, .client_x = 10, .client_y = 10, .has_client_coords = true, .detail = 1 } });
    try std.testing.expect(!sel.isOpen());
    try std.testing.expectEqual(@as(?usize, 2), sel.selectedIndex());
}

test "GuiHost(Headless): ContextMenu mounts logical-pixel levels, opens submenu on hover, invokes click, and closes" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "ContextMenu GUI", .width = 640, .height = 480 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .font_family = .system_ui,
        .font_size = 14.0,
    });
    doc.setRoot(root);
    _ = try host.renderFrame();

    const State = struct {
        clicked: ?[]const u8 = null,
        hidden: bool = false,
        fn onSubClick(ctx: ?*anyopaque, _: ui.ContextMenuEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.clicked = "SubItem";
        }
        fn onHide(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            self.hidden = true;
        }
    };
    var state = State{};

    const submenu = [_]ui.ContextMenuItem{
        .{ .label = "SubItem", .type = .checkbox, .checked = true, .click = .{ .context = &state, .callback = State.onSubClick } },
    };
    const items = [_]ui.ContextMenuItem{
        .{ .label = "First" },
        .{ .label = "More", .type = .submenu, .submenu = &submenu },
        .{ .type = .separator },
        .{ .label = "Pull", .accelerator = "Cmd+P" },
    };

    const menu = try ui.contextmenu.popup(
        allocator,
        &items,
        .{ .anchor_px = .{ .x = 80, .y = 60 }, .min_width = 24 },
        .{ .context = &state, .callback = State.onHide },
    );
    defer menu.deinit();

    try menu.mount(doc);
    const list = try host.renderFrame();
    try std.testing.expect(list.countKind(.fill_rect) >= 1);
    try std.testing.expectEqual(@as(usize, 1), menu.levels.items.len);

    // Hover the submenu item ("More", index 1) in logical pixels.
    const lvl0 = menu.levels.items[0].gui_rect;
    const more_x = lvl0.x + lvl0.w * 0.5;
    const more_y = lvl0.y + 1.0 + 4.0 + 26.0 * 1.5;
    var hover_ev = ui.MouseEvent{
        .kind = .move,
        .client_x = more_x,
        .client_y = more_y,
        .has_client_coords = true,
    };
    try std.testing.expectEqual(ui.contextmenu.Action.none, menu.handleMouse(&hover_ev));
    try std.testing.expectEqual(@as(usize, 2), menu.levels.items.len);
    try std.testing.expectEqual(ui.Pointer.pointer, menu.pointerAtLogical(more_x, more_y));

    // Click the submenu item in level 1.
    const lvl1 = menu.levels.items[1].gui_rect;
    const sub_x = lvl1.x + lvl1.w * 0.5;
    const sub_y = lvl1.y + 1.0 + 4.0 + 26.0 * 0.5;
    var down_ev = ui.MouseEvent{
        .kind = .down,
        .button = .left,
        .client_x = sub_x,
        .client_y = sub_y,
        .has_client_coords = true,
    };
    var up_ev = ui.MouseEvent{
        .kind = .up,
        .button = .left,
        .client_x = sub_x,
        .client_y = sub_y,
        .has_client_coords = true,
    };
    _ = menu.handleMouse(&down_ev);
    _ = menu.handleMouse(&up_ev);
    try std.testing.expect(!menu.isOpen());
    try std.testing.expectEqualStrings("SubItem", state.clicked.?);
}

test "GuiHost(Headless): spinner uses GUI line metrics, borderless select is dense, and ScrollView supports pixel bounds" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Polish Checks", .width = 640, .height = 300 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .font_family = .monospace,
        .font_size = 14.0,
    });
    doc.setRoot(root);

    // 1. `<spinner>` gets full GUI line height (not 1px x 1px).
    const sp = try doc.createElement(.spinner);
    _ = try root.appendChild(sp);
    try sp.setSpinnerVariant(.braille);
    try sp.setAnimate(false);

    // 2. Borderless (dense) Select is shorter than standard bordered Select.
    var normal_sel = ui.Select.init(allocator);
    defer normal_sel.deinit();
    try normal_sel.setOptions(&.{.{ .label = "Dark" }});
    _ = normal_sel.select(0);
    const normal_el = try normal_sel.build(doc, 20);
    _ = try root.appendChild(normal_el);

    var dense_sel = ui.Select.init(allocator);
    defer dense_sel.deinit();
    dense_sel.borderless = true;
    try dense_sel.setOptions(&.{.{ .label = "Cozy" }});
    _ = dense_sel.select(0);
    const dense_el = try dense_sel.build(doc, 20);
    _ = try root.appendChild(dense_el);

    // 3. ScrollView with explicit pixel bounds enables vertical scrollbar and pixel scroll.
    var sv: ui.ScrollView = undefined;
    try sv.init(doc, root, .{
        .left_px = 300,
        .top_px = 10,
        .width_px = 200,
        .height_px = 120,
        .content_height_px = 400,
        .width = 20,
        .height = 6,
        .content_height = 20,
        .scrollbar = true,
    });

    const list = try host.renderFrame();
    const sp_rect = sp.boundingRect();
    try std.testing.expect(sp_rect.floatH() >= 12.0);
    try std.testing.expect(sp_rect.floatW() >= 8.0);
    try std.testing.expectEqual(@as(usize, 1), list.countKind(.draw_spinner));

    try std.testing.expect(dense_el.boundingRect().floatH() < normal_el.boundingRect().floatH());

    try std.testing.expect(sv.hasVerticalScrollbar());
    try std.testing.expect(sv.scrollToPxY(150.0));
    try std.testing.expectApproxEqAbs(@as(f64, 150.0), sv.scrollPxY(), 0.01);
    try std.testing.expect(sv.ensureVisiblePx(350.0, 380.0, 4.0));
    try std.testing.expect(sv.scrollPxY() > 200.0);
}

test "GuiHost(Headless): box_shadow round-trips through StoredStyle and emits draw_shadow before fill_rect" {
    const allocator = std.testing.allocator;
    const shadow = ui.BoxShadow{
        .offset_x = 2.0,
        .offset_y = 8.0,
        .blur_radius = 24.0,
        .spread_radius = 1.0,
        .color = .{ .r = 0, .g = 0, .b = 0, .a = 140 },
    };
    const stored = ui.style.StoredStyle.fromStyle(.{ .box_shadow = shadow });
    const unpacked = stored.toStyle();
    try std.testing.expectEqual(shadow, unpacked.box_shadow.?);

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Shadow GUI", .width = 400, .height = 300 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const card = try doc.createElement(.div);
    try card.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 40 },
        .top = .{ .px = 40 },
        .width = .{ .px = 160 },
        .height = .{ .px = 80 },
        .background = .{ .r = 30, .g = 30, .b = 38 },
        .border_radius = ui.CornerRadiiDecl.all(8),
        .box_shadow = shadow,
    });
    _ = try root.appendChild(card);

    const list = try host.renderFrame();
    try std.testing.expectEqual(@as(usize, 1), list.countKind(.draw_shadow));

    var shadow_idx: ?usize = null;
    var fill_idx: ?usize = null;
    for (list.items(), 0..) |cmd, idx| {
        switch (cmd) {
            .draw_shadow => |sh| {
                shadow_idx = idx;
                try std.testing.expectEqual(shadow, sh.shadow);
                try std.testing.expectApproxEqAbs(@as(f32, 8.0), sh.corner_radii.top_left, 0.01);
            },
            .fill_rect => fill_idx = idx,
            else => {},
        }
    }
    try std.testing.expect(shadow_idx != null and fill_idx != null);
    try std.testing.expect(shadow_idx.? < fill_idx.?);
}

test "GuiHost(Headless): ui.Icon maps Codicon Unicode codepoints to tinted SVG images in GUI mode" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Icon SVG GUI", .width = 400, .height = 200 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .display = .flex,
        .align_items = .center,
    });
    doc.setRoot(root);

    // Search Codicon U+EA6D should become an SVG `<img>` child inside the Icon `<span>` in GUI mode.
    const icon = try ui.Icon.create(root, "\u{EA6D}", .{
        .color = .{ .r = 232, .g = 232, .b = 242 },
        .background = .{ .r = 46, .g = 46, .b = 60 },
    });
    const list = try host.renderFrame();

    if (ui.image_decode.magickwand_available) {
        const child = icon.firstChild().?;
        try std.testing.expect(child.isTag(.img));
        try std.testing.expectEqual(@as(usize, 1), list.countKind(.draw_image));
        try std.testing.expect(icon.boundingRect().floatW() >= 16.0);
        try std.testing.expect(icon.boundingRect().floatH() >= 16.0);
    }
}

test "GuiHost(Headless): CSS border widths, styles (solid/dashed/dotted/double), and border_radius preserve exact pixels" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "CSS Borders GUI", .width = 500, .height = 300 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    // Explicit thick asymmetric pixel border with custom border_radius and dashed style.
    const box_a = try doc.createElement(.div);
    try box_a.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 20 },
        .top = .{ .px = 20 },
        .width = .{ .px = 120 },
        .height = .{ .px = 60 },
        .border = .{ .top = 2, .right = 4, .bottom = 6, .left = 8, .unit = .px },
        .border_style = .dashed,
        .border_color = .{ .r = 120, .g = 180, .b = 255 },
        .border_radius = .{ .top_left = 12, .top_right = 4, .bottom_right = 12, .bottom_left = 4 },
    });
    _ = try root.appendChild(box_a);

    // Cell-authored border (border = all(1)) resolves to crisp 1px in GUI mode (not cell-thick).
    const box_b = try doc.createElement(.div);
    try box_b.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 200 },
        .top = .{ .px = 20 },
        .width = .{ .px = 100 },
        .height = .{ .px = 40 },
        .border = ui.EdgeDecl.all(1),
        .border_style = .double,
        .border_color = .{ .r = 100, .g = 220, .b = 160 },
    });
    _ = try root.appendChild(box_b);

    const list = try host.renderFrame();
    try std.testing.expectEqual(@as(usize, 2), list.countKind(.stroke_border));

    var seen_a = false;
    var seen_b = false;
    for (list.items()) |cmd| {
        if (cmd == .stroke_border) {
            const b = cmd.stroke_border;
            if (b.style == .dashed) {
                seen_a = true;
                try std.testing.expectApproxEqAbs(@as(f64, 2.0), b.widths.top.toFloat(), 0.01);
                try std.testing.expectApproxEqAbs(@as(f64, 4.0), b.widths.right.toFloat(), 0.01);
                try std.testing.expectApproxEqAbs(@as(f64, 6.0), b.widths.bottom.toFloat(), 0.01);
                try std.testing.expectApproxEqAbs(@as(f64, 8.0), b.widths.left.toFloat(), 0.01);
                try std.testing.expectApproxEqAbs(@as(f32, 12.0), b.corner_radii.top_left, 0.01);
                try std.testing.expectApproxEqAbs(@as(f32, 4.0), b.corner_radii.top_right, 0.01);
            } else if (b.style == .double) {
                seen_b = true;
                try std.testing.expectApproxEqAbs(@as(f64, 1.0), b.widths.top.toFloat(), 0.01);
                try std.testing.expectApproxEqAbs(@as(f64, 1.0), b.widths.left.toFloat(), 0.01);
            }
        }
    }
    try std.testing.expect(seen_a and seen_b);
}

test "GuiHost(Headless): sink-backed images use intrinsic logical pixels without cell scaling or Kitty cap" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Image Sizing GUI", .width = 800, .height = 600 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .padding = ui.EdgeDecl.allPx(16),
    });
    doc.setRoot(root);

    // 1x1 PNG must size to 1x1 logical pixels, not 1*cell_width x 1*cell_height.
    const png_1x1 = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=";
    const tiny = try doc.createElement(.img);
    try tiny.setSrc(png_1x1, std.testing.io);
    _ = try root.appendChild(tiny);

    var svg_icon: ?*ui.Node = null;
    var large_img: ?*ui.Node = null;
    var clamped_img: ?*ui.Node = null;
    var tall_inline: ?*ui.Node = null;
    var tall_label: ?*ui.Node = null;
    if (ui.image_decode.magickwand_available) {
        const p_icon = try doc.createElement(.p);
        const icon = try doc.createElement(.img);
        try icon.setSrc("data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='16' height='16' viewBox='0 0 32 32'><circle cx='16' cy='16' r='16' fill='blue'/></svg>", std.testing.io);
        _ = try p_icon.appendChild(icon);
        _ = try p_icon.appendText(" Linux");
        _ = try root.appendChild(p_icon);
        svg_icon = icon;

        // Larger than Kitty's 297-cell placeholder table: must preserve full 400x200 size.
        const large_src = "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='400' height='200'><rect width='400' height='200' fill='green'/></svg>";
        const large = try doc.createElement(.img);
        try large.setSrc(large_src, std.testing.io);
        _ = try root.appendChild(large);
        large_img = large;

        // Constrained by max-width: 100% inside a 300px box: must scale to 300x150.
        const narrow = try doc.createElement(.div);
        try narrow.setStyle(.{ .width = .{ .px = 300 } });
        const clamped = try doc.createElement(.img);
        try clamped.setStyle(.{ .max_width = .{ .percent = 100 } });
        try clamped.setSrc(large_src, std.testing.io);
        _ = try narrow.appendChild(clamped);
        _ = try root.appendChild(narrow);
        clamped_img = clamped;

        // Inline 40x40 image aligns its bottom with the following text's baseline.
        const row = try doc.createElement(.p);
        const tall = try doc.createElement(.img);
        try tall.setSrc("data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='40' height='40'><rect width='40' height='40' fill='red'/></svg>", std.testing.io);
        _ = try row.appendChild(tall);
        const label = try doc.createElement(.span);
        _ = try label.appendText("aligned");
        _ = try row.appendChild(label);
        _ = try root.appendChild(row);
        tall_inline = tall;
        tall_label = label;
    }

    const list = try host.renderFrame();
    const tiny_rect = tiny.boundingRect();
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), tiny_rect.floatW(), 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), tiny_rect.floatH(), 0.01);

    if (ui.image_decode.magickwand_available) {
        const icon_rect = svg_icon.?.boundingRect();
        try std.testing.expectApproxEqAbs(@as(f64, 16.0), icon_rect.floatW(), 0.01);
        try std.testing.expectApproxEqAbs(@as(f64, 16.0), icon_rect.floatH(), 0.01);

        const large_rect = large_img.?.boundingRect();
        try std.testing.expectApproxEqAbs(@as(f64, 400.0), large_rect.floatW(), 0.01);
        try std.testing.expectApproxEqAbs(@as(f64, 200.0), large_rect.floatH(), 0.01);

        const clamped_rect = clamped_img.?.boundingRect();
        try std.testing.expectApproxEqAbs(@as(f64, 300.0), clamped_rect.floatW(), 0.01);
        try std.testing.expectApproxEqAbs(@as(f64, 150.0), clamped_rect.floatH(), 0.01);

        const tall_rect = tall_inline.?.boundingRect();
        const label_rect = tall_label.?.boundingRect();
        try std.testing.expectApproxEqAbs(@as(f64, 40.0), tall_rect.floatW(), 0.01);
        try std.testing.expectApproxEqAbs(@as(f64, 40.0), tall_rect.floatH(), 0.01);
        try std.testing.expect(label_rect.floatY() > tall_rect.floatY());

        try std.testing.expectEqual(@as(usize, 5), list.countKind(.draw_image));
    }
}

test "GuiHost(Headless): column flex card resolves px max_width in GUI pixels and box_shadow does not leak to anonymous text items" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Flex & Shadow GUI", .width = 960, .height = 600 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .display = .flex,
        .flex_direction = .column,
        .padding = ui.EdgeDecl.allPx(20),
    });
    doc.setRoot(root);

    // Column flex item with px max_width (like inputbox/select Form cards).
    const card = try doc.createElement(.div);
    try card.setStyle(.{
        .display = .flex,
        .flex_direction = .column,
        .max_width = .{ .px = 680 },
        .padding = ui.EdgeDecl.allPx(20),
        .border = ui.EdgeDecl.allPx(1),
        .flex_shrink = 0,
    });
    _ = try card.appendText("Form");
    _ = try root.appendChild(card);

    // Flex container with box_shadow + direct text child (wrapped in anonymous_flex_item).
    const pill = try doc.createElement(.div);
    try pill.setStyle(.{
        .width = .{ .px = 148 },
        .height = .{ .px = 48 },
        .display = .flex,
        .align_items = .center,
        .justify_content = .center,
        .border = ui.EdgeDecl.allPx(1),
        .border_radius = ui.CornerRadiiDecl.all(24),
        .box_shadow = .{ .offset_y = 4, .blur_radius = 16, .color = .{ .r = 47, .g = 129, .b = 247, .a = 72 } },
        .background = .{ .r = 28, .g = 30, .b = 38 },
        .flex_shrink = 0,
    });
    _ = try pill.appendText("pill (24px)");
    _ = try root.appendChild(pill);

    const list = try host.renderFrame();

    // Card content width = 680px, border-box = 680 + 40 + 2 = 722px (not 680/8 = 85px!).
    const card_rect = card.boundingRect();
    try std.testing.expectApproxEqAbs(@as(f64, 722.0), card_rect.floatW(), 0.5);

    // Only the pill itself emits draw_shadow — never the anonymous flex item wrapping its text.
    try std.testing.expectEqual(@as(usize, 1), list.countKind(.draw_shadow));
    for (list.items()) |cmd| {
        if (cmd == .draw_shadow) {
            try std.testing.expectApproxEqAbs(@as(f64, 150.0), cmd.draw_shadow.rect.floatW(), 0.5);
            try std.testing.expectApproxEqAbs(@as(f64, 50.0), cmd.draw_shadow.rect.floatH(), 0.5);
        }
    }
}

test "GuiHost(Headless): animated GIFs advance frames after presentation via WorkerIo" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const gif_bytes = @embedFile("testdata/loop.gif");
    const encoded_len = std.base64.standard.Encoder.calcSize(gif_bytes.len);
    const data_url = try allocator.alloc(u8, "data:image/gif;base64,".len + encoded_len);
    defer allocator.free(data_url);
    @memcpy(data_url[0.."data:image/gif;base64,".len], "data:image/gif;base64,");
    _ = std.base64.standard.Encoder.encode(data_url["data:image/gif;base64,".len..], gif_bytes);

    var worker = try ui.WorkerIo.init(allocator, std.testing.io, .{});
    defer worker.deinit();

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Animated GIF GUI", .width = 320, .height = 240 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{ .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
    doc.setRoot(root);

    const img = try doc.createElement(.img);
    try img.setSrc(data_url, worker.io());
    _ = try root.appendChild(img);

    // Wait for initial async decode to finish.
    var spins: usize = 0;
    while (doc.images.entryForSrc(data_url) == null and spins < 200) : (spins += 1) {
        if (!worker.dispatch()) {
            std.testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }
    try std.testing.expect(doc.images.entryForSrc(data_url) != null);

    // Present frame 0 -> schedules frame 1 decoding & timer in WorkerIo.
    _ = try host.renderFrame();
    try std.testing.expectEqual(@as(usize, 0), host.image_sink.frame_update_count);

    // Drive WorkerIo timers and completions until frame 1 uploads, then present frame 1 and verify frame 2 uploads.
    for ([_]usize{ 1, 2 }) |expected_updates| {
        spins = 0;
        while (host.image_sink.frame_update_count < expected_updates and spins < 200) : (spins += 1) {
            if (!worker.dispatch()) {
                const wait_ms = worker.nextTimeoutMs(25) orelse 5;
                if (wait_ms > 0) std.testing.io.sleep(.fromMilliseconds(@intCast(wait_ms)), .awake) catch {};
            }
        }
        try std.testing.expectEqual(expected_updates, host.image_sink.frame_update_count);
        _ = try host.renderFrame();
    }
}

test "GuiHost(Headless): hovering anywhere over an <a> link sets cursor to pointer" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Link Cursor GUI", .width = 480, .height = 200 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .padding = ui.EdgeDecl.allPx(16),
        .pointer = .text,
    });
    doc.setRoot(root);

    const p = try doc.createElement(.p);
    _ = try p.appendText("Visit ");
    const link = try doc.createElement(.a);
    try link.setAttribute("href", "https://example.com");
    _ = try link.appendText("Minecode");
    _ = try p.appendChild(link);
    _ = try p.appendText(" now.");
    _ = try root.appendChild(p);

    _ = try host.renderFrame();
    const link_rect = link.boundingRect();
    try std.testing.expect(link_rect.floatW() > 20.0);
    try std.testing.expect(link_rect.floatH() > 10.0);

    // Top, middle, and lower pixels of the link text all resolve to `.pointer`.
    const mid_x: f32 = @floatCast(link_rect.floatX() + link_rect.floatW() * 0.5);
    for ([_]f64{ 0.1, 0.5, 0.85 }) |frac| {
        const y: f32 = @floatCast(link_rect.floatY() + link_rect.floatH() * frac);
        host.dispatchOsEvent(.{ .mouse = .{
            .kind = .move,
            .client_x = mid_x,
            .client_y = y,
            .has_client_coords = true,
        } });
        try std.testing.expectEqual(ui.Pointer.pointer, host.native_window.cursor);
    }

    // Moving onto surrounding prose resolves back to `.text`.
    host.dispatchOsEvent(.{ .mouse = .{
        .kind = .move,
        .client_x = @floatCast(link_rect.floatX() - 10.0),
        .client_y = @floatCast(link_rect.floatY() + link_rect.floatH() * 0.5),
        .has_client_coords = true,
    } });
    try std.testing.expectEqual(ui.Pointer.text, host.native_window.cursor);
}

test "GuiHost(Headless): Checkbox supports indeterminate third state, HTML click clearing, and GUI dash painting" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .title = "Checkbox Indeterminate", .width = 320, .height = 160 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .padding = ui.EdgeDecl.allPx(12),
    });
    doc.setRoot(root);

    const cb = try ui.Checkbox.create(root, .{
        .checked = false,
        .indeterminate = true,
        .theme = ui.Checkbox.plain_theme,
        .style = .{ .display = .block, .width = .{ .px = 16 }, .height = .{ .px = 16 } },
    });
    try std.testing.expect(cb.isIndeterminate());
    try std.testing.expect(!cb.isChecked());
    try std.testing.expectEqualStrings("⊟", cb.firstChild().?.textData());

    // Indeterminate paints blue filled rect + centered white dash fill_rect (no checkmark text).
    const list = try host.renderFrame();
    var blue_fills: usize = 0;
    var white_dash_fills: usize = 0;
    for (list.items()) |cmd| {
        if (cmd == .fill_rect) {
            const c = cmd.fill_rect.color;
            if (c.r == 47 and c.g == 129 and c.b == 247) blue_fills += 1;
            if (c.r == 255 and c.g == 255 and c.b == 255 and cmd.fill_rect.rect.floatW() == 8.0 and cmd.fill_rect.rect.floatH() == 2.0) {
                white_dash_fills += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), blue_fills);
    try std.testing.expectEqual(@as(usize, 1), white_dash_fills);
    try std.testing.expectEqual(@as(usize, 0), list.countKind(.draw_text));

    // Clicking clears indeterminate and toggles checked, matching HTML activation behavior.
    const rect = cb.boundingRect();
    const cx: f32 = @floatCast(rect.floatX() + rect.floatW() * 0.5);
    const cy: f32 = @floatCast(rect.floatY() + rect.floatH() * 0.5);
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .down, .button = .left, .client_x = cx, .client_y = cy, .has_client_coords = true } });
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .up, .button = .left, .client_x = cx, .client_y = cy, .has_client_coords = true } });
    try std.testing.expect(!cb.isIndeterminate());
    try std.testing.expect(cb.isChecked());
    try std.testing.expectEqualStrings("☑", cb.firstChild().?.textData());

    // A checkbox with an explicit `id` still fires `click` when the DOM is
    // rebuilt between mouseDown and mouseUp (as in `rebuild_after_event` scenes).
    const RebuildState = struct {
        clicks: usize = 0,
        fn onClick(ctx: ?*anyopaque, _: *ui.MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.clicks += 1;
        }
        fn mount(d: *ui.Document, state: *@This()) !*ui.Node {
            d.clear();
            const r = try d.createElement(.div);
            try r.setStyle(.{ .width = .{ .percent = 100 }, .height = .{ .percent = 100 }, .padding = ui.EdgeDecl.allPx(12) });
            d.setRoot(r);
            const c = try ui.Checkbox.create(r, .{
                .checked = false,
                .style = .{ .display = .block, .width = .{ .px = 16 }, .height = .{ .px = 16 } },
            });
            try c.setAttribute("id", "todo-check-0");
            try c.addEventListener(.{ .context = state, .click = onClick });
            return c;
        }
    };
    var rebuild_state = RebuildState{};
    const c1 = try RebuildState.mount(doc, &rebuild_state);
    _ = try host.renderFrame();
    const c1_rect = c1.boundingRect();
    const x1: f32 = @floatCast(c1_rect.floatX() + c1_rect.floatW() * 0.5);
    const y1: f32 = @floatCast(c1_rect.floatY() + c1_rect.floatH() * 0.5);
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .down, .button = .left, .client_x = x1, .client_y = y1, .has_client_coords = true } });
    // Simulate rebuild_after_event tearing down and recreating the DOM before mouseUp.
    _ = try RebuildState.mount(doc, &rebuild_state);
    _ = try host.renderFrame();
    host.dispatchOsEvent(.{ .mouse = .{ .kind = .up, .button = .left, .client_x = x1, .client_y = y1, .has_client_coords = true } });
    try std.testing.expectEqual(@as(usize, 1), rebuild_state.clicks);
}

test "gui: cursor provider renders caret in DisplayList and respects modal suppression" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .width = 400, .height = 200, .cell_width_px = 10, .cell_height_px = 20 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);

    const Provider = struct {
        suppress: bool = false,
        fn resolveCaret(_: *anyopaque) ui.Window.CursorResult {
            return .{ .caret = .{ .row = 2, .col = 3, .shape = .block } };
        }
        fn resolveModal(ctx: *anyopaque) ui.Window.CursorResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return if (self.suppress) .suppress else .pass;
        }
    };
    var provider = Provider{};
    const editor_reg = try host.window().addCursorProvider(.{
        .context = &provider,
        .resolve = Provider.resolveCaret,
        .priority = -10,
    });
    defer host.window().removeCursorProvider(editor_reg);
    const modal_reg = try host.window().addCursorProvider(.{
        .context = &provider,
        .resolve = Provider.resolveModal,
        .priority = 10,
    });
    defer host.window().removeCursorProvider(modal_reg);

    const list1 = try host.renderFrame();
    var caret_rect: ?ui.Rect = null;
    for (list1.items()) |cmd| {
        if (cmd == .draw_caret) caret_rect = cmd.draw_caret.rect;
    }
    try std.testing.expect(caret_rect != null);
    try std.testing.expectApproxEqAbs(@as(f64, 30.0), caret_rect.?.floatX(), 0.5);
    try std.testing.expectApproxEqAbs(@as(f64, 40.0), caret_rect.?.floatY(), 0.5);
    try std.testing.expect(host.native_window.ime_enabled);

    host.setImeSuppressed(true);
    try std.testing.expect(!host.native_window.ime_enabled);
    host.setImeSuppressed(false);
    try std.testing.expect(host.native_window.ime_enabled);

    provider.suppress = true;
    const list2 = try host.renderFrame();
    var saw_caret = false;
    for (list2.items()) |cmd| {
        if (cmd == .draw_caret) saw_caret = true;
    }
    try std.testing.expect(!saw_caret);
    try std.testing.expect(!host.native_window.ime_enabled);
}

test "gui: close request veto and FdWatcher registration" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .width = 320, .height = 200 });
    defer host.destroy();

    const Hook = struct {
        veto: bool = true,
        close_seen: usize = 0,
        fn before(ctx: *anyopaque, ev: ui.OsEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev == .close_requested) {
                self.close_seen += 1;
                return self.veto;
            }
            return false;
        }
    };
    var hook = Hook{};
    host.setEventHook(.{ .context = &hook, .before_event = Hook.before });
    defer host.setEventHook(null);

    try std.testing.expect(host.dispatchOsEventConsumed(.close_requested));
    try std.testing.expectEqual(@as(usize, 1), hook.close_seen);
    try std.testing.expect(!host.closed);

    hook.veto = false;
    try std.testing.expect(!host.dispatchOsEventConsumed(.close_requested));
    try std.testing.expect(host.closed);

    const watcher = host.fdWatcher();
    const dummy_cb = struct {
        fn onReady(_: *anyopaque, _: i16) void {}
    }.onReady;
    var dummy: u8 = 0;
    const fd: ui.fd_watcher.Fd = if (@import("builtin").os.tag == .windows) {} else 0;
    const reg = try watcher.registerFd(fd, 1, &dummy, dummy_cb);
    try std.testing.expectEqual(@as(usize, 1), host.app.active_fd_watches);
    watcher.updateFd(reg, 1);
    watcher.unregisterFd(reg);
    try std.testing.expectEqual(@as(usize, 0), host.app.active_fd_watches);
}

test "gui: ScrollView keeps scrollbar thumb flush to right edge after setViewportRect" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .width = 400, .height = 200 });
    defer host.destroy();

    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    var sv: ui.ScrollView = undefined;
    try sv.init(doc, root, .{
        .left = 0,
        .top = 0,
        .width = 25,
        .height = 10,
        .content_height = 40,
        .scrollbar = true,
        .thumb_color = .{ .r = 120, .g = 120, .b = 120 },
    });
    sv.setViewportRect(0, 0, 25, 10);
    _ = try host.renderFrame();

    const root_rect = sv.root.boundingRect();
    const track_rect = sv.track.?.boundingRect();
    const thumb_rect = sv.thumb.?.boundingRect();
    try std.testing.expectApproxEqAbs(root_rect.floatRight(), track_rect.floatRight(), 0.5);
    try std.testing.expectApproxEqAbs(root_rect.floatRight(), thumb_rect.floatRight(), 0.5);
}

test "gui: rule and hairline decorations emit 1px edge lines and cell_borders keeps CSS borders" {
    const allocator = std.testing.allocator;
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{ .width = 400, .height = 200 });
    defer host.destroy();

    host.window().setCellBorders(true);
    const doc = host.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .px = 400 },
        .height = .{ .px = 200 },
    });
    doc.setRoot(root);

    const panel = try doc.createElement(.div);
    try panel.setStyle(.{
        .position = .absolute,
        .left = .{ .px = 0 },
        .top = .{ .px = 0 },
        .width = .{ .px = 180 },
        .height = .{ .px = 200 },
        .border = .{ .left = 1 },
        .border_color = .{ .r = 90, .g = 100, .b = 110 },
    });
    try panel.setDecoration(.{ .rule = .{
        .edge = .right,
        .color = .{ .r = 70, .g = 70, .b = 70 },
        .background = .{ .r = 30, .g = 30, .b = 30 },
    } });
    _ = try root.appendChild(panel);

    const list = try host.renderFrame();
    var saw_border = false;
    var saw_right_rule = false;
    for (list.items()) |cmd| {
        switch (cmd) {
            .stroke_border => |b| {
                if (b.color.r == 90 and b.widths.left.toFloat() >= 0.9) saw_border = true;
            },
            .draw_rule => |r| {
                if (r.color.r == 70 and @abs(r.rect.floatX() - 179.0) <= 0.5 and @abs(r.rect.floatW() - 1.0) <= 0.5) {
                    saw_right_rule = true;
                }
            },
            else => {},
        }
    }
    try std.testing.expect(saw_border);
    try std.testing.expect(saw_right_rule);
}

test "gui: Icon SVG catalog maps core VS Code codicons including folder-opened" {
    try std.testing.expect(ui.Icon.svgs.hasSvg(0xEAF0)); // files
    try std.testing.expect(ui.Icon.svgs.hasSvg(0xEAF7)); // folder-opened
    try std.testing.expect(ui.Icon.svgs.hasSvg(0xEA68)); // source-control
    try std.testing.expect(ui.Icon.svgs.hasSvg(0xEAE6)); // extensions
    try std.testing.expect(ui.Icon.svgs.hasSvg(0xEA79)); // beaker
    try std.testing.expect(ui.Icon.svgs.hasSvg(0xEBD2)); // layers
    try std.testing.expect(ui.Icon.svgs.hasSvg(0xEC6F)); // git-branch
    try std.testing.expect(ui.Icon.svgs.hasSvg(0x00D7)); // × close

    // Icon.setContent safely replaces an existing text child with an SVG <img>,
    // reuses the <img> on subsequent SVG updates, and falls back to text cleanly.
    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(std.testing.allocator, .{ .width = 200, .height = 100 });
    defer host.destroy();
    const doc = host.document();
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const slot = try doc.createElement(.div);
    _ = try slot.appendChild(try doc.createText(""));
    _ = try root.appendChild(slot);

    const used_svg = try ui.Icon.setContent(slot, "\u{ea83}", .{ .r = 200, .g = 200, .b = 200 }, 14);
    if (ui.Icon.canRenderSvg(doc, "\u{ea83}")) {
        try std.testing.expect(used_svg);
        try std.testing.expect(slot.firstChild().?.isTag(.img));
        try std.testing.expect(try ui.Icon.setContent(slot, "\u{eaf7}", .{ .r = 220, .g = 220, .b = 220 }, 14));
        try std.testing.expect(slot.firstChild().?.isTag(.img));
    }
    try std.testing.expect(!try ui.Icon.setContent(slot, "plain", .{ .r = 200, .g = 200, .b = 200 }, 14));
    try std.testing.expect(slot.firstChild().?.kind() == .text);
}
