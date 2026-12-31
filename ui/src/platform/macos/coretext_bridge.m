#import "macos_bridge.h"

#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>

struct UiMacText {
    CFMutableArrayRef fonts; // array of CTFontRef; index = font_id
    CTFontDescriptorRef pua_fallback_desc; // installed Nerd Font / Codicon fallback
};

static bool font_has_codicon_glyph(CTFontDescriptorRef desc) {
    if (!desc) return false;
    CTFontRef probe = CTFontCreateWithFontDescriptor(desc, 13.0, NULL);
    if (!probe) return false;
    UniChar ch = 0xEA62; // Codicon `repo`
    CGGlyph glyph = 0;
    bool ok = CTFontGetGlyphsForCharacters(probe, &ch, &glyph, 1) && glyph != 0;
    CFRelease(probe);
    return ok;
}

static CTFontDescriptorRef discover_pua_fallback(void) {
    // Prefer dedicated Nerd Font Symbols / Codicon fonts first.
    const char *preferred[] = {
        "Symbols Nerd Font Mono",
        "Symbols Nerd Font",
        "codicon",
        "CaskaydiaCove Nerd Font Mono",
        "JetBrainsMono Nerd Font Mono",
        "MesloLGS Nerd Font Mono",
        "Hack Nerd Font Mono",
        "FiraCode Nerd Font Mono",
    };
    for (size_t i = 0; i < sizeof(preferred) / sizeof(preferred[0]); i++) {
        CFStringRef name = CFStringCreateWithCString(kCFAllocatorDefault, preferred[i], kCFStringEncodingUTF8);
        if (!name) continue;
        CTFontDescriptorRef desc = CTFontDescriptorCreateWithNameAndSize(name, 0.0);
        CFRelease(name);
        if (desc) {
            if (font_has_codicon_glyph(desc)) return desc;
            CFRelease(desc);
        }
    }

    // Fallback scan across all installed fonts for any Nerd Font / Codicon family.
    CTFontCollectionRef collection = CTFontCollectionCreateFromAvailableFonts(NULL);
    if (!collection) return NULL;
    CFArrayRef descs = CTFontCollectionCreateMatchingFontDescriptors(collection);
    CFRelease(collection);
    if (!descs) return NULL;

    CTFontDescriptorRef found = NULL;
    CFIndex count = CFArrayGetCount(descs);
    for (CFIndex i = 0; i < count && !found; i++) {
        CTFontDescriptorRef desc = (CTFontDescriptorRef)CFArrayGetValueAtIndex(descs, i);
        CFStringRef family = (CFStringRef)CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute);
        if (!family) continue;
        bool is_candidate =
            CFStringFind(family, CFSTR("Nerd"), kCFCompareCaseInsensitive).location != kCFNotFound ||
            CFStringFind(family, CFSTR("Codicon"), kCFCompareCaseInsensitive).location != kCFNotFound;
        CFRelease(family);
        if (!is_candidate) continue;

        CFStringRef style = (CFStringRef)CTFontDescriptorCopyAttribute(desc, kCTFontStyleNameAttribute);
        bool is_regular = true;
        if (style) {
            is_regular = CFStringFind(style, CFSTR("Regular"), kCFCompareCaseInsensitive).location != kCFNotFound;
            CFRelease(style);
        }
        if (!is_regular) continue;

        if (font_has_codicon_glyph(desc)) {
            CFRetain(desc);
            found = desc;
        }
    }
    CFRelease(descs);
    return found;
}

