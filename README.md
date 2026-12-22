# zig-vox-renderer

Voxel renderer written in Zig, using Vulkan 1.3 (dynamic rendering), SDL3 and dvui for the debug UI. The title and pause menus are drawn by the game's own shaders, with a signed-distance font.

# Build the Project

You will need Zig 0.17.1 and `glslc` (from the Vulkan SDK) on your `PATH` to compile the shaders.

On macOS you also need a Vulkan loader and **MoltenVK 1.3 or newer** (older versions only report Vulkan 1.2
and will be rejected with `NoSuitableDevice`). `brew install vulkan-loader molten-vk` is the easiest way to get
a current one; the LunarG Vulkan SDK works too if it is recent enough (1.4.309 still bundles MoltenVK 1.2.11,
which is too old). SDL3 cannot find the loader by name on recent macOS, so the app looks for it at the usual
absolute paths, preferring Homebrew's; set `SDL_VULKAN_LIBRARY=/path/to/libvulkan.1.dylib` to pick a different one.

```
zig build run
```

The game starts on a title screen over the world you played last. Pick one of your saved worlds (most recently played first), or make a new one: type a seed or roll a random one, and choose survival or creative.

## Controls

| Key | Action |
| --- | --- |
| W A S D | Move |
| Space | Jump; swim up in water; fly up |
| Ctrl | Fly down |
| Shift | Sprint |
| Left mouse | Break a block (hold in survival) or hit a shade |
| Right mouse | Place a block, eat the food in hand, or open a crafting table, chest or furnace |
| Middle mouse | Pick the targeted block (creative) |
| Mouse wheel / 1-9 | Choose a hotbar slot |
| Q | Throw the selected item |
| E | Open the inventory (E or Esc closes it) |
| G | Switch between survival and creative |
| F | Toggle flying (creative) |
| P | Toggle peaceful (no shades) |
| F5 | First person, third person from behind, from in front |
| / | Open the command line (see Commands) |
| Esc | Open the pause menu |

In the inventory and other screens:

| Mouse | Action |
| --- | --- |
| Left click | Pick up or put down a stack |
| Right click | Pick up half a stack, or put down one |
| Shift-click | Move a stack between the hotbar and the backpack (or into an open chest or furnace, and back); put armor on or take it off; craft as many as fit |

The pause menu has: back to the game, Peaceful, the difficulty (each click moves on to the next), Controls, Graphics, the settings and debug windows (the mouse stays free for them; click the world to play again, or Esc for the menu), save and quit to the title screen, and quit. The game is paused while the menu is open, and when the window loses focus.

### Graphics

**Graphics**, on the title screen and in the pause menu, holds the settings a player would change: render scale, VSync, field of view, render distance, distant terrain and its reach, fast leaves, fog, ambient occlusion, the sky gradient and ink outlines. Changes show at once and are saved in `saves/graphics.zon` when the screen is left (and on exit). The rest of the rendering settings (lighting colours, the sun, budgets, culling) are developer tools, in the debug window.

