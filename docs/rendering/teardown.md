# How Teardown renders voxels, and what we could borrow

Notes for inspiration, on rendering only: destruction and physics are left out. How Teardown works comes from its developer's blog and two frame captures ([sources](#sources)). What it means for this game is our own judgement.

## The short version

Teardown never turns its voxels into triangles. Each object is a small 3D texture. The GPU draws the object's box, and the fragment shader steps a ray through the texture until it hits a voxel. A second, much coarser copy of the whole world, one bit per voxel, is what light rays are traced through.

That suits thousands of moving objects made of tiny voxels. Our world is the opposite: one huge static grid of large blocks, seen from far away. So its **lighting** has more to offer us than its way of drawing objects.

## How it works

### Storing voxels

- **One dense 3D texture per object**, one byte per voxel. The byte picks one of 256 palette entries, which hold the color and material; 0 is empty. [\[2\]](#sources) [\[3\]](#sources)
- **Two smaller mip levels** of each texture, at half and a quarter of the size, let rays skip empty space. [\[3\]](#sources)
- **It isn't a sparse octree.** Empty space takes as much memory as solid, which the developer names as a drawback: large shapes have to be split up. [\[4\]](#sources)

### Drawing objects

1. Skip objects outside the view. [\[2\]](#sources)
2. Sort the rest front to back. [\[2\]](#sources) [\[3\]](#sources)
3. Draw the back faces of each object's box, so it still shows with the camera inside it. [\[2\]](#sources)
4. In the fragment shader, step the ray from voxel to voxel, moving up a mip level where there is nothing. [\[2\]](#sources) [\[3\]](#sources)
5. Write color, normal, material, motion and depth to a G-buffer. Lighting comes later, once per pixel. [\[2\]](#sources) [\[3\]](#sources)

The shader sets the depth itself, so the GPU can't reject hidden pixels before running it. Teardown makes up for that by copying the depth so far about 8 times per frame, and having the shader stop early when it starts behind that. [\[3\]](#sources)

### Lighting: the shadow volume

- **One 3D texture covers the whole level, at one bit per voxel.** Each byte holds 2×2×2 voxels, and a byte of 0 means all eight can be skipped. [\[1\]](#sources)
- **Small for what it covers:** the developer's 2018 example, 100 × 100 × 25 m of 5 cm voxels, takes 292 MB with its mip levels instead of 2 GB. [\[1\]](#sources) One captured level took 262 MB. [\[3\]](#sources)
- **The CPU keeps it up to date**, uploading only the parts that changed. [\[1\]](#sources) [\[3\]](#sources)
- **Sun, lamps, ambient occlusion, reflections and fog all trace through it**, with only one or two rays per pixel for most of them. The noise is then blurred and blended with earlier frames. [\[2\]](#sources) [\[3\]](#sources)
- **Speed:** about 9 ms on a GTX 1080 at 1080p for ambient occlusion, about ten lights, fog and reflections, with denoising (2018, before the game came out). [\[1\]](#sources)
- **Weak spots:** it knows nothing about materials, light can leak through, and sharp shadows show the grid. Jittering the rays hides most of that. [\[1\]](#sources)

### The developer's next engine

The renderer described in 2024 traces rays with the GPU's ray tracing hardware, has no shadow volume, and stores shapes sparsely: 8×8×8 chunks, with a 3D bitmap of which exist. [\[4\]](#sources) That is close to the 8³ bricks in our `zig build bench-storage`.

## What it means for this game

### Already here in some form

| Teardown | Here |
| --- | --- |
| A byte per voxel, looked up in a palette | `BlockId` is a byte, and `mesher.materials` holds each block's colors and textures |
| Skips objects out of view | `cull.comp` does, and also skips chunks hidden behind the last frame's depth |
| Edits stay local | An edit meshes only the chunks it touches again |
| Mip levels skip empty space | A chunk of a single block type is stored as one value |

### Worth trying

1. **A one-bit volume for sun shadows.** The sun currently lights every face turned towards it, as far as the block's sky light allows; nothing casts a real shadow. One bit per block takes 4 KiB per chunk, so at most 40 KiB for each column of 10 chunks, next to about 180 KiB of meshes. That is 11 MiB at render distance 8, or 165 MiB at 32. One ray per pixel towards the sun, for nearby terrain only, would be a good first test. The result can be stepped into a few tones, which suits [ukiyo_e](../art/ukiyo_e.md).
2. **Ambient occlusion and lamp shadows from the same volume**, if sun shadows work out. Ours is baked into the mesh and reaches one block.
3. **Drawing chunks front to back.** `World.draw` goes through a hash map, so chunks are drawn in no particular order and hidden pixels may be shaded for nothing. Sorting costs CPU time, so measure both.
4. **Ray-marched boxes for small detailed things**, such as machines or items made of tiny voxels. This is what Teardown's object drawing is made for.

### Probably not for us

- **Ray-marching the terrain instead of meshing it.** At render distance 32 the meshes take the GPU 0.6 ms on an RTX 3080. The shader would also lose early depth rejection, and we would have to redo plants, see-through leaves, water and ink lines.
- **Dense 3D textures for the whole world.** Teardown's levels are small and have edges. Ours go on forever and are mostly air or solid rock.

### What it doesn't solve

None of this raises the render distance. In our December 2026 measurements, the limit there was CPU time spent going through every chunk each frame: 10.5 ms per frame at distance 64, of which the GPU took 3.6 ms. That needs a list of the chunks with work left, not another renderer.

## Often said about Teardown, but wrong or unconfirmed

- **"It uses a sparse voxel octree."** No: dense 3D textures with mip levels. The confusion is understandable, since the shadow volume packs eight voxels per byte in octree order.
- **"It needs an RTX card."** No: the capture shows OpenGL 3.3, which can't use ray tracing hardware. [\[2\]](#sources) The rays are ordinary shader code.
- **"It path traces everything."** No: what the camera sees is drawn as boxes, and rays are used within them and for lighting.
- **"Its new engine uses BC4 compression."** We found no source for this. The developer's post doesn't mention it.

## Sources

1. Dennis Gustafsson (Teardown's developer), [From screen space to voxel space](https://blog.voxagon.se/2018/10/17/from-screen-space-to-voxel-space.html), 2018. It describes "a game with voxel graphics" without naming Teardown.
2. Juan Diego Montoya, [Teardown breakdown](https://juandiegomontoya.github.io/teardown_breakdown.html), 2022: a captured frame, step by step.
3. Steven Wittens, [Teardown Frame Teardown](https://acko.net/blog/teardown-frame-teardown/), 2023: another capture, with more on the lighting.
4. Dennis Gustafsson, [Year summary](https://blog.voxagon.se/2024/12/29/year-summary.html), 2024: Teardown's limits, and the next engine.