static CTFontRef attach_pua_cascade(UiMacText *text, CTFontRef font, CGFloat size) {
    if (!text || !text->pua_fallback_desc || !font) {
        if (font) CFRetain(font);
        return font;
    }
    CFArrayRef defaults = CTFontCopyDefaultCascadeListForLanguages(font, NULL);
    CFMutableArrayRef cascade = defaults
        ? CFArrayCreateMutableCopy(kCFAllocatorDefault, 0, defaults)
        : CFArrayCreateMutable(kCFAllocatorDefault, 2, &kCFTypeArrayCallBacks);
    if (defaults) CFRelease(defaults);
    if (!cascade) {
        CFRetain(font);
        return font;
    }
    CFArrayAppendValue(cascade, text->pua_fallback_desc);

    const void *keys[] = { kCTFontCascadeListAttribute };
    const void *vals[] = { cascade };
    CFDictionaryRef attrs = CFDictionaryCreate(
        kCFAllocatorDefault, keys, vals, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFRelease(cascade);

    CTFontDescriptorRef base_desc = CTFontCopyFontDescriptor(font);
    CTFontDescriptorRef new_desc = attrs && base_desc
        ? CTFontDescriptorCreateCopyWithAttributes(base_desc, attrs)
        : NULL;
    CTFontRef result = new_desc ? CTFontCreateCopyWithAttributes(font, size, NULL, new_desc) : NULL;
    if (new_desc) CFRelease(new_desc);
    if (base_desc) CFRelease(base_desc);
    if (attrs) CFRelease(attrs);
    if (!result) {
        CFRetain(font);
        return font;
    }
    return result;
}

static uint32_t intern_ctfont(UiMacText *text, CTFontRef font) {
    CFIndex count = CFArrayGetCount(text->fonts);
    for (CFIndex i = 0; i < count; i++) {
        CTFontRef existing = (CTFontRef)CFArrayGetValueAtIndex(text->fonts, i);
        if (existing == font || CFEqual(existing, font)) {
            return (uint32_t)i;
        }
    }
    CFArrayAppendValue(text->fonts, font);
    return (uint32_t)count;
}

static CTFontRef font_for_id(UiMacText *text, uint32_t font_id) {
    CFIndex count = CFArrayGetCount(text->fonts);
    if (count == 0) return NULL;
    if ((CFIndex)font_id >= count) return (CTFontRef)CFArrayGetValueAtIndex(text->fonts, 0);
    return (CTFontRef)CFArrayGetValueAtIndex(text->fonts, (CFIndex)font_id);
}

static CGFloat css_weight_to_ct_weight(uint16_t weight) {
    if (weight <= 150) return -0.8;
    if (weight <= 250) return -0.6;
    if (weight <= 350) return -0.4;
    if (weight <= 450) return 0.0;
    if (weight <= 550) return 0.23;
    if (weight <= 650) return 0.3;
    if (weight <= 750) return 0.4;
    if (weight <= 850) return 0.56;
    return 0.62;
}

UiMacText *ui_mac_text_create(void) {
    UiMacText *text = (UiMacText *)calloc(1, sizeof(UiMacText));
    if (!text) return NULL;
    text->fonts = CFArrayCreateMutable(kCFAllocatorDefault, 32, &kCFTypeArrayCallBacks);
    if (!text->fonts) {
        free(text);
        return NULL;
    }
    text->pua_fallback_desc = discover_pua_fallback();
    // Seed font_id 0 with the default 13pt system UI font.
    CTFontRef def = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 13.0, NULL);
    if (def) {
        CTFontRef with_pua = attach_pua_cascade(text, def, 13.0);
        CFRelease(def);
        if (with_pua) {
            CFArrayAppendValue(text->fonts, with_pua);
            CFRelease(with_pua);
        }
    }
    return text;
}

void ui_mac_text_destroy(UiMacText *text) {
    if (!text) return;
    if (text->pua_fallback_desc) CFRelease(text->pua_fallback_desc);
    if (text->fonts) CFRelease(text->fonts);
    free(text);
}

