#version 450

// One packed quad per visible face (mesher.Quad, see src/world/mesher.zig): this vertex
// is corner gl_VertexIndex % 4 of quad gl_VertexIndex / 4 in the mesh arena.
//   words[0]: x:6 y:6 z:6 face:3 rotate:1 back:1 solid:1 block:8
//   words[1]: per corner 8 bits: sky light:4 (high) block light:4
//   words[2]: per corner ao:2; size u:6 v:6; flat:1 thin:1
layout(std430, set = 0, binding = 3) readonly buffer Quads {
    uint words[];
} quads;
// per block and face: RGB8 sRGB in the low 24 bits, texture layer in the top 8
// (255 = flat color); mesher.materials
layout(std430, set = 0, binding = 4) readonly buffer Materials {
    uint materials[256 * 6];
};
// per chunk draw (the draw's firstInstance picks it, see VoxelPipeline.queue)
// xyz: mesh origin relative to the camera, w: size of a mesh unit in blocks
layout(location = 0) in vec4 in_origin;

layout(set = 0, binding = 0) uniform Scene {
    mat4 view_proj;
    vec4 sun_dir;
    vec4 sun_color;
    vec4 sky_color;
    vec4 ground_color;
    vec4 fog_color;
    vec4 params; // x: fog start, y: fog end, z: ao strength, w: 1 = fog towards the sky gradient
    vec4 light;  // rgb: block light color, w: sky brightness (daylight)
    vec4 toon;   // y: blocks a spanning tile covers
    uvec4 spanning[2]; // bit per texture layer: whether that tile spans toon.y blocks
    vec4 cut_axis;  // see cutaway.glsl and src/camera/Cutaway.zig
    vec4 cut_from;
    vec4 cut_floor;
    uvec4 filled[2]; // bit per block: whether it is solid through and through
} scene;

bool spans(uint layer) {
    return layer < 256u && scene.toon.y > 1.0 &&
        ((scene.spanning[layer >> 7u][(layer >> 5u) & 3u] >> (layer & 31u)) & 1u) != 0u;
}


layout(location = 0) out vec3 v_rel_pos;
layout(location = 1) out vec3 v_normal;
layout(location = 2) out vec3 v_color;
layout(location = 3) out float v_ao;
layout(location = 4) out vec2 v_uv;
layout(location = 5) flat out uint v_layer;
layout(location = 6) out vec2 v_light; // sky and block light, 0..1
// bit 0: fast leaves, 1: `filled`, 2: water, 3: a plant, 4: distant terrain
layout(location = 7) flat out uint v_kind;

// faces 6 and 7 are a plant's two diagonal quads, lit like a top face
const vec3 normals[8] = vec3[](
    vec3(1, 0, 0), vec3(-1, 0, 0),
    vec3(0, 1, 0), vec3(0, -1, 0),
    vec3(0, 0, 1), vec3(0, 0, -1),
    vec3(0, 1, 0), vec3(0, 1, 0)
);

// texture axes per face, as rows of (x, y, z) weights: u points right and v down when
// looking at the face from outside
const vec3 face_u[8] = vec3[](
    vec3(0, 0, -1), vec3(0, 0, 1),
    vec3(1, 0, 0), vec3(1, 0, 0),
    vec3(1, 0, 0), vec3(-1, 0, 0),
    vec3(1, 0, 0), vec3(0, 0, 1)
);
const vec3 face_v[8] = vec3[](
    vec3(0, -1, 0), vec3(0, -1, 0),
    vec3(0, 0, 1), vec3(0, 0, -1),
    vec3(0, -1, 0), vec3(0, -1, 0),
    vec3(0, -1, 0), vec3(0, -1, 0)
);