**Render distance** is limited by memory: every chunk column in range keeps its meshes on the GPU (about half a megabyte each) and its blocks in system memory, so the cost grows with the square of the distance. The line under the slider says about how far this machine fits, from the GPU memory it may use, the system memory and what the terrain around you really takes. You can ask for more: the note turns orange, the game draws as far as fits, nearest first, and distant terrain (when it's on) covers the rest. The setting itself isn't changed. The debug window's Stats show the distance drawn and the memory behind it, and `--bench=limit` (see Benchmark) also checks the frame rate.

**Render scale** draws the world at a fraction of the window's resolution (50–100%) and upscales it, while the HUD, the menus and the debug windows stay sharp. It lowers the GPU's work roughly with the pixel count, for GPUs that struggle at full size. At 100% nothing extra is drawn or copied.

## Game modes

New worlds start in **survival**: blocks take time to break and drop an item to pick up, placing uses blocks from the hotbar, falls of more than 3 blocks hurt, and health comes back slowly while you're well fed. Dying returns you to the spawn point with your hotbar. **Creative** breaks blocks at once, never runs out of them, and lets you fly; the Player section of the debug UI can put any block in the selected slot. Worlds saved before game modes existed load in creative.

## Hunger and food

In survival the apples next to the hearts empty slowly as you play: a little standing still, more walking, much more sprinting, breaking blocks and healing. Walking and sprinting cost by the time spent at them, not the distance, so changing the movement speeds doesn't change how fast you get hungry. Health only comes back with at least 8 apples, at 3 or fewer you can't sprint, and an empty bar hurts down to half a heart. Right-click with food in hand to eat it. Leaves sometimes drop an apple (4 hunger) when broken; eight gold ingots around an apple make a golden apple, which fills 10 hunger and heals 4 hearts at once.

The difficulty, set in the pause menu (or the Player section of the debug window) and saved with the world, changes survival:

- **Easy:** you never get hungry, so health always comes back.
- **Medium:** as described above. Worlds saved before difficulty existed open on Medium.
- **Hard:** hunger drains twice as fast, and shades hit half again as hard (5 instead of 3).

Peaceful is separate, so Easy and Peaceful together make the gentlest survival.

## Shades

In survival, shades come out wherever it is dark: in caves, and everywhere at night. They wander until you come within about 20 blocks, then walk after you (a little slower than you walk) and hit for a heart and a half, knocking you back. Hit them back with left click: a hand takes 16 hits, an axe a few, a sword fewest (wood and gold 4 damage, stone 5, iron 6, crystal 7). Swords and other tools wear one use per hit. A shade drops up to two coal. Daylight under the open sky burns them away, light from lamps keeps them from spawning, and they vanish once you are far away. In creative they leave you alone. **Peaceful** (P, or the checkbox in the pause menu) keeps survival as it is but without shades: turning it on clears away any around and no more spawn until you turn it off. It lasts until you quit and isn't saved with the world. Shades aren't saved.

## Armor

Iron and gold ingots make a helmet (five, as a cap), chestplate (eight, with a gap at the top middle), leggings (seven, as an arch) and boots (four, as two columns). Put armor on in the four slots at the left of the inventory screen, by shift-clicking it, or by right-clicking with it in hand. Each armor point (shown above the hearts) takes 4% off the damage from a shade's hit, never below half a heart: a full iron set has 15 points, a gold one 11. Every hit wears each worn piece by one use; gold lasts half as long as iron. Falls and hunger go straight through armor.

## Crafting and tools

The inventory holds 36 slots: the hotbar and a 27-slot backpack, opened with E. The inventory screen has a 2×2 crafting grid; a crafting table (four planks) gives a 3×3 one when right-clicked. In creative the inventory screen shows every item instead, and clicking one takes a stack.

- log → 4 planks; two planks stacked → 4 sticks; 2×2 planks → crafting table
- pickaxe (three of the material over two sticks), axe, shovel and sword (two of the material over a stick) in wood (planks), stone (cobblestone), iron (ingots), gold (ingots) and crystal
- coal over a stick → 4 lamps
- eight cobblestone around an empty middle → furnace; eight planks the same way → chest

A chest holds 27 stacks. A furnace smelts what's in its top slot, burning the fuel below it, one item every 5 seconds: iron and gold ore into ingots, sand into glass, cobblestone into stone, logs into coal. Coal burns for 8 items, logs and planks for 1.5, a stick for half of one. Furnaces keep going while you're away, and breaking a chest or furnace drops everything in it.

The right tool breaks blocks faster: a pickaxe for stone and ores, an axe for wood, a shovel for dirt, sand and gravel. Stone and ores need a pickaxe, or they take much longer and drop nothing: coal needs a wooden one, iron a stone one, gold and crystal an iron one. Coal ore drops coal, crystal ore drops crystal. Tools wear out, one use per block broken. Gold tools are the fastest but wear out sooner than wooden ones, and dig like stone ones; crystal tools are almost as fast, dig everything and last four times as long as iron.

## Biomes

Large regions of the world have their own climate, and with it their own land:

- **Plains:** rolling grassland with oak forests, spruces on higher ground, tall grass and patches of flowers. Everywhere no other biome claims.
- **Tropical coast:** in hot, humid places by the sea. Broad white beaches backed by groves of leaning palms, shallow lagoons and tidal pools over sand with sandbars and islets, and lush grass inland. Palm logs make planks like other logs.
- **Mountains:** ranges that rise out of any of the others, with cliffs, a treeline, scree and snow.

Biomes fade into each other, so their borders never form cliffs. The Stats section of the debug window shows the biome you're in. To find one, use `/locate biome` (see Commands), or pick it under Travel to in the debug window's Stats and press Go to be taken there.

## Commands

Press `/` to open the command line, type a command, and press Enter (Esc closes it; Up and Down bring back earlier commands). The answer shows above the hotbar for a few seconds. Commands work in creative mode only, except `/help`.

- `/locate biome <name>`: where the nearest dry land well inside a biome is, and how far, up to 10,000 blocks away. Names are typed with underscores (`tropical_coast`), and any start of one will do (`/locate biome trop`).
- `/tp <x> <z>`: teleport to the surface there. `/tp <x> <y> <z>`: teleport to exactly that spot. `~` means where you are, and `~10` ten blocks on from it.
- `/help`: the commands and the biome names.

In a multiplayer game, commands are run by the host, the way a server runs them, and the answer comes back to whoever typed them.

## Plants

Tufts of tall grass and flowers (yellow buttercups, red poppies and blue bluebells) grow on grass: a flower here and there, and patches of mostly one kind. They're walked through and break at once. Grass leaves nothing behind; a flower drops itself, and can be planted again on grass or dirt. Breaking the block under a plant breaks the plant too, and a block placed against one takes its place.

## Caves

The world goes down to y = -64, where an unbreakable bedrock floor ends it; below y = 0 the stone turns into darker, harder deepstone. Branching tunnels wind up and down through it and join up into large cave networks, with big caverns mostly in the deepstone. In scattered patches of dry land tunnels lead down from the surface; caves never open into the sea. Ore veins run through the rock and show up on cave walls: coal from just below sea level up to the surface, iron in the middle depths, gold in the deepstone, and rare glowing crystal only near the bottom. In survival, mining an ore with a good enough pickaxe drops it (see Crafting and tools). Caves are dark: bring lamps. The default vertical range (Min chunk y in the debug UI) is -2, which loads everything down to the bedrock.

## Saves

Edits, the player, the contents of chests and furnaces and the items lying on the ground (`entities.dat`) are saved in a `saves/` folder next to the executable (`zig-out/bin/saves`), one `world-<seed>` folder per seed: when a world is picked, every 30 seconds, when chunks unload, when switching seeds, when quitting to the title screen and on exit. The title screen lists the folders with a saved player. Delete a world's folder to start it over. Chunks you edited keep their saved blocks when cave generation changes, so a cave can end abruptly at the edge of one in older worlds.

## Multiplayer (LAN)

One player hosts and others join, over UDP with [client_server](https://github.com/JustinBraben/client_server):

- **Host:** in your world, press Esc and pick **Open to LAN**. The pause menu then shows the port (7777) and how many players are in. Quitting to the title stops the game for everyone.
- **Join:** on the title screen pick **Join a game**, type a name and the host's IP address (with `:port` if it isn't 7777), and press **Join**. The host's edited chunks load first, then you're in. **Disconnect** in the pause menu leaves. Nothing of a joined world is saved on your side.
- **From the command line:** `zig build run -- --host` opens the world played last (or a new creative one) to LAN, and `zig build run -- --join=127.0.0.1 --name=alex` joins it, handy for trying it with two windows on one machine.

Everyone builds in the same world and sees each other; the host's world is the one that counts and is saved. Each player moves themselves and sends where they are 20 times a second; others are drawn smoothly a moment in the past. The time of day follows the host's. Inventories, health, hunger, shades, dropped items and chests are still each player's own.

Windows asks whether to let the game through the firewall the first time a world is opened to LAN; allow it on private networks so others can join.

## Skins

Players wear Minecraft-format skins: 64×64 PNGs (or old 64×32 ones), like those on [Planet Minecraft](https://www.planetminecraft.com/skins/). The outer layer (hat, jacket, sleeves, trousers) gets depth: every opaque pixel of it is a small cube standing off the body, closed round the edges, like the "3D Skin Layers" mod.

- **Get one:** `zig build skin -- https://www.planetminecraft.com/skin/neku-sakuraba-3926760/` follows the page's Download link and saves `assets/skins/neku-sakuraba.png`. Planet Minecraft often turns scripts away (403); then press Download on the page and run `zig build skin -- ~/Downloads/<file>.png neku-sakuraba`. A direct PNG URL works too.
- **Wear it:** pick it in the **Skin** row of the pause menu (or the Join screen). The choice is remembered in `saves/skin.txt`.
- **See it:** press F5 for third person, or open the inventory (E): your figure stands beside the crafting grid (beside the panel in creative) and looks at the mouse.
- **In multiplayer:** your skin's PNG is sent to everyone in the game, so they see it without having the file.
- **Arms:** slim (3-pixel "Alex") arms are told from the pixels; end the file name in `-slim` or `-classic` to choose.

`assets/skins/` is in `.gitignore`: skins are other people's work, so they stay on your machine. `zig build` copies them to `zig-out/bin/assets/skins`; with `zig build game -Dhot` running, a skin saved there is picked up live.

## Texture packs

The block art comes in packs, each a folder in `assets/textures/packs/`: `blocks.png`, the atlas (tiles in `Tile` order, 16 per row, any power-of-two tile size), and an optional `pack.zon` saying how the world is shaded with it. Pick one in the **Textures** row of the pause menu. It switches at once and is remembered in `saves/texture_pack.txt`; a pack that doesn't load falls back to `classic`.

- **classic:** the original 16×16 pixel art, smooth light.
- **ukiyo_e:** woodblock print and tattoo motifs drawn as curves with tapering brush lines (seigaiha waves, rounded boulders, wind-swept grass, kumo clouds, wood grain flowing around knots). Most block tiles are 128×128 and span 4×4 blocks, so the patterns run on across block edges.
- **irezumi, neo_trad, flat_toon:** 32×32 cel-shaded styles in the manner of a Japanese tattoo: flat fills, black ink lines, colours that pop (seigaiha waves, boulders, bark plates, paper lanterns, cut gems).

`pack.zon` fields, all optional:

| Field | Default | What it does |
| --- | --- | --- |
| `light_bands` | `0` | Sun and lamp light in that many flat steps (cel shading); 0 is smooth |
| `ink_edges` | `false` | Ink lines over the world where the depth jumps (silhouettes) or bends (where faces meet) |
| `ink_color` | `.{ 0, 0, 0 }` | Line colour, sRGB |
| `ink_width` | `1.5` | Line width in pixels |
| `ink_depth` | `0.06` | How big a depth jump, as a share of the distance, gets a line |
| `span` | `1` | Blocks one repeat of a spanning tile covers, each way: 1, 2, 4 or 8 |
| `spanning` | all `0` | Which tiles span: eight 32-bit words, bit `t % 32` of word `t / 32` for the tile in layer `t` |

The ink lines can be turned off with **Ink outlines** on the Graphics screen. The packs in git are drawn by `tools/gen_textures.zig` (`gen_textures/classic.zig`, `gen_textures/ink.zig` and, for ukiyo_e, `gen_textures/flow.zig`); `zig build textures` regenerates them all. A hand-made pack is just a new folder: `zig build` installs it.

## Entities (ECS)

Shades and dropped items live in a small entity component system, `src/ecs.zig`, modeled on EnTT. An entity is a 32-bit handle (20-bit index, 12-bit version), so a handle to a destroyed entity stays invalid after its index is reused. Each component type is kept in its own sparse set, packed for fast iteration. Unlike EnTT, the component types are fixed when the registry type is made, so storages are found at compile time, and asking for a type that isn't registered is a compile error:

```zig
pub const Registry = ecs.Registry(.{ Body, Shade, Item });

const e = try registry.create();
_ = try registry.emplace(Item, e, .{ ... });

var it = registry.view(.{ Body, Shade });
while (it.next()) |e| {
    const body = it.get(Body, e);
    // ...
}
```

Views walk from the back of the smallest storage among their components, so the current entity can be destroyed or lose components mid-walk. Zero-sized structs work as tags. The game's registry and its component list are in `src/game/entities.zig`; `Game` owns it and passes it to the systems in `Mobs.zig` and `Items.zig`. The player, chests and furnaces aren't entities.

## Hot reloading

The game can swap in new code while it runs, keeping the world, the player and everything else as they are. The easiest way to work is with two terminals: one runs the game, the other rebuilds it every time you save a file in your editor.

In the first terminal, start the game with `-Dhot`:

```
zig build run -Dhot
```

In a second terminal, start a watcher that rebuilds only the game library:

```
zig build game -Dhot --watch
```

Leave both running. Each time you save a source file, shader or texture that the `game` step uses (from VS Code or any other editor), the watcher rebuilds just what changed and the running game reloads it as soon as the build is done. Compiling the game library takes a while (around 30 seconds in Debug), so wait for `game code reloaded` in the game's terminal before looking for the change; shader and texture changes come through much faster. Each reload uses one of the 16 a run allows (see below), so with VS Code's auto save turned on, a restart comes sooner. A compile error shows up in the watcher's terminal while the game keeps running its old code; fix it and save again. Press Ctrl+C in the watcher's terminal to stop it. If saving several files at once starts more than one rebuild, raise the wait before a rebuild with `--debounce <ms>` (it is 50 ms by default). Without `--watch`, `zig build game -Dhot` rebuilds once and exits, if you'd rather rebuild by hand.

Watch the `game` step, not a plain `zig build -Dhot --watch`: see the note about `AccessDenied` below.

The running game picks up the new build within a moment and logs `game code reloaded`. The `game` step also recompiles any shader that changed, and the game rebuilds its pipelines from the new shaders and logs `shaders reloaded`. Shaders that didn't change aren't compiled again, and the pipelines are left alone. After editing only shaders, `zig build shaders` is enough: the running game notices the new files within a moment. A shader that doesn't compile fails the build, and the game keeps running its old shaders. Textures work the same way: the `game` step also installs any texture that changed, and `zig build textures` regenerates the texture packs and installs them. The game uploads the pack it wears again and logs `textures reloaded`. An image that doesn't load keeps its old texture. Use the `game` step, not a plain `zig build -Dhot`: on Windows the running exe can't be overwritten, so a full build fails with `AccessDenied` as soon as anything in the host changed.

`-Dhot` builds a small host exe (`zig_vox_renderer_hot`) that loads the game as a library (`vox_game.dll`) next to it, with SDL3 as a DLL too. Plain `zig build` and `zig build run` are unchanged and build the usual single exe. Hot reloading uses the [rl](https://github.com/JustinBraben/rl) library, which is only fetched for `-Dhot` builds. It has only been tried on Windows so far.

### Things to try

Each of these shows right away, without restarting:

- **The title screen camera:** change `title_turn_speed` near the end of `src/App.zig` from `2` to `30`, and the title screen spins faster.
- **The reload message:** edit the `log.info("game code reloaded", ...)` line in `App.reloaded` in `src/App.zig`; the next reload prints your text.
- **Movement:** `walk_speed`, `sprint_speed`, `jump_speed` and `gravity` at the top of `src/Player.zig`.
- **Shades:** `chase_speed`, `chase_distance`, `attack_damage` and `knockback` at the top of `src/game/Mobs.zig` (in survival, at night or in a cave).
- **Underwater fog:** `underwater_fog_color` and `underwater_fog_end` in `src/App.zig`.
- **The HUD and menus:** layout and drawing code in `src/ui/hud.zig`, `src/ui/menu.zig`, `src/ui/debug_ui.zig`. The menus' widgets and colors are in `src/ui/widgets.zig`, and their shapes and text are antialiased in `assets/shaders/ui.frag`.
- **Shaders:** in `assets/shaders/voxel.frag`, multiply the final `out_color` by a tint, or change `ao_curve` in `voxel.vert` to make corners darker, then save (with the watcher running) or run `zig build shaders`.
- **Textures:** change a block's colors in `tools/gen_textures/classic.zig`, or a palette or line weight in `tools/gen_textures/ink.zig`, then run `zig build textures`. Regenerating the packs isn't part of the `game` step, so the watcher doesn't do it; run `zig build textures --watch` in a third terminal to have it regenerate on save too. Hand-edited images in `assets/textures/packs` are picked up by the `game` watcher.
- **Terrain and caves:** `src/world/Terrain.zig`, the biomes in `src/world/biomes/` and `src/world/worms.zig`. Chunks that are already loaded keep their old terrain; walk somewhere new, or press Regenerate in the debug UI, to see the change.

### What needs a restart

Close the game, then `zig build run -Dhot` again, for:

- **A change to the game's data layout:** adding, removing or retyping a field of a struct the game keeps (`App`, `Game`, `World`, `Player`, `Settings`, ...), or adding an enum member. The game detects this, logs `the new build changes App's memory layout; restart the game to use it`, and keeps running the old code.
- **Initial values:** a field's default value or anything set in `App.init` only takes effect on a fresh start, since the running game already has its values. Change them live in the debug UI instead, or restart.
- **The host:** `src/hot_reload/host.zig` and `src/hot_reload/api.zig` belong to the exe, not the library.
- **More than 16 reloads:** each replaced build stays loaded (the running game may still point into it), so after 16 the game asks for a restart.

### How it works

`src/App.zig` holds the whole game in one struct with `init`, `iterate` (one frame) and `deinit`. `src/main.zig` runs it directly. With `-Dhot`, the files in `src/hot_reload/` take over from `main.zig`: `guest.zig` exports the game from the library and `host.zig` keeps its memory, so only the code changes on a reload. Around a reload the world's and the distant terrain's worker threads stop and restart on the new code (`App.beforeReload` / `App.reloaded`), and the game's `Io` is restarted by the new build. `src/hot_reload/layout.zig` fingerprints the layout of the game's data, so a build that can't take over the running game's data is refused.

## Benchmark

Run `zig build run -- --bench[=render_distance]` to measure world loading and frame times. The benchmark neither loads nor saves the world, and ignores `graphics.zon`. It runs with VSync off, to show how much headroom there is; add `--vsync` to measure as the game plays by default, and `--render-scale=0.7` (for example) to try a render scale.

While loading it also prints how long a player would wait: until the columns around the camera are ready (what the loading screen waits for), and until the distant terrain has nothing left to build.

`--bench=fly[,render_distance]` also flies fast (60 blocks/s, weaving) for 10 s after that, and reports the stutters that loading new terrain on the way causes: the average, 99th percentile and worst frame times, and for the slowest frames where their time went (world update, light, meshing, distant terrain, GPU). Without a render distance it uses the game's own. Build with `-Doptimize=ReleaseFast` for numbers worth comparing.

`--bench=limit` finds how far this machine can reasonably draw. It raises the render distance from 4 in steps of 4, turns the camera once around at each, and prints the loading time, the mesh memory and the frame and GPU times. It stops when a distance doesn't fit in memory, when frames miss the target, or at the slider's end, then recommends a distance and lists the farthest that held 60, 120 and 250 FPS. A distance holds a frame rate when 19 frames of 20 are fast enough, standing still; loading new terrain while moving costs more. The target is 120 FPS on a machine in the high loading tier and 60 on others, Macs included; `--target-fps=250` (for example) sets it.

`--mesh-budget=<MiB>` (64 or more) caps the memory for meshes, in the game or any of these benchmarks, to see what a smaller GPU would do.

The benchmarks live in `src/benchmarks/` (`Bench.zig` is `--bench`); add new ones there, under `src/benchmarks.zig`.

### CPU benchmark and CI

`zig build bench-cpu -Doptimize=ReleaseFast [-- --runs=N --json=path]` measures the world's loading work without a window or a GPU (`src/benchmarks/cpu.zig`): the real `World` and `Lod` load fixed scenarios (render distance 4 on one thread, render distance 8 and a 600-block flight on two workers, the distant terrain) into a headless `MeshArena`, and the median and range of each measurement are printed. It also prints the mesh and chunk memory at render distances 4, 8 and 12, which the figures in `src/world/ViewLimit.zig` come from. `zig build test-bench` runs its tests.

CI runs it on every push and pull request (the `CPU benchmark` job). On a pull request it also builds the base branch and runs both on the same runner, alternating, and `tools/bench_compare.py` puts a table in the job's summary. A measurement more than 15% slower whose runs don't overlap the base's gets a warning, but the job never fails on it: shared runners are noisy, the measurements with workers most of all (±25% between runs even on a quiet machine), while the single-thread ones stay within a few percent. Pushes to main keep their results as an artifact.

What CI can't tell: GPU and frame times. Runners have no GPU, so the `Game benchmark smoke test` job only checks that `--bench=4` still starts, loads and draws with software Vulkan (lavapipe) under Xvfb; its times mean nothing. `--load-tier=low|mid|high` fixes the loading tier there, and anywhere numbers from different machines should be compared. Frame times, fly stutters and VSync still need a real machine: `--bench=fly --vsync` before and after a change.

Distant terrain tiles are sampled and meshed on worker threads of their own (two to four, by tier, below); the main thread only picks the tiles and uploads finished ones, so flying fast doesn't stall a frame on them. They're built nearest first, so detail sharpens around the player before far away.

How much loading a frame may do adapts to the machine (`src/world/LoadSpeed.zig`, "Load terrain as fast as this machine allows" on the Graphics screen). The GPU (from Vulkan: discrete or not, its memory, Apple/MoltenVK) and the core count pick a tier, logged at startup. A Mac gets the low tier, the budgets that keep flying smooth there. The budgets then grow while loading costs the main thread under 3 ms a frame and shrink when it costs more. After entering a world, a teleport or a respawn, a loading screen holds the player until the columns around them are ready (at most 10 s), with much larger budgets meanwhile. With the setting off, the debug window's sliders set the budgets.

On macOS with VSync off, the GPU times include waiting for the display to take the frame (about 12 ms on a Retina screen), whatever is drawn; they only show the GPU's real work with `--vsync`, or in a small window. On an M3 Pro the game holds 120 fps at full Retina resolution with VSync on.

Shaders and textures are loaded at startup from an `assets/` folder next to the executable. `zig build` installs it to `zig-out/bin/assets` (shaders in `shaders/`, compiled from the GLSL sources in `assets/shaders`, a copy of `assets/textures` in `textures/` with the texture packs, the menus' baked font in `fonts/`), so keep that folder with the executable when moving it.

The texture packs in `assets/textures/packs` are generated procedurally by `tools/gen_textures.zig`; run `zig build textures` to regenerate them after changing the generator (this also installs the textures).

The menus' font is baked from `assets/fonts/Vera.ttf` (Bitstream Vera, licence in `assets/fonts/Vera-COPYRIGHT.TXT`) by `tools/gen_font.zig` on every `zig build`, into a signed-distance atlas (`fonts/ui.font`). To use another font, replace the TTF and point `addUiFont` in `build.zig` at it.

The sound effects for placing blocks, picking items up, hitting, getting hurt and eating are synthesized at startup by `src/synth.zig`; only the block-breaking sound is a file.

## Adding a biome

Each biome is one file in `src/world/biomes/`, listed once in `src/world/biome.zig`:

1. Copy the closest existing biome (`plains.zig` for a base biome, `mountains.zig` for one that rises out of others) to a new file.
2. Give it a `name`, and fresh noise salts: take the next free block of a thousand (plains uses 0..2 and 1000..1003, tropical 2000..2006), list every salt its hooks use in `salts`, and give it a `dither_salt`. The build fails if two biomes share a salt.
3. Choose its `climate`: ranges of temperature, humidity and continentalness (low by the sea), each in [0, 1) and mostly between 0.25 and 0.75. It fades out over `climate_blend` outside them.
4. Fill in the hooks: `height`, `top` (surface block) and `subsurface` (the layers under it), `tree_cover`, `tree_kind` and `tree_ground`, `plant` and `lod_canopy` (what distant terrain shows over dense trees). Beaches, cliffs and caves are shared by all biomes and come for free.
5. Add it to `base` (or `relief`) in `src/world/biome.zig`.

`zig build test` then checks the new biome: that it shows up within reach of the origin, and that its chunks match the per-block function (`Terrain.block`). For a new tree kind, add it to `Terrain.Tree.Kind`, its shape to `treeBlock`, and its trunk height to `treeInCell`; no tree may reach further than `tree_reach` from its trunk.

A biome that needs new blocks adds them as other blocks are added:

- Append them to `BlockId` in `src/world/block.zig`, just before `_`, so saved block ids don't change, and to `ItemId` in `src/game/item.zig` at the same place.
- Fill in their `layer`, `breakSeconds`, `toolKind`, `faceTiles` and `color` in `block.zig`.
- Add their tiles to `Tile`, draw them in `texel` in `tools/gen_textures/classic.zig` and in `paint` in `tools/gen_textures/ink.zig` (a tile it doesn't draw shows magenta), and run `zig build textures`.
- Add any drops (`dropOf`), recipes (`src/game/crafting.zig`) or smelting and fuel (`src/game/smelting.zig`).

Old worlds generate the new biome only in chunks they haven't saved yet, so there may be a seam where the two meet.

## TODO

Done items stay for three commits after the one that finished them, then come off the list.

| Done | Item | Finished in |
| --- | --- | --- |
| [ ] | Save shades with the world | |
| [ ] | Try hot reloading on Linux | |
| [ ] | LAN multiplayer: host and join, shared blocks, see each other | |
| [ ] | Multiplayer: share shades, dropped items, chests and furnaces | |
| [ ] | Multiplayer: the host moves everyone, with prediction on the clients | |
| [ ] | Multiplayer: a dedicated server without a window | |
| [ ] | More biomes: desert, tundra, swamp, ... (see Adding a biome) | |
| [ ] | Chat between players on the command line | |
| [ ] | Texture packs: pick a cel-shaded default, and tune the ink lines in game | |
| [ ] | ukiyo_e: draw the per-block tiles (furnace, chest, table, lamp, icons) with curves too | |
| [ ] | Pack each mesh quad (32 bytes) into less memory, for a longer render distance on every machine | |
| [x] | ~~Render distance that fits the machine: a mesh buffer that grows, no holes when it is full, and `--bench=limit`~~ | |
| [x] | ~~Render scale: draw the world at less than full resolution, the UI kept sharp~~ | |
| [x] | ~~Graphics screen in the menus, saved in `graphics.zon`~~ | |
| [x] | ~~CPU benchmark (`zig build bench-cpu`) in CI, compared against the base branch; game benchmark smoke test~~ | |
| [x] | ~~Loading speed from the hardware and what loading costs; a loading screen until nearby terrain is in~~ | 858e363 |
