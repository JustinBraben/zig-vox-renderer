// Procedural sky, shared by sky.frag and the fog in voxel.frag. The including shader
// declares `scene` first. Colors are linear.

float skyHash(vec3 p) {
    p = fract(p * 0.3183099 + 0.1);
    p *= 17.0;
    return fract(p.x * p.y * p.z * (p.x + p.y + p.z));
}

// The sky seen along the unit vector `dir`. `details` adds the sun disc and the stars,
// which the fog leaves out.
vec3 skyColor(vec3 dir, bool details) {
    vec3 sun = normalize(scene.sun_dir.xyz);
    // sky_color scaled by the brightness of the sky (scene.light.w)
    vec3 base = scene.fog_color.rgb;
    vec3 zenith = base * vec3(0.55, 0.72, 1.0);
    // hazy and paler towards the horizon
    float luma = dot(base, vec3(0.2126, 0.7152, 0.0722));
    vec3 horizon = mix(base, vec3(luma), 0.35) * 1.25;

    // sunrise and sunset: warm the horizon around the sun while it's low
    float low = 1.0 - smoothstep(0.0, 0.3, abs(sun.y + 0.03));
    vec2 flat_dir = dir.xz;
    vec2 flat_sun = sun.xz;
    float facing = 0.0;
    if (dot(flat_dir, flat_dir) > 1e-6 && dot(flat_sun, flat_sun) > 1e-6) {
        facing = dot(normalize(flat_dir), normalize(flat_sun)) * 0.5 + 0.5;
    }
    float band = 1.0 - smoothstep(0.0, 0.35, abs(dir.y));
    float warm = low * band * (0.25 + 0.75 * facing * facing * facing);
    horizon = mix(horizon, vec3(1.0, 0.42, 0.14) * max(scene.light.w, 0.25) * 1.2, warm * 0.75);

    vec3 color = mix(horizon, zenith, pow(clamp(dir.y, 0.0, 1.0), 0.5));
    // below the horizon: a little darker, with no ground in it
    color *= mix(1.0, 0.7, smoothstep(0.0, -0.4, dir.y));

    // glow around the sun, and its disc
    float d = max(dot(dir, sun), 0.0);
    vec3 sun_light = scene.sun_color.rgb;
    color += sun_light * (pow(d, 48.0) * 0.35 + pow(d, 6.0) * 0.08);
    if (details) {
        color += sun_light * smoothstep(0.9993, 0.9997, d) * 6.0;
        // stars fade in at night, and out towards the horizon
        float night = 1.0 - smoothstep(0.06, 0.3, scene.light.w);
        if (night > 0.0 && dir.y > 0.0) {
            vec3 cell = floor(dir * 400.0);
            float h = skyHash(cell);
            float star = step(0.9975, h) * (0.4 + 0.6 * skyHash(cell + 7.0));
            color += vec3(star * night * smoothstep(0.0, 0.25, dir.y));
        }
    }
    return color;
}
