# zig-vox-renderer

Voxel renderer written in Zig, using Vulkan 1.3 (dynamic rendering), SDL3 and dvui for the debug UI.

# Build the Project

You will need Zig 0.16.0 and `glslc` (from the Vulkan SDK) on your `PATH` to compile the shaders.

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
| Esc | Open the pause menu |

In the inventory and other screens:

| Mouse | Action |
| --- | --- |
| Left click | Pick up or put down a stack |
| Right click | Pick up half a stack, or put down one |
| Shift-click | Move a stack between the hotbar and the backpack (or into an open chest or furnace, and back); put armor on or take it off; craft as many as fit |

The pause menu has: back to the game, the settings and debug windows (the mouse stays free for them; click the world to play again, or Esc for the menu), save and quit to the title screen, and quit. The game is paused while the menu is open, and when the window loses focus.

## Game modes

New worlds start in **survival**: blocks take time to break and drop an item to pick up, placing uses blocks from the hotbar, falls of more than 3 blocks hurt, and health comes back slowly while you're well fed. Dying returns you to the spawn point with your hotbar. **Creative** breaks blocks at once, never runs out of them, and lets you fly; the Player section of the debug UI can put any block in the selected slot. Worlds saved before game modes existed load in creative.

## Hunger and food

In survival the apples next to the hearts empty slowly as you play: a little standing still, more walking, much more sprinting, breaking blocks and healing. Health only comes back with at least 8 apples, at 3 or fewer you can't sprint, and an empty bar hurts down to half a heart. Right-click with food in hand to eat it. Leaves sometimes drop an apple (4 hunger) when broken; eight gold ingots around an apple make a golden apple, which fills 10 hunger and heals 4 hearts at once.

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

## Caves

The world goes down to y = -64, where an unbreakable bedrock floor ends it; below y = 0 the stone turns into darker, harder deepstone. Branching tunnels wind up and down through it and join up into large cave networks, with big caverns mostly in the deepstone. In scattered patches of dry land tunnels lead down from the surface; caves never open into the sea. Ore veins run through the rock and show up on cave walls: coal from just below sea level up to the surface, iron in the middle depths, gold in the deepstone, and rare glowing crystal only near the bottom. In survival, mining an ore with a good enough pickaxe drops it (see Crafting and tools). Caves are dark: bring lamps. The default vertical range (Min chunk y in the debug UI) is -2, which loads everything down to the bedrock.

## Saves

Edits, the player, the contents of chests and furnaces and the items lying on the ground (`entities.dat`) are saved in a `saves/` folder next to the executable (`zig-out/bin/saves`), one `world-<seed>` folder per seed: when a world is picked, every 30 seconds, when chunks unload, when switching seeds, when quitting to the title screen and on exit. The title screen lists the folders with a saved player. Delete a world's folder to start it over. Chunks you edited keep their saved blocks when cave generation changes, so a cave can end abruptly at the edge of one in older worlds.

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

## Benchmark

Run `zig build run -- --bench[=render_distance]` to measure world loading and frame times. The benchmark neither loads nor saves the world.

Shaders and textures are loaded at startup from an `assets/` folder next to the executable. `zig build` installs it to `zig-out/bin/assets` (compiled shaders in `shaders/`, a copy of `assets/textures` in `textures/`), so keep that folder with the executable when moving it.

The block atlas `assets/textures/blocks.png` is generated procedurally by `tools/gen_textures.zig`; run `zig build textures` to regenerate it after changing the generator.

The sound effects for placing blocks, picking items up, hitting, getting hurt and eating are synthesized at startup by `src/synth.zig`; only the block-breaking sound is a file.
