#include <metal_stdlib>
using namespace metal;

struct ViewportUniforms {
    float2 viewport_size;
    float scale;
    float _pad;
};

struct QuadInstance {
    float4 rect;          // x, y, w, h (logical points)
    float4 fill_color;    // r, g, b, a
    float4 border_color;  // r, g, b, a
    float4 border_widths; // top, right, bottom, left
    float4 corner_radii;  // tl, tr, br, bl
    uint mode;            // 0=solid, 1=diagonal, 2=curly, 3=dotted, 4=dashed
    float opacity;
    float _pad0;
    float _pad1;
};

struct GlyphInstance {
    float4 rect;          // x, y, w, h (logical points)
    float4 uv_rect;       // u0, v0, u1, v1
    float4 color;         // r, g, b, a
    uint is_color;        // 0=alpha8, 1=bgra8
    float _pad0;
    float _pad1;
    float _pad2;
};

struct ImageInstance {
    float4 rect;          // x, y, w, h (logical points)
    float4 uv_rect;       // u0, v0, u1, v1
    float4 corner_radii;  // tl, tr, br, bl
    float opacity;
    float _pad0;
    float _pad1;
    float _pad2;
};

constant float2 kUnitQuad[6] = {
    float2(0.0, 0.0),
    float2(1.0, 0.0),
    float2(0.0, 1.0),
    float2(1.0, 0.0),
    float2(1.0, 1.0),
    float2(0.0, 1.0),
};

static inline float2 toNdc(float2 pos, float2 viewport) {
    float2 norm = pos / viewport;
    return float2(norm.x * 2.0 - 1.0, 1.0 - norm.y * 2.0);
}

static inline float pickRadius(float2 p, float4 radii) {
    // radii = (tl, tr, br, bl)
    float2 top_pair = float2(radii.x, radii.y);
    float2 bot_pair = float2(radii.w, radii.z);
    float2 pair = (p.y < 0.0) ? top_pair : bot_pair;
    return (p.x < 0.0) ? pair.x : pair.y;
}

static inline float sdRoundedBox(float2 p, float2 half_size, float4 radii) {
    float r = min(pickRadius(p, radii), min(half_size.x, half_size.y));
    float2 q = abs(p) - half_size + float2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

static inline float erfApprox(float x) {
    // Abramowitz & Stegun 7.1.27 (max error ~5e-4), smooth analytical Gaussian CDF.
    float s = (x < 0.0) ? -1.0 : 1.0;
    float ax = abs(x);
    float t = 1.0 + ax * (0.278393 + ax * (0.230389 + ax * (0.000972 + ax * 0.078108)));
    float t2 = t * t;
    return s * (1.0 - 1.0 / (t2 * t2));
}

// --- SDF Quad Pipeline ---

struct QuadVarying {
    float4 position [[position]];
    float2 local_pos;
    float2 size;
    float4 fill_color;
    float4 border_color;
    float4 border_widths;
    float4 corner_radii;
    uint mode;
    float opacity;
};

vertex QuadVarying quad_vertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant ViewportUniforms &u [[buffer(0)]],
    constant QuadInstance *instances [[buffer(1)]]
) {
    QuadInstance inst = instances[iid];
    float2 unit = kUnitQuad[vid];
    float2 pos = inst.rect.xy + unit * inst.rect.zw;

    QuadVarying out;
    out.position = float4(toNdc(pos, u.viewport_size), 0.0, 1.0);
    out.local_pos = unit * inst.rect.zw;
    out.size = inst.rect.zw;
    out.fill_color = inst.fill_color;
    out.border_color = inst.border_color;
    out.border_widths = inst.border_widths;
    out.corner_radii = inst.corner_radii;
    out.mode = inst.mode;
    out.opacity = inst.opacity;
    return out;
}

