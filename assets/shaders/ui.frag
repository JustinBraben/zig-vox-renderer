#version 450

// Menu shapes and text, antialiased from distances: rounded rectangles (optionally
// bordered), their soft shadows, and glyphs from the signed-distance font atlas.
// Colors are sRGB and blended as such; the swapchain is UNORM.

// the font: 0.5 on a glyph's outline, larger inside
layout(set = 0, binding = 0) uniform sampler2D font;
// 0.5 over the `padding` texels that tools/gen_font.zig bakes around the outline
const float distance_per_texel = 0.5 / 8.0;

// rect and shadow: pixels from the shape's center; glyph: atlas uv
layout(location = 0) in vec2 v_local;
// rect: half size xy, corner radius, border width; shadow: half size, radius, blur
layout(location = 1) flat in vec4 v_shape;
layout(location = 2) in vec4 v_color;
layout(location = 3) flat in vec4 v_border;
// 0: rect, 1: glyph, 2: shadow (see ui_batch.zig's Mode)
layout(location = 4) flat in uint v_mode;

layout(location = 0) out vec4 out_color;

// distance from `p` to a box of half size `half_size` with corners rounded by `r`;
// negative inside
float roundBox(vec2 p, vec2 half_size, float r) {
    vec2 q = abs(p) - half_size + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

void main() {
    if (v_mode == 1u) {
        float d = texture(font, v_local).r;
        // a pixel-wide edge whatever size the text is drawn at. From the size of a pixel
        // in the atlas, not fwidth(d): that is 0 where both sides of a stem a pixel wide
        // meet, which would make the stem vanish
        float texels = length(dFdx(v_local) * vec2(textureSize(font, 0)));
        float w = max(texels * distance_per_texel * 0.7, 1e-4);
        float a = smoothstep(0.5 - w, 0.5 + w, d);
        out_color = vec4(v_color.rgb, v_color.a * a);
        return;
    }

    float r = min(v_shape.z, min(v_shape.x, v_shape.y));
    float d = roundBox(v_local, v_shape.xy, r);
    if (v_mode == 2u) {
        float blur = max(v_shape.w, 1.0);
        float a = 1.0 - smoothstep(-blur, blur, d);
        out_color = vec4(v_color.rgb, v_color.a * a * a);
        return;
    }

    float coverage = clamp(0.5 - d, 0.0, 1.0);
    vec4 c = v_color;
    if (v_shape.w > 0.0) {
        float inner = clamp(0.5 - (d + v_shape.w), 0.0, 1.0);
        // the border is drawn over the fill, so a translucent border still shows on it
        c = mix(vec4(mix(v_color.rgb, v_border.rgb, v_border.a), max(v_color.a, v_border.a)), v_color, inner);
    }
    if (c.a * coverage < 0.002) discard;
    out_color = vec4(c.rgb, c.a * coverage);
}
