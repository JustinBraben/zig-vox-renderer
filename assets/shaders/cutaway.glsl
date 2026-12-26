// What the third-person camera sees through, shared by voxel.frag and sky.frag: the same
// test as src/camera/Cutaway.zig. The including shader declares `scene` first.

const float cut_keep_near = 0.6;
const float cut_block_radius = 0.87;

// the inside of rock that is cut open (linear): darker than an unlit cave
const vec3 rock_inside = vec3(0.0009, 0.0008, 0.001);

// Whether the block that `rel` (from the camera) is in is cut away; `inward` points from
// the face there a little into the block.
bool cutAway(vec3 rel, vec3 inward) {
    float slope = scene.cut_axis.w;
    if (slope <= 0.0) return false;
    // from the corner of the camera's block, so that whole numbers are blocks
    vec3 cell = floor(rel + scene.cut_from.xyz + inward);
    if (cell.y < scene.cut_floor.x) return false;
    vec3 d = cell + 0.5 - scene.cut_from.xyz;
    float along = dot(d, scene.cut_axis.xyz);
    if (along > scene.cut_from.w - cut_keep_near) return false;
    float aside = length(d - scene.cut_axis.xyz * along);
    return aside < max(along, 0.0) * slope + cut_block_radius;
}

// Whether rock is in front of what is at `rel`: the camera is inside it, and this isn't
// seen through the hole.
bool behindRock(vec3 rel) {
    if (scene.cut_axis.w <= 0.0 || scene.cut_floor.y <= 0.0) return false;
    float along = dot(rel, scene.cut_axis.xyz);
    float aside = length(rel - scene.cut_axis.xyz * along);
    // the hole's edge is made of blocks, so it is a little wider here and there
    return aside > max(along, 0.0) * (scene.cut_axis.w + 1.3 / max(scene.cut_from.w, 1.0)) + 0.5;
}

// Whether the player is deep in a cave, so that only rock and caves are to be seen
// through the hole.
bool deepInside() {
    return scene.cut_axis.w > 0.0 && scene.cut_floor.z > 0.0;
}

// Whether the camera sees into rock with nothing behind it along `dir`, rather than the
// sky: beside the hole when it is buried, and down through the hole.
bool intoRock(vec3 dir) {
    float slope = scene.cut_axis.w;
    if (slope <= 0.0) return false;
    float along = dot(dir, scene.cut_axis.xyz);
    bool in_hole = along > 0.0 && length(dir - scene.cut_axis.xyz * along) < along * slope;
    if (!in_hole) return scene.cut_floor.y > 0.0;
    return dir.y < 0.0 || deepInside();
}