uint32_t ui_mac_text_resolve_font(
    UiMacText *text,
    uint8_t family_kind,
    const char *family_name,
    float size_pt,
    uint16_t weight,
    bool italic
) {
    if (!text) return 0;
    CGFloat size = (size_pt > 1.0f) ? (CGFloat)size_pt : 13.0;
    CTFontRef base = NULL;

    if (family_kind == 2 && family_name && family_name[0] != '\0') {
        CFStringRef name = CFStringCreateWithCString(kCFAllocatorDefault, family_name, kCFStringEncodingUTF8);
        if (name) {
            base = CTFontCreateWithName(name, size, NULL);
            CFRelease(name);
        }
    }
    if (!base) {
        CTFontUIFontType ui_type = (family_kind == 1)
            ? kCTFontUIFontUserFixedPitch
            : kCTFontUIFontSystem;
        base = CTFontCreateUIFontForLanguage(ui_type, size, NULL);
    }
    if (!base) return 0;

    // Apply weight and italic traits when requested.
    CTFontRef styled = base;
    CFRetain(styled);
    if (weight != 400 || italic) {
        CGFloat ct_weight = css_weight_to_ct_weight(weight);
        CFNumberRef w_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberCGFloatType, &ct_weight);
        CTFontSymbolicTraits sym = 0;
        if (weight >= 600) sym |= kCTFontTraitBold;
        if (italic) sym |= kCTFontTraitItalic;
        CFNumberRef sym_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &sym);

        const void *trait_keys[] = { kCTFontWeightTrait, kCTFontSymbolicTrait };
        const void *trait_vals[] = { w_num, sym_num };
        CFDictionaryRef traits = CFDictionaryCreate(
            kCFAllocatorDefault, trait_keys, trait_vals, 2,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
        );
        const void *attr_keys[] = { kCTFontTraitsAttribute };
        const void *attr_vals[] = { traits };
        CFDictionaryRef attrs = CFDictionaryCreate(
            kCFAllocatorDefault, attr_keys, attr_vals, 1,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
        );
        CTFontDescriptorRef base_desc = CTFontCopyFontDescriptor(base);
        CTFontDescriptorRef new_desc = CTFontDescriptorCreateCopyWithAttributes(base_desc, attrs);
        CTFontRef candidate = CTFontCreateCopyWithAttributes(base, size, NULL, new_desc);
        if (candidate) {
            CFRelease(styled);
            styled = candidate;
        }
        if (new_desc) CFRelease(new_desc);
        if (base_desc) CFRelease(base_desc);
        if (attrs) CFRelease(attrs);
        if (traits) CFRelease(traits);
        if (sym_num) CFRelease(sym_num);
        if (w_num) CFRelease(w_num);
    }

    CTFontRef with_pua = attach_pua_cascade(text, styled, size);
    CFRelease(styled);
    uint32_t id = intern_ctfont(text, with_pua);
    CFRelease(with_pua);
    CFRelease(base);
    return id;
}

UiMacLineMetrics ui_mac_text_font_metrics(UiMacText *text, uint32_t font_id) {
    UiMacLineMetrics m = { 10.0f, 3.0f, 2.0f, 16.0f };
    CTFontRef font = font_for_id(text, font_id);
    if (!font) return m;
    float ascent = (float)CTFontGetAscent(font);
    float descent = (float)CTFontGetDescent(font);
    float leading = (float)CTFontGetLeading(font);
    if (leading < 0.0f) leading = 0.0f;
    float lh = ceilf(ascent + descent + leading);
    if (lh < 1.0f) lh = 1.0f;
    m.ascent = ascent;
    m.descent = descent;
    m.leading = leading;
    m.line_height = lh;
    return m;
}

