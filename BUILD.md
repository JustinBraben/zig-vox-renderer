# Building zig-vox-renderer

How to build, work on and measure the game. For what it is and how to play it, see the [README](README.md).

- [Requirements](#requirements)
- [Getting Zig](#getting-zig)
- [Build and run](#build-and-run)
- [Assets](#assets)
- [Hot reloading](#hot-reloading)
- [Benchmark](#benchmark)
- [Recording the GIFs](#recording-the-gifs)
- [API docs](#api-docs)

## Requirements

You will need Zig 0.17.1 (see [Getting Zig](#getting-zig)) and `glslc` (from the Vulkan SDK) on your `PATH` to compile the shaders.

On macOS you also need a Vulkan loader and **MoltenVK 1.3 or newer** (older versions only report Vulkan 1.2
and will be rejected with `NoSuitableDevice`). `brew install vulkan-loader molten-vk` is the easiest way to get
a current one; the LunarG Vulkan SDK works too if it is recent enough (1.4.309 still bundles MoltenVK 1.2.11,
which is too old). SDL3 cannot find the loader by name on recent macOS, so the app looks for it at the usual
absolute paths, preferring Homebrew's; set `SDL_VULKAN_LIBRARY=/path/to/libvulkan.1.dylib` to pick a different one.

## Getting Zig

### Official download

Get the 0.17.1 archive for your platform from [ziglang.org/download](https://ziglang.org/download/), extract it and
add the extracted folder to your `PATH`. Zig's [getting started](https://ziglang.org/learn/getting-started/) page has
the `PATH` steps for each OS. In a new terminal, this should print `0.17.1`:

```
zig version
```

### With ZVM

[ZVM](https://www.zvm.app/guides/install-zvm/) is optional, and handy for switching between Zig versions. To install it:

- Windows (PowerShell): `irm https://www.zvm.app/install.ps1 | iex`
- Linux and macOS: `curl https://www.zvm.app/install.sh | bash`

Then, in a new terminal, install Zig with the matching [ZLS](https://github.com/zigtools/zls) (the Zig language server)
and make it the default:

```
zvm i 0.17.1 --zls
zvm use --global 0.17.1
```

### VS Code with ZVM

Install the [Zig Language](https://marketplace.visualstudio.com/items?itemName=ziglang.vscode-zig) extension, which this
repo recommends, and decline its offer to install Zig and ZLS. Then point it at ZVM's copies in your user settings
(**Preferences: Open User Settings (JSON)** in the command palette):

```json
"zig.path": "~/.zvm/bin/zig",
"zig.zls.path": "~/.zvm/bin/zls",
"zig.zls.enabled": "on"
```

On Windows you can also use full paths, such as `C:/Users/<you>/.zvm/bin/zig.exe`. The paths stay the same when you
switch versions with `zvm use --global`. See ZVM's
[ZLS in VS Code guide](https://www.zvm.app/guides/setup-zls-in-vscode-with-zvm/) for more.

## Build and run

```
zig build run
```

Add `-Doptimize=ReleaseFast` for an optimized build. Each mode is installed to its own folder, `zig-out/Debug` (the default), `zig-out/ReleaseFast` and so on, with its own `saves/` next to the executable; copy that folder to play the same worlds in another mode. The `shaders`, `textures`, `skin` and `game` steps install to the same folders, so give them the `-Doptimize` the running game was built with.

The game, server, benchmarks and tests are compiled incrementally (except on macOS), also with LLVM. That's meant for `--watch`, which keeps the compiler running. Without it, Zig compiles them again on every build, even when nothing changed; `-Dincremental=false` uses the cache instead. (Zig's own `-fno-incremental` doesn't turn it off, since `build.zig` sets it.)

The other build steps:

| Command | What it does |
| --- | --- |
| `zig build` | Build the game and install it with its assets to `zig-out/<mode>/bin` |
| `zig build run` | Build and run the game; arguments for it go after `--` |
| `zig build test` | Run the unit tests |
| `zig build shaders` | Compile the shaders and install them |
| `zig build textures` | Regenerate the texture packs and install the textures |
| `zig build skin -- <page, PNG URL or file> [name]` | Save a player skin to `assets/skins` (see [Skins](README.md#skins)) |
| `zig build game -Dhot` | Rebuild only the game library, shaders and textures, for a running game (see [Hot reloading](#hot-reloading)) |
| `zig build bench-cpu` | Measure the world's loading work without a window or a GPU (see [CPU benchmark and CI](#cpu-benchmark-and-ci)) |
| `zig build bench-storage` | Compare ways to store chunks (full arrays, an octree, bricks): memory, speed and render distance. Build with `-Doptimize=ReleaseFast` |
| `zig build test-bench` | Run the benchmarks' tests |
| `zig build replay -- <file>` | Play input recorded with `--record-input` again without a window (see [Recording and replaying input](#recording-and-replaying-input)) |
| `zig build server -- --seed=<n>` | Host a world for LAN players without a window or a player of its own (see [Dedicated server in the README](README.md#dedicated-server)) |
| `zig build docs` | Generate the API docs into `zig-out/docs` (see [API docs](#api-docs)) |

## Assets

Shaders and textures are loaded at startup from an `assets/` folder next to the executable. `zig build` installs it to `zig-out/<mode>/bin/assets` (shaders in `shaders/`, compiled from the GLSL sources in `assets/shaders`, a copy of `assets/textures` in `textures/` with the texture packs, the menus' baked font in `fonts/`), so keep that folder with the executable when moving it.

Shaders are never embedded in a binary with `@embedFile`: the game loads the compiled ones at run time, and tests that compare a shader with the Zig code read its source when they run (`src/gfx/shader_source.zig`; list the file in `tested_shaders` in `build.zig`, so changing it runs the tests again). CI's stable Ubuntu job installs `glslc`, compiles every shader and fails if anything in `src/` is embedded.

Code that reads or writes files goes through `src/file_system.zig` (the tools in `build.zig` import it as `file_system`) instead of calling `std.Io.Dir` itself. Use its `replaceFile` for anything in `saves/`: a crash midway leaves the old file whole.

The texture packs in `assets/textures/packs` are generated procedurally by `tools/gen_textures.zig`; run `zig build textures` to regenerate them after changing the generator (this also installs the textures).

The menus' font is baked from `assets/fonts/Vera.ttf` (Bitstream Vera, licence in `assets/fonts/Vera-COPYRIGHT.TXT`) by `tools/gen_font.zig` on every `zig build`, into a signed-distance atlas (`fonts/ui.font`). To use another font, replace the TTF and point `addUiFont` in `build.zig` at it.

The sound effects for placing blocks, picking items up, hitting, getting hurt and eating are synthesized at startup by `src/audio/synth.zig`; only the block-breaking sound is a file.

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

### Incremental and watch

These are separate switches: `--watch` rebuilds every time you save, and `-Dincremental` compiles only the code that changed instead of the whole game library. Any of these works as the watcher in the second terminal:

- Rebuild on every save, incrementally except on macOS:

  ```
  zig build game -Dhot --watch
  ```

- Rebuild on every save without incremental, so each rebuild compiles the whole library (what macOS does by default):

  ```
  zig build game -Dhot -Dincremental=false --watch
  ```

- Rebuild on every save with incremental forced on, to try it on macOS with a newer Zig:

  ```
  zig build game -Dhot -Dincremental --watch
  ```

### Hosting while you play

To play as the host and change the code as you go, use two terminals.

1. Start the game and open the world played last (or a new creative one) to LAN:

   ```
   zig build run -Dhot -- --host
   ```

2. Rebuild on every save:

   ```
   zig build game -Dhot --watch
   ```

Save a file, and the change shows up in the game you're playing (after about 20 seconds in Debug), with the world, your position and the joined players kept. Both commands compile incrementally by default, except on macOS (see [Incremental and watch](#incremental-and-watch)). The watcher also builds once when it starts, so the first `game code reloaded` comes before you change anything.

To join from another window on the same machine, start the installed game directly, as in step 3 [below](#with-a-headless-server); from another computer, use the IP address of the one hosting. Joined players only get the new code if they run a `-Dhot` build from the same folder. Some changes need a restart: see [What needs a restart](#what-needs-a-restart).

### With a headless server

To work on multiplayer, host the world without a window and join it with hot reloading games, each in its own terminal.

1. Start the server. It's compiled incrementally by default (except on macOS) and listens on UDP port 7777:

   ```
   zig build server -- --seed=1337 --creative
   ```

2. Build the hot reloading game and join:

   ```
   zig build run -Dhot -- --join=127.0.0.1 --name=alex
   ```

3. For another player, start the installed game directly, under another name:

   ```
   zig-out/Debug/bin/zig_vox_renderer_hot --join=127.0.0.1 --name=sam
   ```

   Not with `zig build run` again: on Windows that fails with `AccessDenied`, since it would replace the exe that is running.

4. Rebuild on every save; all the joined games reload and stay in the world:

   ```
   zig build game -Dhot --watch
   ```

Only the games reload. The server has no hot reloading, and `-Dhot` doesn't add it: after changing code it runs, stop it with Ctrl+C (it saves the world) and start it again, then join again. To have the host reload too, host from a game instead (see [Hosting while you play](#hosting-while-you-play)).

To join from another computer, use the server's IP address in place of `127.0.0.1`, with `:port` if the server was started with `--port=<n>`. With `-Doptimize=ReleaseFast`, pass it to every `zig build` command here and start the game from `zig-out/ReleaseFast/bin`.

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

![Flying over mountains and forests, weaving left and right](docs/media/fly.gif)

*The path `--bench=fly` takes. This was recorded frame by frame with `--record=fly`, so it doesn't show real frame rates or loading.*

`--bench=limit` finds how far this machine can reasonably draw. It raises the render distance from 4 in steps of 4, turns the camera once around at each, and prints the loading time, the mesh memory and the frame and GPU times. It stops when a distance doesn't fit in memory, when frames miss the target, or at the slider's end, then recommends a distance and lists the farthest that held 60, 120 and 250 FPS. A distance holds a frame rate when 19 frames of 20 are fast enough, standing still; loading new terrain while moving costs more. The target is 120 FPS on a machine in the high loading tier and 60 on others, Macs included; `--target-fps=250` (for example) sets it.

`--mesh-budget=<MiB>` (64 or more) caps the memory for meshes, in the game or any of these benchmarks, to see what a smaller GPU would do.

The benchmarks live in `src/benchmarks/` (`Bench.zig` is `--bench`); add new ones there, under `src/benchmarks.zig`.

### CPU benchmark and CI

`zig build bench-cpu -Doptimize=ReleaseFast [-- --runs=N --json=path]` measures the world's loading work without a window or a GPU (`src/benchmarks/cpu.zig`): the real `World` and `Lod` load fixed scenarios (render distance 4 on one thread, render distance 8 and a 600-block flight on two workers, the distant terrain) into a headless `MeshArena`, and time the longest path searches there are (`src/game/pathfind.zig`) and the steps of a settlement's villagers (`src/game/Villagers.zig`); then the median and range of each measurement are printed. It also prints the mesh and chunk memory at render distances 4, 8 and 12, which the figures in `src/world/ViewLimit.zig` come from. `zig build test-bench` runs its tests.

CI runs it on pushes and pull requests that change code, assets or the build (the `CPU benchmark` job). On a pull request it also builds the base branch and runs both on the same runner, alternating, and `tools/bench_compare.py` puts a table in the job's summary. A measurement more than 15% slower whose runs don't overlap the base's gets a warning, but the job never fails on it: shared runners are noisy, the measurements with workers most of all (±25% between runs even on a quiet machine), while the single-thread ones stay within a few percent. Pushes to main keep their results as an artifact.

CI's stable build and benchmark jobs download the Zig packages first (`.github/actions/zig-packages`), with retries, and cache them by `build.zig.zon`'s hash, apart from the build output.

What CI can't tell: GPU and frame times. Runners have no GPU, so the `Game benchmark smoke test` job only checks that `--bench=4` still starts, loads and draws with software Vulkan (lavapipe) under Xvfb; its times mean nothing. `--load-tier=low|mid|high` fixes the loading tier there, and anywhere numbers from different machines should be compared. Frame times, fly stutters and VSync still need a real machine: `--bench=fly --vsync` before and after a change.

On macOS with VSync off, the GPU times include waiting for the display to take the frame (about 12 ms on a Retina screen), whatever is drawn; they only show the GPU's real work with `--vsync`, or in a small window. On an M3 Pro the game holds 120 fps at full Retina resolution with VSync on.

## Recording and replaying input

The game only changes through `Game.tick`, once per physics step (1/60 s). Each step gets a `TickInput`: the keys held, where the player looks, and the presses (`Command`s) queued since the last step (`src/game/input.zig`). So the same world and steps give the same game, whatever the frame rate.

`zig build run -- --record-input=<file>` plays a fresh world that isn't saved, like the benchmark, and writes every step's input to `<file>` on exit. It also logs where the player ended up and a digest of the inventory, the randomness and the entities. `zig build replay -- <file>` plays the steps again without a window or a GPU, twice, prints the same, and fails if the two runs differ. `--record-input` works with `--bench` too, for a recording that flies fast.

Two things are left out of recordings, since a replay couldn't know of them: wanderers in their homes, and giving villagers jobs, as the blueprint they would build isn't recorded.

Everything that changes the game goes through the queue: keys and buttons while playing, clicks in the inventory and other screens and closing them, where `/tp` (or Travel) takes the player, and the pause menu's and the debug window's game settings. While a menu is open the game is paused and no physics step runs, so the commands queued then are applied on their own (`Game.applyCommands`) and recorded as commands-only steps.

The live game loads chunks on worker threads, but the replay loads them on one thread. So that both see the same world, a step sees only the area around the player (`src/world/Area.zig`): the chunk columns within 3 of the player's (fewer if the render distance is lower), in the layers the world loads. Outside it, nothing is loaded for the step: the generated terrain stands in for movement, and there is no light. That's past where shades go away, so it doesn't change how the game plays. A step runs only once all of its area is loaded. Until then the game waits, applying only the commands, and the recording says so. The replay loads each step's area before playing it.

The benchmark keeps flying while the terrain loads, as it measures, unless its input is recorded.

## Recording the GIFs

The pictures in `docs/media` come from the game itself. `--record` plays a scene, saves its frames as `.ppm` images and exits:

```
zig build run -Doptimize=ReleaseFast -- --record=title --record-dir=recording/title
zig build run -Doptimize=ReleaseFast -- --record=fly --record-dir=recording/fly
zig build run -Doptimize=ReleaseFast -- --record=day --record-dir=recording/day
```

Relative folders are under the one the game runs in. Each scene is 75 or 100 frames, 10 for each second of the GIF, up to 155 MB on disk. The game waits for the terrain before saving each one, so the GIF is smooth however long that takes (a few minutes when Windows slows the window down). Like the benchmark, a recording neither loads nor saves your worlds. It ignores the mouse and keyboard; close the window to stop it. The scenes are in `src/benchmarks/Record.zig`.

Then `tools/make_gif.py` turns the frames into a GIF, or one of them into a PNG. It needs Python with Pillow (`pip install pillow`):

```
python tools/make_gif.py recording/title docs/media/title.gif --colors 64
python tools/make_gif.py recording/fly docs/media/fly.gif --colors 56
python tools/make_gif.py recording/day docs/media/day-night.gif --colors 256
python tools/make_gif.py recording/day docs/media/landscape.png --frame 77
python tools/make_gif.py recording/day docs/media/night.png --frame 26
```

Keep each GIF under 3 MB, since everyone who clones the repository downloads them; `--colors` and `--width` make them smaller. The `recording` folder is ignored by git.

## API docs

`zig build docs` generates the docs from the `//!` and `///` comments in `src/` into `zig-out/docs`. A browser won't load them straight from disk, so serve the folder and open <http://localhost:8000>:

```
zig build docs
python -m http.server -d zig-out/docs
```

`src/root.zig` is their front page; a new top-level file in `src/` shows up once it's listed there. Generating them doesn't compile the game, so it doesn't replace `zig build test`.

To publish them to <https://justinbraben.github.io/zig-vox-renderer/>, run the `docs` workflow on GitHub: **Actions > docs > Run workflow**. It never runs by itself.
