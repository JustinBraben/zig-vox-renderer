#version 450

// Ink outlines from the depth buffer, for cel-shaded texture packs (InkPipeline.zig).
// Reverse-Z with an infinite far plane: depth = near / distance, 0 for the sky. That
// depth changes linearly across a flat face on screen, so a neighbor that is farther
// than the face's line through this pixel predicts is behind a silhouette, and a kink
// in that line is where two faces meet.

layout(set = 0, binding = 0) uniform sampler2D depth_tex;

layout(push_constant) uniform Push {
    vec4 color;  // rgb: line color (sRGB), a: crease threshold
    vec4 params; // x: line width in pixels, y: depth jump threshold, z: near, w: fade distance
    vec4 crease; // x: strength of the lines where faces meet
} pc;

layout(location = 0) in vec2 v_uv;

layout(location = 0) out vec4 out_color;

float depthAt(vec2 offset) {
    return texture(depth_tex, v_uv + offset).r;
}

void main() {
    vec2 texel = 1.0 / vec2(textureSize(depth_tex, 0));
    float width = pc.params.x;
    float jump_threshold = pc.params.y;
    float dc = depthAt(vec2(0.0));
    // the sky has no lines of its own: the shapes in front of it draw them
    if (dc <= 0.0) discard;

    vec2 dx = vec2(width * texel.x, 0.0);
    vec2 dy = vec2(0.0, width * texel.y);
    float d[4] = float[](depthAt(dx), depthAt(-dx), depthAt(dy), depthAt(-dy));

    float ink = 0.0;
    for (int i = 0; i < 4; i++) {
        // what the neighbor's depth would be on this face, from the one opposite it
        float predicted = 2.0 * dc - d[i ^ 1];
        // how much farther it is than that, as a share of its distance; the line falls
        // on this, the nearer side
        float farther = predicted / max(d[i], 1e-9) - 1.0;
        ink = max(ink, smoothstep(jump_threshold, 2.0 * jump_threshold, farther));
    }
    // creases: the depth's slope changes between the two sides
    float kink = max(abs(d[0] + d[1] - 2.0 * dc), abs(d[2] + d[3] - 2.0 * dc)) / dc;
    ink = max(ink, pc.crease.x * smoothstep(pc.color.a, 2.0 * pc.color.a, kink));

    // far away, lines would crowd: they fade with distance
    float distance = pc.params.z / dc;
    ink *= 1.0 - smoothstep(0.55 * pc.params.w, pc.params.w, distance);
    if (ink <= 0.002) discard;
    out_color = vec4(pc.color.rgb, ink);
}
