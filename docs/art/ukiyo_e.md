# ukiyo_e: art direction

Principles for the `ukiyo_e` texture pack and for what the game draws around it. They are goals: [Where the game stands](#where-the-game-stands) says what is there already.

## The main principle

**Treat the terrain as the tattoo's background and the things players care about as its subject.** Traditional Japanese tattooing (irezumi) already does this, with quiet black-and-grey wind, waves and rock behind a few bold, colourful figures. It also keeps distant terrain readable.

## Style

- **Reserve colour for meaning.** Keep terrain to ink black, two or three grey washes, a warm paper or skin tone, and muted biome tints. Save vermilion, gold and strong indigo for ores, machines, items and hazards.
- **Let patterns flow across blocks.** Irezumi wraps the body as one composition, so a complete motif on every cube looks like wallpaper. Sample patterns in world space, so a wave or cloud spans 8–32 blocks. This is probably the biggest chance to look unlike Minecraft.
- **Give each material a different pattern shape.** They should be distinguishable without colour (see the table below).
- **Use stepped ink gradients.** Bokashi, the black-to-skin fade, can be the lighting model: quantize light and ambient occlusion into 3–4 tones, with slightly grainy transitions.
- **Leave empty space.** Aim for roughly 60% quiet surface, 30% shading and 10% dense linework. Top faces should be the calmest, since an orbital camera sees them most.
- **Vary line weight.** Thick lines for silhouettes, medium for material boundaries, thin for interior detail. Don't outline every cube, or it becomes a noisy grid.

| Material | Motif |
| --- | --- |
| Water | Finger waves, foam curls |
| Stone | Jagged, heavily shaded crags |
| Sand | Sparse, long wind bars |
| Grass | Mostly empty, with scattered petals or leaves |
| Ore | Peony, scale or flame shapes in colour |

It's worth studying motif meanings and seasonal pairings. Keep sacred figures off blocks that players walk on or smash.

## Blueprints as the tattoo process

| State | Drawn as |
| --- | --- |
| Blueprint | Purple stencil lines |
| Under construction | Black outlines |
| Built but unpowered | Grey shading |
| Running | Full colour floods in |

The state of a factory then reads at a glance, even zoomed out. Keep stencil purple exclusive to blueprints.

## Distance

- **Near:** full linework and shading.
- **Mid:** drop thin lines, keeping large motifs and material boundaries.
- **Far:** flat tones, silhouettes and large gradients only.
- **Horizon:** fade towards the paper colour, with stylized cloud bands that also hide chunk loading and LOD transitions.

Thin, high-contrast lines shimmer when they shrink below a pixel. Fade them into the material's average tone rather than simply removing them, or terrain visibly brightens with distance.

## Keeping it fast

- **Store ink, not colour.** Use a two-channel texture (line distance field and shading) plus a small palette per material. It compresses well as BC5, and biome variants are nearly free.
- **Derive UVs from world position and face normal,** so patterns continue across greedy-meshed quads. Wrap coordinates per chunk to avoid precision problems.
- **Antialias lines with screen-space derivatives** (`fwidth`), and use the same value to drive the distance fade.
- **Draw major outlines in one post-process pass** from depth, normal and material ID. The cost depends on resolution, not block count. Fade it with distance, or far terrain turns solid black.
- **Watch the ambient occlusion.** Per-vertex AO is cheap, but differing values limit greedy merging. Drop it on far LODs.

## Where to start

Prototype the world-space patterns and the distance fade before drawing much art, because they determine how every texture must be authored.

Build one test scene with stone, grass, water, one ore and one machine. Check it at near, mid and far zoom in three ways:

1. **In greyscale:** can you still tell the materials apart?
2. **Shrunk to about 200 px wide:** do the ore and machine stand out first?
3. **While orbiting:** does anything shimmer?

## Where the game stands

As of December 2026:

- **World shape:** flat, made of chunks, so world-space patterns need no mapping onto a sphere.
- **Patterns:** most tiles already run on across blocks and chunks, but repeat every 4 blocks. `span` in `pack.zon` goes up to 8; 8–32 needs new work.
- **Light:** 4 flat bands, with stepped ambient occlusion. The transitions aren't grainy.
- **Colour:** grass is green and water a strong blue, against "reserve colour for meaning".
- **Outlines:** a post-process pass (`assets/shaders/ink.frag`) draws bold silhouettes and faint lines where faces meet. They fade out by `ink_fade` blocks and darken with the daylight, so they don't glow at night. **Ink outlines** on the Graphics screen turns them off. The pass reads only depth: lines between materials on a flat surface need a material ID image.
- **Far terrain:** already flat colours. Fog fades to the sky, not to paper, and no cloud bands hide the loading.
- **Lines in the tiles:** mipmaps average them in linear light, so they should keep their mean brightness with distance. Whether they shimmer isn't checked yet.
- **Biome materials:** sandstone in long wind-cut layers, ice as empty plates with a few fracture lines, mud flat with sparse still puddles, and dry grass mostly empty with long wind strokes, all in muted tints and spanning 4 blocks.
- **Meshes:** chunks draw one quad per face, so the advice on greedy merging applies only if that changes.
- **Blueprints:** drawn as see-through blocks, not purple lines. Furnaces are the nearest thing to machines, and there is no power.
