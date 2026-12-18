#version 450

// Menu shapes and text built on the CPU (src/gfx/ui_batch.zig), in window pixels (y down).

layout(location = 0) in vec2 in_pos;
layout(location = 1) in vec2 in_local;
layout(location = 2) in vec4 in_shape;
layout(location = 3) in vec4 in_color;
layout(location = 4) in vec4 in_border;
layout(location = 5) in uint in_mode;

layout(push_constant) uniform Push {
    vec4 params; // xy: 2 / window size in pixels
} pc;

layout(location = 0) out vec2 v_local;
layout(location = 1) flat out vec4 v_shape;
layout(location = 2) out vec4 v_color;
layout(location = 3) flat out vec4 v_border;
layout(location = 4) flat out uint v_mode;

void main() {
    gl_Position = vec4(in_pos * pc.params.xy - 1.0, 0.0, 1.0);
    v_local = in_local;
    v_shape = in_shape;
    v_color = in_color;
    v_border = in_border;
    v_mode = in_mode;
}