// per face and corner (in mesher.corner_uv order): where a 1x1 quad's corner is from
// its block, and per face the axes a larger quad grows along; mesher.corner_offsets and
// mesher.quad_axes, which a test keeps this word for word the same as
const uvec3 corner_offsets[32] = uvec3[](
    uvec3(1, 0, 0), uvec3(1, 1, 0), uvec3(1, 1, 1), uvec3(1, 0, 1),
    uvec3(0, 0, 0), uvec3(0, 0, 1), uvec3(0, 1, 1), uvec3(0, 1, 0),
    uvec3(0, 1, 0), uvec3(0, 1, 1), uvec3(1, 1, 1), uvec3(1, 1, 0),
    uvec3(0, 0, 0), uvec3(1, 0, 0), uvec3(1, 0, 1), uvec3(0, 0, 1),
    uvec3(0, 0, 1), uvec3(1, 0, 1), uvec3(1, 1, 1), uvec3(0, 1, 1),
    uvec3(0, 0, 0), uvec3(0, 1, 0), uvec3(1, 1, 0), uvec3(1, 0, 0),
    uvec3(0, 0, 0), uvec3(1, 0, 1), uvec3(1, 1, 1), uvec3(0, 1, 0),
    uvec3(1, 0, 0), uvec3(0, 0, 1), uvec3(0, 1, 1), uvec3(1, 1, 0)
);
const uvec3 quad_axes[16] = uvec3[](
    uvec3(0, 1, 0), uvec3(0, 0, 1),
    uvec3(0, 0, 1), uvec3(0, 1, 0),
    uvec3(0, 0, 1), uvec3(1, 0, 0),
    uvec3(1, 0, 0), uvec3(0, 0, 1),
    uvec3(1, 0, 0), uvec3(0, 1, 0),
    uvec3(0, 1, 0), uvec3(1, 0, 0),
    uvec3(0, 0, 0), uvec3(0, 0, 0),
    uvec3(0, 0, 0), uvec3(0, 0, 0)
);

// block.BlockId.water
const uint water = 12u;

// how wide a thin quad's block is (block.stalk_width)
const float stalk_width = 0.375;

// light reaching a corner by number of open neighbors (0 = enclosed)
const float ao_curve[4] = float[](0.35, 0.55, 0.78, 1.0);

void main() {
    uint q = uint(gl_VertexIndex) >> 2u;
    uint i = uint(gl_VertexIndex) & 3u;
    uint w0 = quads.words[q * 3u];
    uint w1 = quads.words[q * 3u + 1u];
    uint w2 = quads.words[q * 3u + 2u];

    uint face = (w0 >> 18) & 7u;
    // the corner this vertex is: backwards for a plant's back side, or from the second
    // corner on, which flips the quad's diagonal
    uint ci = ((w0 >> 22) & 1u) != 0u ? 3u - i : (i + ((w0 >> 21) & 1u)) & 3u;
    uvec2 uv = uvec2(ci == 1u || ci == 2u, ci >= 2u);
    uvec2 size = uvec2((w2 >> 8) & 63u, (w2 >> 14) & 63u);
    // uint math wraps, so a size of 0 flattens the face, as the mesher has it
    uvec3 corner = uvec3(w0 & 63u, (w0 >> 6) & 63u, (w0 >> 12) & 63u) +
        corner_offsets[face * 4u + ci] +
        quad_axes[face * 2u] * (uv.x * (size.x - 1u)) +
        quad_axes[face * 2u + 1u] * (uv.y * (size.y - 1u));
    vec3 local = vec3(corner);
    // thin: closer to the middle of its block, sideways; the texture's middle stays on it
    if (((w2 >> 21) & 1u) != 0u) {
        vec2 middle = vec2(w0 & 63u, (w0 >> 12) & 63u) + 0.5;
        local.xz = middle + (local.xz - middle) * stalk_width;
    }

    vec3 rel = in_origin.xyz + local * in_origin.w;
    gl_Position = scene.view_proj * vec4(rel, 1.0);

    uint block = w0 >> 24;
    uint color = materials[block * 6u + (face < 6u ? face : 0u)];
    // flat: the block's color, untextured
    if (((w2 >> 20) & 1u) != 0u) color = color | 0xff000000u;

    v_rel_pos = rel;
    v_normal = normals[face];
    v_color = unpackUnorm4x8(color).rgb;
    v_ao = ao_curve[(w2 >> (ci * 2u)) & 3u];
    // block coordinates on the face; the sampler repeats, so each block shows one whole
    // tile, or a spanning tile's share of it. Meshes start on chunk boundaries, which the
    // span divides, so a spanning tile runs on from one mesh into the next.
    v_uv = vec2(dot(local, face_u[face]), dot(local, face_v[face]));
    v_layer = color >> 24;
    if (spans(v_layer)) v_uv /= scene.toon.y;
    uint light = (w1 >> (ci * 8u)) & 255u;
    v_light = vec2(light >> 4, light & 15u) / 15.0;
    uint filled = (scene.filled[block >> 7u][(block >> 5u) & 3u] >> (block & 31u)) & 1u;
    v_kind = ((w0 >> 23) & 1u) | (filled << 1u) |
        (block == water ? 4u : 0u) | (face >= 6u ? 8u : 0u) |
        (in_origin.w > 1.0 ? 16u : 0u);
}
