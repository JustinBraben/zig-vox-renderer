#version 450

// Overlay triangles built on the CPU (src/gfx/sprites.zig): camera-relative world
// positions, or window pixels (y down) for the HUD and the inventory's figure, with z
// the depth (reverse-Z: larger is nearer) for the figure.

layout(location = 0) in vec3 in_pos;
layout(location = 1) in vec2 in_uv;
layout(location = 2) in uint in_layer;
layout(location = 3) in vec4 in_color;

// the voxel pipeline's scene (voxel.vert)
layout(set = 0, binding = 0) uniform Scene {
    mat4 view_proj;
    vec4 sun_dir;
    vec4 sun_color;
    vec4 sky_color;
    vec4 ground_color;
    vec4 fog_color;
    vec4 params;
    vec4 light;
    vec4 toon;   // y: blocks a spanning tile covers
    uvec4 spanning[2]; // bit per texture layer: whether that tile spans toon.y blocks
} scene;

bool spans(uint layer) {
    return layer < 256u && scene.toon.y > 1.0 &&
        ((scene.spanning[layer >> 7u][(layer >> 5u) & 3u] >> (layer & 31u)) & 1u) != 0u;
}

layout(push_constant) uniform Push {
    vec4 params; // xy: 2 / window size in pixels, z: 1 = positions are pixels
} pc;

layout(location = 0) out vec2 v_uv;
layout(location = 1) flat out uint v_layer;
layout(location = 2) out vec4 v_color;

void main() {
    if (pc.params.z > 0.5) {
        gl_Position = vec4(in_pos.xy * pc.params.xy - 1.0, in_pos.z, 1.0);
    } else {
        gl_Position = scene.view_proj * vec4(in_pos, 1.0);
    }
    // a block's face shows one block's share of a spanning tile, as in the world
    v_uv = spans(in_layer) ? in_uv / scene.toon.y : in_uv;
    v_layer = in_layer;
    v_color = in_color;
}
