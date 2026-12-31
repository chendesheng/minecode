#ifndef UI_MACOS_BRIDGE_H
#define UI_MACOS_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct UiMacApp UiMacApp;
typedef struct UiMacWindow UiMacWindow;
typedef struct UiMacMetal UiMacMetal;
typedef struct UiMacText UiMacText;
typedef struct UiMacFdSource UiMacFdSource;

// Modifier bitmask shared between AppKit and Zig.
enum {
    UI_MAC_MOD_SHIFT = 1 << 0,
    UI_MAC_MOD_CTRL  = 1 << 1,
    UI_MAC_MOD_ALT   = 1 << 2,
    UI_MAC_MOD_META  = 1 << 3,
};

// Mouse event kinds matching ui.MouseKind.
enum {
    UI_MAC_MOUSE_DOWN   = 0,
    UI_MAC_MOUSE_MOVE   = 1,
    UI_MAC_MOUSE_UP     = 2,
    UI_MAC_MOUSE_WHEEL  = 3,
    UI_MAC_MOUSE_CANCEL = 4,
};

// Mouse buttons matching ui.MouseButton.
enum {
    UI_MAC_BTN_NONE   = 0,
    UI_MAC_BTN_LEFT   = 1,
    UI_MAC_BTN_MIDDLE = 2,
    UI_MAC_BTN_RIGHT  = 3,
};

// Draw batch kinds for Metal command submission.
enum {
    UI_MAC_BATCH_QUADS  = 0,
    UI_MAC_BATCH_GLYPHS = 1,
    UI_MAC_BATCH_IMAGE  = 2,
};

// Quad decoration modes in shaders.metal.
enum {
    UI_MAC_QUAD_SOLID    = 0,
    UI_MAC_QUAD_DIAGONAL = 1,
    UI_MAC_QUAD_CURLY    = 2,
    UI_MAC_QUAD_DOTTED   = 3,
    UI_MAC_QUAD_DASHED   = 4,
};

typedef struct UiMacCallbacks {
    void *context;
    void (*on_resize)(void *ctx, float width_pt, float height_pt, float scale);
    void (*on_close)(void *ctx);
    void (*on_focus)(void *ctx, bool focused);
    void (*on_redraw)(void *ctx);
    void (*on_wake)(void *ctx);
    bool (*on_key)(
        void *ctx,
        bool is_up,
        uint16_t keycode,
        uint8_t mods,
        bool repeat,
        bool is_composing,
        const uint8_t *utf8,
        size_t utf8_len
    );
    void (*on_mouse)(
        void *ctx,
        uint8_t kind,
        uint8_t button,
        float x_pt,
        float y_pt,
        uint8_t mods,
        uint32_t click_count,
        float delta_x,
        float delta_y,
        bool is_pixel_wheel
    );
    void (*on_ime_marked)(
        void *ctx,
        const uint8_t *utf8,
        size_t utf8_len,
        uint32_t sel_start_u16,
        uint32_t sel_len_u16
    );
    void (*on_ime_insert)(void *ctx, const uint8_t *utf8, size_t utf8_len);
    void (*on_ime_unmark)(void *ctx);
    void (*on_menu_command)(void *ctx, uint32_t command_id);
} UiMacCallbacks;

// --- App & Clipboard ---
UiMacApp *ui_mac_app_create(UiMacCallbacks callbacks);
void ui_mac_app_destroy(UiMacApp *app);
void ui_mac_app_install_default_menu(UiMacApp *app, const char *app_name_utf8);
void ui_mac_app_run(UiMacApp *app);
void ui_mac_app_stop(UiMacApp *app);
void ui_mac_app_wake(UiMacApp *app);
void ui_mac_app_wake_after(UiMacApp *app, uint64_t delay_ms);
void ui_mac_app_cancel_wake_timer(UiMacApp *app);
uint8_t *ui_mac_clipboard_read(size_t *out_len);
bool ui_mac_clipboard_write(const uint8_t *utf8, size_t len);
bool ui_mac_open_url(const uint8_t *utf8, size_t len);
void ui_mac_free(void *ptr);

// --- Main-Queue FD Readiness (GCD dispatch_source) ---
UiMacFdSource *ui_mac_fd_watch(
    int fd,
    bool read_ev,
    bool write_ev,
    void *ctx,
    void (*on_ready)(void *ctx, int16_t revents)
);
void ui_mac_fd_update(UiMacFdSource *src, bool read_ev, bool write_ev);
void ui_mac_fd_unwatch(UiMacFdSource *src);

// --- Window ---
UiMacWindow *ui_mac_window_create(
    UiMacApp *app,
    const char *title_utf8,
    float width_pt,
    float height_pt,
    float min_width_pt,
    float min_height_pt,
    bool resizable
);
void ui_mac_window_destroy(UiMacWindow *win);
void ui_mac_window_set_title(UiMacWindow *win, const char *title_utf8);
void ui_mac_window_get_metrics(UiMacWindow *win, float *out_w, float *out_h, float *out_scale);
void ui_mac_window_request_redraw(UiMacWindow *win);
void ui_mac_window_set_cursor(UiMacWindow *win, uint8_t pointer_id);
void ui_mac_window_set_ime_enabled(UiMacWindow *win, bool enabled);
void ui_mac_window_set_ime_cursor_rect(UiMacWindow *win, float x, float y, float w, float h);
void ui_mac_window_cancel_ime(UiMacWindow *win);
void *ui_mac_window_metal_layer(UiMacWindow *win);