static CTLineRef create_line(CTFontRef font, const uint16_t *utf16, size_t len) {
    if (!font || !utf16 || len == 0) return NULL;
    CFStringRef str = CFStringCreateWithCharactersNoCopy(
        kCFAllocatorDefault, (const UniChar *)utf16, (CFIndex)len, kCFAllocatorNull
    );
    if (!str) return NULL;
    const void *keys[] = { kCTFontAttributeName };
    const void *vals[] = { font };
    CFDictionaryRef attrs = CFDictionaryCreate(
        kCFAllocatorDefault, keys, vals, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFAttributedStringRef astr = CFAttributedStringCreate(kCFAllocatorDefault, str, attrs);
    CTLineRef line = astr ? CTLineCreateWithAttributedString(astr) : NULL;
    if (astr) CFRelease(astr);
    if (attrs) CFRelease(attrs);
    CFRelease(str);
    return line;
}

float ui_mac_text_measure(UiMacText *text, uint32_t font_id, const uint16_t *utf16, size_t len) {
    if (len == 0) return 0.0f;
    CTFontRef font = font_for_id(text, font_id);
    CTLineRef line = create_line(font, utf16, len);
    if (!line) return 0.0f;
    double width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    CFRelease(line);
    return (float)width;
}

uint32_t ui_mac_text_shape(
    UiMacText *text,
    uint32_t font_id,
    const uint16_t *utf16,
    size_t len,
    UiMacShapedGlyph *out_glyphs,
    uint32_t max_glyphs,
    float *out_width
) {
    if (out_width) *out_width = 0.0f;
    if (len == 0) return 0;
    CTFontRef font = font_for_id(text, font_id);
    CTLineRef line = create_line(font, utf16, len);
    if (!line) return 0;

    if (out_width) {
        *out_width = (float)CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    }

    CFArrayRef runs = CTLineGetGlyphRuns(line);
    CFIndex run_count = CFArrayGetCount(runs);
    uint32_t total = 0;

    for (CFIndex r = 0; r < run_count; r++) {
        CTRunRef run = (CTRunRef)CFArrayGetValueAtIndex(runs, r);
        CFIndex gcount = CTRunGetGlyphCount(run);
        if (gcount <= 0) continue;

        if (!out_glyphs || max_glyphs == 0) {
            total += (uint32_t)gcount;
            continue;
        }

        CFDictionaryRef run_attrs = CTRunGetAttributes(run);
        CTFontRef run_font = (CTFontRef)CFDictionaryGetValue(run_attrs, kCTFontAttributeName);
        if (!run_font) run_font = font;
        uint32_t run_font_id = intern_ctfont(text, run_font);
        CTFontSymbolicTraits traits = CTFontGetSymbolicTraits(run_font);
        uint16_t is_color = ((traits & kCTFontTraitColorGlyphs) != 0) ? 1 : 0;

        CGGlyph stack_glyphs[64];
        CGPoint stack_positions[64];
        CGSize stack_advances[64];
        CFIndex stack_indices[64];

        CGGlyph *glyphs = (gcount <= 64) ? stack_glyphs : (CGGlyph *)malloc(sizeof(CGGlyph) * (size_t)gcount);
        CGPoint *positions = (gcount <= 64) ? stack_positions : (CGPoint *)malloc(sizeof(CGPoint) * (size_t)gcount);
        CGSize *advances = (gcount <= 64) ? stack_advances : (CGSize *)malloc(sizeof(CGSize) * (size_t)gcount);
        CFIndex *indices = (gcount <= 64) ? stack_indices : (CFIndex *)malloc(sizeof(CFIndex) * (size_t)gcount);

        CFRange all = CFRangeMake(0, gcount);
        CTRunGetGlyphs(run, all, glyphs);
        CTRunGetPositions(run, all, positions);
        CTRunGetAdvances(run, all, advances);
        CTRunGetStringIndices(run, all, indices);

        for (CFIndex i = 0; i < gcount; i++) {
            if (total < max_glyphs) {
                out_glyphs[total].glyph_id = (uint16_t)glyphs[i];
                out_glyphs[total].is_color = is_color;
                out_glyphs[total].font_id = run_font_id;
                out_glyphs[total].x_offset = (float)positions[i].x;
                out_glyphs[total].y_offset = (float)positions[i].y;
                out_glyphs[total].x_advance = (float)advances[i].width;
                out_glyphs[total].utf16_offset = (uint32_t)(indices[i] >= 0 ? indices[i] : 0);
            }
            total++;
        }

        if (gcount > 64) {
            free(glyphs);
            free(positions);
            free(advances);
            free(indices);
        }
    }

    CFRelease(line);
    return total;
}

float ui_mac_text_caret_offset(
    UiMacText *text,
    uint32_t font_id,
    const uint16_t *utf16,
    size_t len,
    uint32_t utf16_idx
) {
    if (len == 0 || utf16_idx == 0) return 0.0f;
    CTFontRef font = font_for_id(text, font_id);
    CTLineRef line = create_line(font, utf16, len);
    if (!line) return 0.0f;
    CFIndex idx = (utf16_idx > len) ? (CFIndex)len : (CFIndex)utf16_idx;
    CGFloat offset = CTLineGetOffsetForStringIndex(line, idx, NULL);
    CFRelease(line);
    return (float)offset;
}

uint32_t ui_mac_text_hit_test(
    UiMacText *text,
    uint32_t font_id,
    const uint16_t *utf16,
    size_t len,
    float local_x
) {
    if (len == 0 || local_x <= 0.0f) return 0;
    CTFontRef font = font_for_id(text, font_id);
    CTLineRef line = create_line(font, utf16, len);
    if (!line) return 0;
    CFIndex idx = CTLineGetStringIndexForPosition(line, CGPointMake((CGFloat)local_x, 0.0));
    CFRelease(line);
    if (idx == kCFNotFound || idx < 0) return 0;
    if ((size_t)idx > len) return (uint32_t)len;
    return (uint32_t)idx;
}

bool ui_mac_text_rasterize_glyph(
    UiMacText *text,
    uint32_t font_id,
    uint16_t glyph_id,
    float scale,
    UiMacRasterizedGlyph *out_glyph
) {
    if (!out_glyph) return false;
    memset(out_glyph, 0, sizeof(*out_glyph));
    CTFontRef font = font_for_id(text, font_id);
    if (!font) return false;
    if (scale < 1.0f) scale = 1.0f;

    CGGlyph glyph = (CGGlyph)glyph_id;
    CGRect bbox = CGRectZero;
    CTFontGetBoundingRectsForGlyphs(font, kCTFontOrientationHorizontal, &glyph, &bbox, 1);

    if (bbox.size.width <= 0.001 || bbox.size.height <= 0.001) {
        return true; // Empty glyph (e.g. space)
    }

    int32_t min_x = (int32_t)floor(bbox.origin.x * scale) - 1;
    int32_t min_y = (int32_t)floor(bbox.origin.y * scale) - 1;
    int32_t max_x = (int32_t)ceil((bbox.origin.x + bbox.size.width) * scale) + 1;
    int32_t max_y = (int32_t)ceil((bbox.origin.y + bbox.size.height) * scale) + 1;
    uint32_t w = (uint32_t)(max_x - min_x);
    uint32_t h = (uint32_t)(max_y - min_y);
    if (w == 0 || h == 0 || w > 512 || h > 512) return true;

    CTFontSymbolicTraits traits = CTFontGetSymbolicTraits(font);
    bool is_color = (traits & kCTFontTraitColorGlyphs) != 0;

    size_t bpp = is_color ? 4 : 1;
    size_t stride = (size_t)w * bpp;
    uint8_t *pixels = (uint8_t *)calloc(1, stride * (size_t)h);
    if (!pixels) return false;

    CGColorSpaceRef cs = is_color ? CGColorSpaceCreateDeviceRGB() : NULL;
    CGBitmapInfo info = is_color
        ? (kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst)
        : kCGImageAlphaOnly;
    CGContextRef ctx = CGBitmapContextCreate(pixels, w, h, 8, stride, cs, info);
    if (cs) CGColorSpaceRelease(cs);
    if (!ctx) {
        free(pixels);
        return false;
    }

    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsFontSmoothing(ctx, !is_color);
    CGContextSetShouldSmoothFonts(ctx, !is_color);
    CGContextSetAllowsFontSubpixelPositioning(ctx, true);
    CGContextSetShouldSubpixelPositionFonts(ctx, true);
    if (!is_color) {
        CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    }

    // CoreGraphics origin is bottom-left in coordinate space, while CGBitmapContext
    // stores byte row 0 at the top of the bitmap — already matching Metal top-left UVs.
    CGContextScaleCTM(ctx, scale, scale);
    CGPoint origin = CGPointMake(-(CGFloat)min_x / scale, -(CGFloat)min_y / scale);
    CTFontDrawGlyphs(font, &glyph, &origin, 1, ctx);
    CGContextRelease(ctx);

    out_glyph->width = w;
    out_glyph->height = h;
    out_glyph->bearing_x = min_x;
    out_glyph->bearing_y = max_y; // pixels above baseline
    out_glyph->is_color = is_color ? 1 : 0;
    out_glyph->pixels = pixels;
    return true;
}