fragment float4 quad_fragment(QuadVarying in [[stage_in]]) {
    float2 half_size = in.size * 0.5;
    float2 p = in.local_pos - half_size;
    float aa = max(fwidth(in.local_pos.x), 0.5);

    if (in.mode == 2) {
        // Curly underline squiggle
        float amp = max(half_size.y * 0.7, 0.75);
        float wave = sin(in.local_pos.x * 1.4) * amp;
        float d = abs(p.y - wave) - 0.55;
        float cov = clamp(0.5 - d / aa, 0.0, 1.0);
        return float4(in.fill_color.rgb, in.fill_color.a * cov * in.opacity);
    }
    if (in.mode == 3) {
        // Dotted line
        float cell = fmod(in.local_pos.x, 4.0);
        if (cell > 1.8) discard_fragment();
        return float4(in.fill_color.rgb, in.fill_color.a * in.opacity);
    }
    if (in.mode == 4) {
        // Dashed line
        float cell = fmod(in.local_pos.x, 7.0);
        if (cell > 4.0) discard_fragment();
        return float4(in.fill_color.rgb, in.fill_color.a * in.opacity);
    }
    if (in.mode == 5) {
        // Analytical Gaussian-blurred rounded-rect box-shadow.
        // border_widths.xy = caster half-size (including spread)
        // border_widths.z  = Gaussian sigma (blur_radius * 0.5)
        float2 caster_half = in.border_widths.xy;
        float sigma = in.border_widths.z;
        float d = sdRoundedBox(p, caster_half, in.corner_radii);
        float cov = (sigma > 0.25)
            ? 0.5 * (1.0 - erfApprox(d / (sigma * 1.41421356)))
            : clamp(0.5 - d / aa, 0.0, 1.0);
        float alpha = in.fill_color.a * cov * in.opacity;
        if (alpha <= 0.001) discard_fragment();
        return float4(in.fill_color.rgb, alpha);
    }

    float outer_dist = sdRoundedBox(p, half_size, in.corner_radii);
    float outer_cov = clamp(0.5 - outer_dist / aa, 0.0, 1.0);
    if (outer_cov <= 0.0) discard_fragment();

    float4 col = in.fill_color;
    if (in.mode == 1) {
        // Diagonal hatch overlay
        float stripe = fmod(in.local_pos.x + in.local_pos.y, 8.0);
        if (stripe > 1.5) col.a = 0.0;
    }

    // Border evaluation (top, right, bottom, left)
    float bt = in.border_widths.x;
    float br = in.border_widths.y;
    float bb = in.border_widths.z;
    float bl = in.border_widths.w;
    bool has_border = (bt > 0.0 || br > 0.0 || bb > 0.0 || bl > 0.0) && in.border_color.a > 0.0;
    if (has_border) {
        float2 inner_min = float2(bl, bt);
        float2 inner_max = max(in.size - float2(br, bb), inner_min);
        float2 inner_half = (inner_max - inner_min) * 0.5;
        float2 inner_center = (inner_min + inner_max) * 0.5;
        float4 inner_radii = max(in.corner_radii - float4(max(bt, bl), max(bt, br), max(bb, br), max(bb, bl)), float4(0.0));
        float inner_dist = sdRoundedBox(in.local_pos - inner_center, inner_half, inner_radii);
        float border_mask = clamp(0.5 + inner_dist / aa, 0.0, 1.0);
        if (in.mode == 8) {
            // CSS `double` border: outer third solid, middle third gap, inner third solid.
            float thick = max(inner_dist - outer_dist, 0.001);
            if (thick >= 2.5) {
                float u = clamp(-outer_dist / thick, 0.0, 1.0);
                float d_gap = abs(u - 0.5) * thick - thick * 0.16;
                border_mask *= clamp(0.5 + d_gap / aa, 0.0, 1.0);
            }
        } else if (in.mode == 6 || in.mode == 7) {
            // CSS `dashed` (6) / `dotted` (7) border along nearest box side.
            float thick = max(max(bt, br), max(bb, bl));
            bool horiz = abs(p.y) * max(half_size.x, 1.0) >= abs(p.x) * max(half_size.y, 1.0);
            float s = horiz ? in.local_pos.x : in.local_pos.y;
            if (in.mode == 6) {
                float dash = max(thick * 3.0, 6.0);
                float gap = max(thick * 2.0, 4.0);
                float period = dash + gap;
                float phase = fmod(max(s, 0.0), period);
                float dash_cov = clamp((dash - phase) / aa, 0.0, 1.0) * clamp((phase + aa * 0.5) / aa, 0.0, 1.0);
                border_mask *= dash_cov;
            } else {
                float spacing = max(thick * 2.2, 4.5);
                float dot_r = max(thick * 0.5, 1.0);
                float phase = fmod(max(s, 0.0), spacing) - spacing * 0.5;
                border_mask *= clamp(0.5 - (abs(phase) - dot_r) / aa, 0.0, 1.0);
            }
        }
        // Composite border over fill inside the rounded box
        float4 bcol = in.border_color;
        float b_alpha = bcol.a * border_mask;
        float out_a = b_alpha + col.a * (1.0 - b_alpha);
        if (out_a > 0.0) {
            col.rgb = (bcol.rgb * b_alpha + col.rgb * col.a * (1.0 - b_alpha)) / out_a;
            col.a = out_a;
        }
    }

    col.a *= outer_cov * in.opacity;
    if (col.a <= 0.001) discard_fragment();
    return col;
}