// --- Metal Renderer ---
typedef struct UiMacQuadInstance {
    float rect[4];          // x, y, w, h in logical points
    float fill_color[4];    // r, g, b, a (0..1)
    float border_color[4];  // r, g, b, a (0..1)
    float border_widths[4]; // top, right, bottom, left
    float corner_radii[4];  // tl, tr, br, bl
    uint32_t mode;          // UI_MAC_QUAD_*
    float opacity;
    float _pad[2];
} UiMacQuadInstance;

typedef struct UiMacGlyphInstance {
    float rect[4];          // x, y, w, h in logical points
    float uv_rect[4];       // u0, v0, u1, v1 (normalized 0..1)
    float color[4];         // r, g, b, a (0..1)
    uint32_t is_color;      // 0 = alpha8 mask, 1 = bgra8 color emoji
    float _pad[3];
} UiMacGlyphInstance;

typedef struct UiMacImageInstance {
    float rect[4];          // x, y, w, h in logical points
    float uv_rect[4];       // u0, v0, u1, v1
    float corner_radii[4];  // tl, tr, br, bl
    float opacity;
    float _pad[3];
} UiMacImageInstance;

typedef struct UiMacDrawBatch {
    uint32_t kind;          // UI_MAC_BATCH_*
    uint32_t offset;        // start index in quads/glyphs/images array
    uint32_t count;         // instance count
    uint32_t image_id;      // only for UI_MAC_BATCH_IMAGE
    uint32_t scissor_x;     // in physical pixels
    uint32_t scissor_y;
    uint32_t scissor_w;
    uint32_t scissor_h;
} UiMacDrawBatch;

UiMacMetal *ui_mac_metal_create(
    void *metal_layer,
    const char *shader_source,
    size_t shader_len,
    uint32_t alpha_atlas_size,
    uint32_t color_atlas_size
);
void ui_mac_metal_destroy(UiMacMetal *metal);
void ui_mac_metal_resize(UiMacMetal *metal, uint32_t width_px, uint32_t height_px, float scale);
void ui_mac_metal_upload_atlas(
    UiMacMetal *metal,
    bool is_color,
    uint32_t x,
    uint32_t y,
    uint32_t w,
    uint32_t h,
    const uint8_t *pixels
);
void ui_mac_metal_clear_atlas(UiMacMetal *metal);
bool ui_mac_metal_upload_image(
    UiMacMetal *metal,
    uint32_t image_id,
    uint32_t width,
    uint32_t height,
    const uint8_t *rgba
);
bool ui_mac_metal_upload_image_png(
    UiMacMetal *metal,
    uint32_t image_id,
    const uint8_t *png_bytes,
    size_t png_len
);
bool ui_mac_metal_update_image_png_region(
    UiMacMetal *metal,
    uint32_t image_id,
    uint32_t x,
    uint32_t y,
    const uint8_t *png_bytes,
    size_t png_len
);
void ui_mac_metal_release_image(UiMacMetal *metal, uint32_t image_id);
bool ui_mac_metal_submit(
    UiMacMetal *metal,
    float viewport_w,
    float viewport_h,
    float scale,
    float clear_r,
    float clear_g,
    float clear_b,
    float clear_a,
    const UiMacQuadInstance *quads,
    size_t quad_count,
    const UiMacGlyphInstance *glyphs,
    size_t glyph_count,
    const UiMacImageInstance *images,
    size_t image_count,
    const UiMacDrawBatch *batches,
    size_t batch_count
);

// --- CoreText ---
typedef struct UiMacLineMetrics {
    float ascent;
    float descent;
    float leading;
    float line_height;
} UiMacLineMetrics;

typedef struct UiMacShapedGlyph {
    uint16_t glyph_id;
    uint16_t is_color;
    uint32_t font_id;
    float x_offset;
    float y_offset;
    float x_advance;
    uint32_t utf16_offset;
} UiMacShapedGlyph;

typedef struct UiMacRasterizedGlyph {
    uint32_t width;
    uint32_t height;
    int32_t bearing_x;
    int32_t bearing_y;
    uint8_t is_color;
    uint8_t *pixels;
} UiMacRasterizedGlyph;

UiMacText *ui_mac_text_create(void);
void ui_mac_text_destroy(UiMacText *text);
uint32_t ui_mac_text_resolve_font(
    UiMacText *text,
    uint8_t family_kind, // 0 = system_ui, 1 = monospace, 2 = custom name
    const char *family_name,
    float size_pt,
    uint16_t weight,
    bool italic
);
UiMacLineMetrics ui_mac_text_font_metrics(UiMacText *text, uint32_t font_id);
float ui_mac_text_measure(UiMacText *text, uint32_t font_id, const uint16_t *utf16, size_t len);
uint32_t ui_mac_text_shape(
    UiMacText *text,
    uint32_t font_id,
    const uint16_t *utf16,
    size_t len,
    UiMacShapedGlyph *out_glyphs,
    uint32_t max_glyphs,
    float *out_width
);
float ui_mac_text_caret_offset(
    UiMacText *text,
    uint32_t font_id,
    const uint16_t *utf16,
    size_t len,
    uint32_t utf16_idx
);
uint32_t ui_mac_text_hit_test(
    UiMacText *text,
    uint32_t font_id,
    const uint16_t *utf16,
    size_t len,
    float local_x
);
bool ui_mac_text_rasterize_glyph(
    UiMacText *text,
    uint32_t font_id,
    uint16_t glyph_id,
    float scale,
    UiMacRasterizedGlyph *out_glyph
);

#ifdef __cplusplus
}
#endif

#endif