// --- Glyph Pipeline ---

struct GlyphVarying {
    float4 position [[position]];
    float2 uv;
    float4 color;
    uint is_color;
};

vertex GlyphVarying glyph_vertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant ViewportUniforms &u [[buffer(0)]],
    constant GlyphInstance *instances [[buffer(1)]]
) {
    GlyphInstance inst = instances[iid];
    float2 unit = kUnitQuad[vid];
    float2 pos = inst.rect.xy + unit * inst.rect.zw;
    float2 uv = mix(inst.uv_rect.xy, inst.uv_rect.zw, unit);

    GlyphVarying out;
    out.position = float4(toNdc(pos, u.viewport_size), 0.0, 1.0);
    out.uv = uv;
    out.color = inst.color;
    out.is_color = inst.is_color;
    return out;
}

fragment float4 glyph_fragment(
    GlyphVarying in [[stage_in]],
    texture2d<float> alpha_atlas [[texture(0)]],
    texture2d<float> color_atlas [[texture(1)]]
) {
    constexpr sampler s(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
    if (in.is_color != 0) {
        float4 texel = color_atlas.sample(s, in.uv);
        // CoreGraphics color glyphs are premultiplied BGRA -> unpremultiply for standard alpha blend
        float a = texel.a;
        if (a <= 0.001) discard_fragment();
        return float4(texel.rgb / a, a * in.color.a);
    }
    float cov = alpha_atlas.sample(s, in.uv).r;
    float a = cov * in.color.a;
    if (a <= 0.001) discard_fragment();
    return float4(in.color.rgb, a);
}

// --- Image Pipeline ---

struct ImageVarying {
    float4 position [[position]];
    float2 local_pos;
    float2 size;
    float2 uv;
    float4 corner_radii;
    float opacity;
};

vertex ImageVarying image_vertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant ViewportUniforms &u [[buffer(0)]],
    constant ImageInstance *instances [[buffer(1)]]
) {
    ImageInstance inst = instances[iid];
    float2 unit = kUnitQuad[vid];
    float2 pos = inst.rect.xy + unit * inst.rect.zw;
    float2 uv = mix(inst.uv_rect.xy, inst.uv_rect.zw, unit);

    ImageVarying out;
    out.position = float4(toNdc(pos, u.viewport_size), 0.0, 1.0);
    out.local_pos = unit * inst.rect.zw;
    out.size = inst.rect.zw;
    out.uv = uv;
    out.corner_radii = inst.corner_radii;
    out.opacity = inst.opacity;
    return out;
}

fragment float4 image_fragment(
    ImageVarying in [[stage_in]],
    texture2d<float> image_tex [[texture(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float4 texel = image_tex.sample(s, in.uv);
    float2 half_size = in.size * 0.5;
    float aa = max(fwidth(in.local_pos.x), 0.5);
    float d = sdRoundedBox(in.local_pos - half_size, half_size, in.corner_radii);
    float cov = clamp(0.5 - d / aa, 0.0, 1.0);
    float a = texel.a * cov * in.opacity;
    if (a <= 0.001) discard_fragment();
    return float4(texel.rgb, a);
}
