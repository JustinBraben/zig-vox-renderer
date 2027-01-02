# zig-vox-renderer

Voxel renderer written in Zig, using Vulkan 1.3 (dynamic rendering), SDL3 and dvui for the debug UI. The title and pause menus are drawn by the game's own shaders, with a signed-distance font.

![Snowy mountains and a pine forest at sunrise](docs/media/landscape.png)

## Build and run

You will need Zig 0.17.1 and `glslc` (from the Vulkan SDK) on your `PATH`. Then:

```
zig build run
```

See [BUILD.md](BUILD.md) for the macOS setup, the other build steps, hot reloading and benchmarks.

The game starts on a title screen over the world you played last. Pick one of your saved worlds (most recently played first), or make a new one: type a seed or roll a random one, and choose survival or creative.

![The title screen, turning once around over a mountain valley](docs/media/title.gif)

*The title screen looks around slowly behind the menu (sped up here; a full turn takes three minutes).*

The sun, the sky and the light change with the time of day, with stars at night:

![A day and a night passing over the mountains](docs/media/day-night.gif)

![Stars over the mountains after sunset](docs/media/night.png)

[BUILD.md](BUILD.md#recording-the-gifs) tells how to make these again.

## Controls

| Key | Action |
| --- | --- |
| W A S D | Move |
| Space | Jump; swim up in water; fly up |
| Ctrl | Fly down |
| Shift | Sprint |
| Left mouse | Break a block (hold in survival) or hit a shade |
| Right mouse | Place a block, eat the food in hand, open a crafting table, chest or furnace, or talk to a villager |
| Middle mouse | Pick the targeted block (creative) |
| Mouse wheel / 1-9 | Choose a hotbar slot |
| Q | Throw the selected item |
| E | Open the inventory (E or Esc closes it). A chest, crafting table or furnace also closes when you go too far from it |
| G | Switch between survival and creative |
| F | Toggle flying (creative) |
| P | Toggle peaceful (no shades) |
| F5 | Change the camera: third person from further away with the mouse free (the default, see below), first person, from behind, from in front. The one used last is remembered |
| H | Show or hide the controls listed on the left of the screen (remembered) |
| F11 | Switch between a window and borderless fullscreen (remembered) |
| T | Chat with the other players (see Chat) |
| / | Open the command line (see Commands) |
| Esc | Open the pause menu |

Switching between survival and creative, peaceful, or flying shows a banner at the top of the screen for five seconds.

In the third-person camera with the free mouse (the default view):

| Input | Action |
| --- | --- |
| Left mouse | Break the block (or hit the shade) under the mouse, within the player's usual reach |
| Right mouse | Go there. Walking, the player finds a way around what's in between: up steps of one block, down drops of at most 3, and through water. With no way there, they go as close as they can. Flying, they find a way through the air and hover at the spot, or go straight through the blocks when there is no way around |
| Middle mouse (hold) | Turn the camera |
| Mouse wheel | Zoom |
| W A S D | Walk, relative to the view; with the camera unlocked, move the camera instead |
| Space, Ctrl | Jump, or fly up and down; with the camera unlocked, raise and lower the camera instead (not Ctrl in blueprint mode, where it removes blocks) |
| C | Unlock the camera from the player, or lock it to them again. Unlocked, it keeps its height over caves and valleys, and goes over hills and trees in its way. It can go up to 1024 blocks away, and the terrain loads around it |
| B | Build mode, on or off: the left mouse button places, eats and opens, as the right one does in first person |
| Shift + right mouse | Walk there after what the player was told before |
| Shift + left mouse | Break the block, or in build mode place the block in hand, after what the player was told before; they walk within reach first |
| E | Open the inventory, which floats over the game: walk, zoom and turn the camera around it, and right-click to go somewhere. Drag it by its title bar (it stays there from then on), or minimize it with the button at the bar's right end and click the bar to bring it back |
| V | Blueprint mode, on or off (see below) |
| M | Settlement mode, on or off (see Settlements and villagers): the left mouse button gives the villager under the mouse another job |
| Enter | Build the blueprint, or pause building it |
| R | In blueprint mode, the shape a drag fills: rectangle, ellipse or triangle; or what the building is made of |
| X | In blueprint mode, copy: drag over what to copy, then click to plan it again elsewhere |
| Y | In blueprint mode, turn the copy or the building a quarter |
| Z | In blueprint mode, clear: drag over what to dig away |
| N | In blueprint mode, the catalog of buildings, or put it away |
| H | Show or hide the controls listed on screen: on the left, or in blueprint mode on the right. Each is remembered |
| Esc | Stop what the player was told to do; then leave the mode; then the pause menu |

Roofs, trees and hills between the camera and the player are cut away, from the player's feet up, and the mouse points through the hole too. The inside of what is cut is black.

The outline shows the block a click would break, or in build mode where the block would go. A dashed line runs along the ground on the way the player found, and straight on to each later stop, whose way isn't known until they set off for it; a ring marks each stop. When flying, the line is dotted and goes through the air. Blocks told to break are tinted lighter: the next one is the brightest, each later one a bit softer, and they brighten as the ones before them are done. A dotted line runs from the player through the blocks in the order they are done, and shows through terrain. While Shift is held, the block under the mouse and the way to it are shown faintly, as a click would add them. The debug window (F3) can change the tint, under Blocks to break. A click without Shift, walking with the keys, a teleport or dying ends the orders. While doing them the player doesn't sprint.

**Blueprint mode** plans a structure before it's built. Pick a block from the row above the hotbar (every kind you carry) or with 1-9, then click to add see-through blocks, or drag to fill a shape: a line or rectangle, an ellipse or a triangle (R goes through them). Hold Shift for equal sides (squares and circles), and Ctrl to take blocks off again. These controls are listed on the right of the screen; H hides them, and that is remembered. Planning uses nothing up, and the list under the controls shows what the plan needs against what you carry; when it is long, the mouse wheel over it scrolls it. A blueprint holds up to 4096 blocks and is saved with the world.

- **Copy** (X): drag over what to copy, planned or built, with the mouse wheel for how deep. The copy then follows the mouse: Y turns it, and each click plans it there. Esc puts it away.
- **Clear** (Z): drag over the ground to mark blocks to dig, shown in orange, with the mouse wheel for how deep. Bedrock, chests, furnaces and the like are left.
- **Buildings** (N): pick one from the list on the left with a click or the mouse wheel. It follows the mouse; Y turns it, R makes it of timber, stone or sandstone, and a click plans it. There are houses with beds (a cottage, a longhouse, a townhouse and a stilt house), a smithy, a smelter, a storehouse and a farm shed, a town square, a well, a market stall and a town hall, and a tavern, a chapel, a watchtower, a gate and a town wall. What is in the way is dug (marked in orange), and dips of up to two blocks under the floor are filled with cobblestone, but hearths, beds, chests and furnaces stay. Point at a hearth to plan the building around it, such as the square, which leaves its middle free. The list on the right shows what it takes against what is in the settlement's chests, or off a settlement's land against what you carry.

Enter has the player do it: first the digging, from the top down, then the building, from the bottom up. When they run out of a block, they take more from the chests within 16 blocks (not in someone else's multiplayer game, where the game doesn't know what's in them). To what's too high for them they climb: they jump and put scaffolds under themselves, build what they reach from there, then dig the scaffolds away on the way down and keep them. That takes scaffolds, carried or in a chest nearby (see Crafting and tools); in creative, one is enough. Blocks they don't have, can't get to, or that something is in the way of turn red and stay planned; Enter tries them again. Scaffolds left standing when you pause or quit are remembered, and go when the building goes on.

In the inventory and other screens:

| Mouse | Action |
| --- | --- |
| Left click | Pick up or put down a stack |
| Right click | Pick up half a stack, or put down one |
| Shift-click | Move a stack between the hotbar and the backpack (or into an open chest or furnace, and back); put armor on or take it off; craft as many as fit |

The pause menu has: back to the game, Peaceful, the difficulty (each click moves on to the next), Controls, Graphics, the settings and debug windows (the mouse stays free for them; click the world to play again, or Esc for the menu), save and quit to the title screen, and quit. The game is paused while the menu is open, and when the window loses focus.

### Graphics

**Graphics**, on the title screen and in the pause menu, holds the settings a player would change: display mode, render scale, VSync, field of view, render distance, distant terrain and its reach, fast leaves, fog, ambient occlusion, the sky gradient and ink outlines. Changes show at once and are saved in `saves/graphics.zon` when the screen is left (and on exit). The rest of the rendering settings (lighting colours, the sun, budgets, culling) are developer tools, in the debug window.

**Display mode** is one of three. The game starts in Borderless until another is chosen; F11 switches between Borderless and Windowed anywhere, and goes from Fullscreen to Windowed.

- **Fullscreen** has the display to itself, at the desktop's resolution and refresh rate. It minimizes when you switch to another app.
- **Borderless** is a window without a frame that fills the screen, so switching to other apps is quick.
- **Windowed** is a window you can resize and move. It comes back at the size and place it had before going fullscreen, but starts at 1600 x 900.

**Render distance** is limited by memory: every chunk column in range keeps its meshes on the GPU (about 200 KB each: 12 bytes for each face, which the vertex shader turns into its four corners) and its blocks in system memory, so the cost grows with the square of the distance. The line under the slider says about how far this machine fits, from the GPU memory it may use, the system memory and what the terrain around you really takes. You can ask for more: the note turns orange, the game draws as far as fits, nearest first, and distant terrain (when it's on) covers the rest. The setting itself isn't changed. The debug window's Stats show the distance drawn and the memory behind it, and `--bench=limit` (see [Benchmark](BUILD.md#benchmark)) also checks the frame rate.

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

In survival, shades come out wherever it is dark: in caves, and everywhere at night. They wander until you come within about 20 blocks, then walk after you (a little slower than you walk), finding a way around what's in between, and hit for a heart and a half, knocking you back. Hit them back with left click: a hand takes 16 hits, an axe a few, a sword fewest (wood and gold 4 damage, stone 5, iron 6, crystal 7). Swords and other tools wear one use per hit. A shade drops up to two coal. Daylight under the open sky burns them away, light from lamps keeps them from spawning, and they vanish once you are far away. In creative they leave you alone. **Peaceful** (P, or the checkbox in the pause menu) keeps survival as it is but without shades: turning it on clears away any around and no more spawn until you turn it off. It lasts until you quit and isn't saved with the world. Shades aren't saved.

## Armor

Iron and gold ingots make a helmet (five, as a cap), chestplate (eight, with a gap at the top middle), leggings (seven, as an arch) and boots (four, as two columns). Put armor on in the four slots at the left of the inventory screen, by shift-clicking it, or by right-clicking with it in hand. Each armor point (shown above the hearts) takes 4% off the damage from a shade's hit, never below half a heart: a full iron set has 15 points, a gold one 11. Every hit wears each worn piece by one use; gold lasts half as long as iron. Falls and hunger go straight through armor.

## Crafting and tools

The inventory holds 36 slots: the hotbar and a 27-slot backpack, opened with E. The inventory screen has a 2×2 crafting grid; a crafting table (four planks) gives a 3×3 one when right-clicked. In creative the inventory screen shows every item instead, and clicking one takes a stack.

- log → 4 planks; two planks stacked → 4 sticks; 2×2 planks → crafting table
- pickaxe (three of the material over two sticks), axe, shovel and sword (two of the material over a stick) in wood (planks), stone (cobblestone), iron (ingots), gold (ingots) and crystal
- coal over a stick → 4 lamps
- two bamboo over two sticks → 4 scaffolds, for building higher than you reach (see Blueprint mode); they break quickly and always drop themselves
- eight cobblestone around an empty middle → furnace; eight planks the same way → chest
- eight cobblestone around a coal → hearth, which founds a settlement; three planks over two sticks at the sides → bed, for a villager (see Settlements and villagers)
- three wheat in a row → bread

A chest holds 27 stacks. A furnace smelts what's in its top slot, burning the fuel below it, one item every 5 seconds: iron and gold ore into ingots, sand into glass, cobblestone into stone, logs into coal. Coal burns for 8 items, logs and planks for 1.5, a stick for half of one. Furnaces keep going while you're away, and breaking a chest or furnace drops everything in it.

The right tool breaks blocks faster: a pickaxe for stone and ores, an axe for wood, a shovel for dirt, sand and gravel. Stone and ores need a pickaxe, or they take much longer and drop nothing: coal needs a wooden one, iron a stone one, gold and crystal an iron one. Coal ore drops coal, crystal ore drops crystal. Tools wear out, one use per block broken. Gold tools are the fastest but wear out sooner than wooden ones, and dig like stone ones; crystal tools are almost as fast, dig everything and last four times as long as iron.

## Settlements and villagers

Place a **hearth** to found a settlement. Its land goes 32 blocks out from the hearth and 24 up and down; a hearth on another settlement's land is just a warm block. Breaking the hearth ends the settlement, and whoever lived there stays around on their own.

**Wanderers** live alone in tiny homes scattered over the land, one to every few hundred blocks, wherever it is flat and dry (`/locate home` finds one in creative). A world made before there were homes has them only where you haven't been yet. Right-click a wanderer with food in hand, while a settlement has a **bed** free, and they follow you home; get too far ahead and they catch up. Each bed on the settlement's land is room for one, up to 8. The home they leave stays empty.

**Settlement mode** (M, in the third-person camera with the free mouse) shows the settlement you look at, or else the nearest: posts where its land ends, and on the right who lives there, what they do, and what is in its chests, which are its storage. Click a villager to give them the next job:

- **Idle:** they wander about.
- **Builder:** they dig and place what is planned (see Blueprint mode) on the settlement's land, digging first and then from the bottom up, with blocks from its chests, and put back what they have left. With a gatherer around, they dig only where they are to build. Each takes a block no one else is on, you included, and you can build the same plan alongside them. To what they can't reach they climb on scaffolds from the chests, and they take those down again and bring them back. Without enough scaffolds they leave it, and try it again later. The panel says when storage has none of what they need.

- **Gatherer:** they dig what is marked to be dug (the dig tool of Blueprint mode) with the best tool there is in the chests, and bring back what drops, and whatever else lies on the settlement's land. What needs a better tool than there is, they leave, and the panel says which.
- **Farmer:** they harvest ripe wheat and plant it again, and plant seeds that are planned in Blueprint mode, which is how to lay out a field. They bake the wheat into bread, and put that and spare seeds in the chests.
- **Guard:** they fight the shades that come onto the settlement's land, with the best sword there is in the chests, or else their fists, and patrol when there are none. Shades fight back. A guard without health left is knocked out: they go and rest at the hearth, where shades leave them alone, until they are well again.

**Wheat** grows from seeds, which one tuft of tall grass in eight drops in survival. Plant them on grass or dirt; they take about eight minutes to ripen, near you or not. Ripe wheat drops wheat and one or two seeds, and breaking it earlier gives the seeds back. On a settlement's land, a harvested patch is planted again by its farmers; dig up what isn't ripe to be rid of it.

Villagers eat once every ten minutes from the settlement's chests: apples and bread, not golden apples. Without, they get hungry, and rest for a while after everything they do. Shades leave all but guards alone, and nothing else hurts them. They stand still while no one is near: a settlement out of sight waits for you.

## Biomes

Large regions of the world have their own climate, and with it their own land:

- **Plains:** rolling grassland with oak forests, spruces on higher ground, tall grass and patches of flowers. Everywhere no other biome claims.
- **Tropical coast:** in hot, humid places by the sea. Broad white beaches backed by groves of leaning palms, shallow lagoons and tidal pools over sand with sandbars and islets, and lush grass inland with stands of bamboo, which makes scaffolds. Bamboo is a thin stalk in the middle of its block: you can slip between two of them, and click past them. Palm logs make planks like other logs.
- **Mountains:** ranges that rise out of any of the others, with cliffs, a treeline, scree and snow.

Biomes fade into each other, so their borders never form cliffs. The Stats section of the debug window shows the biome you're in. To find one, use `/locate biome` (see Commands), or pick it under Travel to in the debug window's Stats and press Go to be taken there.

## Commands

Press `/` to open the command line, type a command, and press Enter (Esc closes it; Up and Down bring back earlier lines). The answer shows above the hotbar for a few seconds. Commands work in creative mode only, except `/help`.

- `/locate biome <name>`: where the nearest dry land well inside a biome is, and how far, up to 10,000 blocks away. Names are typed with underscores (`tropical_coast`), and any start of one will do (`/locate biome trop`).
- `/locate home`: where the nearest wanderer's home is (see Settlements and villagers).
- `/villager`: a villager where you stand, who lives nowhere yet.
- `/tp <x> <z>`: teleport to the surface there. `/tp <x> <y> <z>`: teleport to exactly that spot. `~` means where you are, and `~10` ten blocks on from it.
- `/help`: the commands and the biome names.

In a multiplayer game, commands are run by the host, the way a server runs them, and the answer comes back to whoever typed them.

## Plants

Tufts of tall grass and flowers (yellow buttercups, red poppies and blue bluebells) grow on grass: a flower here and there, and patches of mostly one kind. They're walked through and break at once. Grass leaves nothing behind; a flower drops itself, and can be planted again on grass or dirt. Breaking the block under a plant breaks the plant too, and a block placed against one takes its place.

## Caves

The world goes down to y = -64, where an unbreakable bedrock floor ends it; below y = 0 the stone turns into darker, harder deepstone. Branching tunnels wind up and down through it and join up into large cave networks, with big caverns mostly in the deepstone. In scattered patches of dry land tunnels lead down from the surface; caves never open into the sea. Ore veins run through the rock and show up on cave walls: coal from just below sea level up to the surface, iron in the middle depths, gold in the deepstone, and rare glowing crystal only near the bottom. In survival, mining an ore with a good enough pickaxe drops it (see Crafting and tools). Caves are dark: bring lamps. The default vertical range (Min chunk y in the debug UI) is -2, which loads everything down to the bedrock.

## Saves

Edits, the player, the contents of chests and furnaces and the items lying on the ground (`entities.dat`), the blueprint (`blueprint.dat`), and the settlements, their villagers, the crops and the homes left empty (`settlements.dat`) are saved in a `saves/` folder next to the executable (`zig-out/Debug/bin/saves`, or `zig-out/ReleaseFast/bin/saves` with `-Doptimize=ReleaseFast`: each build mode has its own), one `world-<seed>` folder per seed: when a world is picked, every 30 seconds, when chunks unload, when switching seeds, when quitting to the title screen and on exit. The title screen lists the folders with a saved player. Delete a world's folder to start it over. Chunks you edited keep their saved blocks when cave generation changes, so a cave can end abruptly at the edge of one in older worlds.

## Multiplayer (LAN)

One player hosts and others join, over UDP with [client_server](https://github.com/JustinBraben/client_server):

- **Host:** in your world, press Esc and pick **Open to LAN**. The pause menu then shows the port (7777) and how many players are in. Quitting to the title stops the game for everyone.
- **Join:** on the title screen pick **Join a game**, type a name and the host's IP address (with `:port` if it isn't 7777), and press **Join**. The host's edited chunks load first, then you're in. **Disconnect** in the pause menu leaves. Nothing of a joined world is saved on your side.
- **From the command line:** `zig build run -- --host` opens the world played last (or a new creative one) to LAN, and `zig build run -- --join=127.0.0.1 --name=alex` joins it. For a second window on the same machine, start the installed game instead (`zig-out/Debug/bin/zig_vox_renderer --join=127.0.0.1 --name=alex`): on Windows, `zig build run` can't replace the exe while it runs. See [With a headless server in BUILD.md](BUILD.md#with-a-headless-server) for doing this with hot reloading. `zig build run -- --help` lists every option the game takes.

### Chat

Press `T`, type, and press Enter to say something to everyone in the game, in survival too. It shows above the hotbar for ten seconds, with who said it, and so does who joins and leaves; opening the line again shows the last few messages. A line that starts with `/` is a command instead (see Commands). A dedicated server prints the chat in its terminal.

### How it works

Everyone builds in the same world and sees each other. The host's game is the one that counts, and is saved: each joined player is a player in it, moved by the input of every physics step they send, so it's the host that digs, places, crafts and fills their inventory, and the others see them there, drawn smoothly a moment in the past. A joined player doesn't wait for that: they predict their own steps (movement, the hotbar and the inventory screens), and when the host says where they are after a step, they start again from there and run the steps it hasn't had yet, so a correction fades in instead of jumping. Peaceful and the difficulty are the host's. A host and a player on different versions of the game refuse each other. The time of day follows the host's. Shades, dropped items, chests and furnaces are the host's too, shared by everyone: the shades go after whichever player is nearest, anyone can pick up what another dropped, and two players at one chest see the same slots. Each player is sent the shades, villagers and items within 64 blocks of them, twenty times a second. Villagers and settlements are the host's as well: anyone can recruit and give jobs. In a world opened to LAN, wanderers and villagers move only near the host's own player; on a dedicated server, near anyone. The blueprint is one for everyone: anyone can plan and take off blocks, and anyone can press Enter to build it, several at once too. The host's counts, and is saved. What's red, and the scaffolds a player put up, are their own. The host keeps what each joined player carries, their health, hunger and where they were, under their name (`saves/world-<seed>/players/`): joining again under the same name, they're back as they left.

### Dedicated server

`zig build server -- --seed=<n>` hosts a world without a window, a GPU or a player of its own, for players to join as above (`--port=<n>` to listen elsewhere, `--creative` for new players to start in creative, `--help` for the rest; with no seed, the world played last). It keeps the ground under each player loaded, runs the shades, dropped items and furnaces, keeps the blueprint, and saves in the same `saves/world-<seed>` folder as the game, every 30 seconds and when Ctrl-C stops it, so the game can open the world too (not both at once). With no host player, "host" is a name like any other.

Windows asks whether to let the game through the firewall the first time a world is opened to LAN; allow it on private networks so others can join.

## Skins

Players wear Minecraft-format skins: 64×64 PNGs (or old 64×32 ones), like those on [Planet Minecraft](https://www.planetminecraft.com/skins/). The outer layer (hat, jacket, sleeves, trousers) gets depth: every opaque pixel of it is a small cube standing off the body, closed round the edges, like the "3D Skin Layers" mod.

- **Get one:** `zig build skin -- https://www.planetminecraft.com/skin/neku-sakuraba-3926760/` follows the page's Download link and saves `assets/skins/neku-sakuraba.png`. Planet Minecraft often turns scripts away (403); then press Download on the page and run `zig build skin -- ~/Downloads/<file>.png neku-sakuraba`. A direct PNG URL works too.
- **Wear it:** pick it in the **Skin** row of the pause menu (or the Join screen). The choice is remembered in `saves/skin.txt`.
- **See it:** use one of the third-person cameras (F5), or open the inventory (E): your figure stands beside the crafting grid (beside the panel in creative) and looks at the mouse.
- **In multiplayer:** your skin's PNG is sent to everyone in the game, so they see it without having the file.
- **Arms:** slim (3-pixel "Alex") arms are told from the pixels; end the file name in `-slim` or `-classic` to choose.

`assets/skins/` is in `.gitignore`: skins are other people's work, so they stay on your machine. `zig build` copies them to `assets/skins` next to the executable; with `zig build game -Dhot` running (see [Hot reloading](BUILD.md#hot-reloading)), a skin saved there is picked up live.

## Texture packs

The block art comes in packs, each a folder in `assets/textures/packs/`: `blocks.png`, the atlas (tiles in `Tile` order, 16 per row, any power-of-two tile size), and an optional `pack.zon` saying how the world is shaded with it. Pick one in the **Textures** row of the pause menu. It switches at once and is remembered in `saves/texture_pack.txt`; a pack that doesn't load falls back to `classic`.

- **classic:** the original 16×16 pixel art, smooth light.
- **ukiyo_e:** woodblock print and tattoo motifs drawn as curves with tapering brush lines (seigaiha waves, rounded boulders, wind-swept grass, kumo clouds, wood grain flowing around knots). Most block tiles are 128×128 and span 4×4 blocks, so the patterns run on across block edges. Its ink outlines are bold around silhouettes, faint where faces meet, and gone far away. [Its art direction](docs/art/ukiyo_e.md) says where it is headed.
- **irezumi, neo_trad, flat_toon:** 32×32 cel-shaded styles in the manner of a Japanese tattoo: flat fills, black ink lines, colours that pop (seigaiha waves, boulders, bark plates, paper lanterns, cut gems).

`pack.zon` fields, all optional:

| Field | Default | What it does |
| --- | --- | --- |
| `light_bands` | `0` | Sun and lamp light in that many flat steps (cel shading); 0 is smooth |
| `ink_edges` | `false` | Ink lines over the world where the depth jumps (silhouettes) or bends (where faces meet) |
| `ink_color` | `.{ 0, 0, 0 }` | Line colour by day, sRGB; it darkens with the daylight |
| `ink_width` | `1.5` | Line width in pixels |
| `ink_depth` | `0.06` | How big a depth jump, as a share of the distance, gets a line |
| `ink_crease` | `0.85` | How strong the lines are where faces meet, 0 (none) to 1; silhouettes are always 1 |
| `ink_fade` | `0` | Distance in blocks by which the lines have faded out; 0 is as far as the world is drawn |
| `span` | `1` | Blocks one repeat of a spanning tile covers, each way: 1, 2, 4 or 8 |
| `spanning` | all `0` | Which tiles span: eight 32-bit words, bit `t % 32` of word `t / 32` for the tile in layer `t` |

The ink lines can be turned off with **Ink outlines** on the Graphics screen, which changes nothing for packs without them (classic). The packs in git are drawn by `tools/gen_textures.zig` (`gen_textures/classic.zig`, `gen_textures/ink.zig` and, for ukiyo_e, `gen_textures/flow.zig`); `zig build textures` regenerates them all. A hand-made pack is just a new folder: `zig build` installs it.

## Entities (ECS)

Players, villagers, settlements, shades, dropped items, chests, furnaces and planned blocks live in a small entity component system, `src/ecs.zig`, modeled on EnTT. An entity is a 32-bit handle (20-bit index, 12-bit version), so a handle to a destroyed entity stays invalid after its index is reused. Each component type is kept in its own sparse set, packed for fast iteration. Unlike EnTT, the component types are fixed when the registry type is made, so storages are found at compile time, and asking for a type that isn't registered is a compile error:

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

Views walk from the back of the smallest storage among their components, so the current entity can be destroyed or lose components mid-walk. Zero-sized structs work as tags. The game's registry and its component list are in `src/game/entities.zig`; `Game` owns it. The systems that go over all the entities of a kind are in `src/game/systems`: `step.zig` runs lifetimes out, moves dropped items and burns furnaces, and `draw.zig` draws the dropped items and the shades. The shades step in `Mobs.zig`, which keeps their spawning state. Each player is a `Body`, `Health`, `Hunger` and `Seat` (their mode, inventory and open screen): `Game.tickPlayer` steps one of them by their input, and `Game.stepWorld` steps what is no one's, the shades going after whichever player is nearest.

Each block of the blueprint is an entity too (`src/game/Blueprint.zig`): a `Planned` with its position, and a `Place` with the block to put there, a `Clear` when it's to be dug first, or both. A `Scaffold` marks one the player put up, and `Blocked` one that couldn't be done.

The ready-made buildings are drawn in text in `src/game/structures.zig`, a character for each block, layer by layer from the floor up. To add one, draw it and put it in `catalog`; a mistake in a drawing stops the build. `zig build test -Dtest-filter=structures` then checks that it holds together, that what is in it can be walked to, and that builders finish it from a settlement's chests.

What a player was told to do is an `Orders` of theirs. A villager (`src/game/Villagers.zig`) has the same components as a player and a `Villager`: `Orders` turns what they are up to into the same input a player gives, and `Game.tickVillager` steps them by it, so they dig, build and carry by the rules players do. A `Settlement` and a `Bed` are found by their block, as chests are (`src/game/Settlements.zig`). So is a `Crop` (`src/game/Crops.zig`). What a villager does next is up to their job (`src/game/jobs.zig`, and `Builder.zig`, `Gatherer.zig`, `Farmer.zig` and `Guard.zig` next to it): they mark the planned block, crop or dropped item they are on `Claimed`, and one they couldn't get done `Skipped` for a while.

Whoever is going somewhere has a `Route` next to their `Body`: the player on the way to what they were told to do, and shades going around something. It holds the blocks to go through (`src/game/Route.zig`), found with A* over the blocks (`src/game/pathfind.zig`), with one set of moves for walking and another for flying. `Route.follow` turns it into the direction for each physics step, and says when to search again. The player still moves only through their `TickInput`, so replays and multiplayer don't need to know about it. A search looks at a set number of blocks and never at the clock, so that replays come out the same.

## Hot reloading

The game can swap in new code, shaders and textures while it runs, keeping the world and the player as they are: start it with `zig build run -Dhot`, and rebuild on every save with `zig build game -Dhot --watch` in a second terminal. See [Hot reloading in BUILD.md](BUILD.md#hot-reloading) for how it works, things to try and what needs a restart.

## Benchmark

`zig build run -- --bench` measures world loading and frame times, and `zig build bench-cpu` the loading work alone, without a window or a GPU. See [Benchmark in BUILD.md](BUILD.md#benchmark) for the other scenarios, their options and what CI runs.

## Terrain loading

Distant terrain tiles are sampled and meshed on worker threads of their own (two to four, by tier, below); the main thread only picks the tiles and uploads finished ones, so flying fast doesn't stall a frame on them. They're built nearest first, so detail sharpens around the player before far away.

How much loading a frame may do adapts to the machine (`src/world/LoadSpeed.zig`, "Load terrain as fast as this machine allows" on the Graphics screen). The GPU (from Vulkan: discrete or not, its memory, Apple/MoltenVK) and the core count pick a tier, logged at startup. A Mac gets the low tier, the budgets that keep flying smooth there. The budgets then grow while loading costs the main thread under 3 ms a frame and shrink when it costs more. After entering a world, a teleport or a respawn, a loading screen holds the player until the columns around them are ready (at most 10 s), with much larger budgets meanwhile. With the setting off, the debug window's sliders set the budgets.

## Adding a biome

Each biome is one file in `src/world/biomes/`, listed once in `src/world/biome.zig`:

1. Copy the closest existing biome (`plains.zig` for a base biome, `mountains.zig` for one that rises out of others) to a new file.
2. Give it a `name`, and fresh noise salts: take the next free block of a thousand (plains uses 0..2 and 1000..1003, tropical 2000..2007, desert, taiga, swamp and savanna 3000s to 6000s), list every salt its hooks use in `salts`, and give it a `dither_salt`. The build fails if two biomes share a salt.
3. Choose its `climate`: ranges of temperature, humidity and continentalness (low by the sea), each in [0, 1) and mostly between 0.25 and 0.75. It fades out over `climate_blend` outside them.
4. Fill in the hooks: `height`, `top` (surface block) and `subsurface` (the layers under it), `tree_cover`, `tree_kind` and `tree_ground`, `plant` and `plant_ground`, and `lod_canopy` (what distant terrain shows over dense trees). `shore` is the block of its beaches and sea floor (sand unless set), and `water_top` the block at the sea level over water (ice in the taiga). Beaches, cliffs and caves are shared by all biomes and come for free.
5. Add it to `base` (or `relief`) in `src/world/biome.zig`.

`zig build test` then checks the new biome: that it shows up within reach of the origin, and that its chunks match the per-block function (`Terrain.block`). For a new tree kind, add it to `Terrain.Tree.Kind`, its shape to `treeBlock`, and its trunk height to `treeInCell`; no tree may reach further than `tree_reach` from its trunk.

A biome that needs new blocks adds them as other blocks are added:

- Append them to `BlockId` in `src/world/block.zig`, just before `_`, so saved block ids don't change, and to `ItemId` in `src/game/item.zig` at the same place.
- Fill in their `layer`, `breakSeconds`, `toolKind`, `faceTiles` and `color` in `block.zig`.
- Add their tiles to `Tile`, draw them in `texel` in `tools/gen_textures/classic.zig` and in `paint` in `tools/gen_textures/ink.zig` (a tile it doesn't draw shows magenta), and run `zig build textures`. A plant's tile also goes in `isPlant` and `plantIcon` in classic.zig; a terrain tile that should flow across blocks in ukiyo_e goes in `spans` and `paint` in `tools/gen_textures/flow.zig`.
- Add any drops (`dropOf`), recipes (`src/game/crafting.zig`) or smelting and fuel (`src/game/smelting.zig`).

Old worlds generate the new biome only in chunks they haven't saved yet, so there may be a seam where the two meet.

## TODO

Done items are at the top. They stay for twenty commits after the one that finished them, then come off the list.

| Done | Item | Finished in |
| --- | --- | --- |
| [x] | Orders are kept in the ECS | 3fa07f9 |
| [x] | Villagers: they walk about | 158c7ad |
| [x] | Settlements: a hearth founds one, and settlement mode shows it | 1e79e38 |
| [x] | Wanderers in tiny homes, recruited for food and a free bed | 07fb1aa |
| [x] | Villagers: builders build the blueprint from the settlement's chests | 42f519a |
| [x] | Villagers and settlements in multiplayer | cd14c8d |
| [x] | Villagers: gatherers, who dig what's marked and store what lies around | 2d815d9 |
| [x] | Villagers: farmers, wheat and bread; villagers eat | 14a897a |
| [x] | Villagers: guards, who fight the shades | 55441b0 |
| [x] | Villagers: builders put up scaffolds | 2b2d166 |
| [x] | Ready-made buildings to plan: houses, workplaces, a town centre and more | 90223fc |
| [ ] | Crops: other kinds, tilled soil, and light and water that matter | |
| [ ] | Warring cities, whose guards fight each other | |
| [ ] | Villagers: on hard, guards die for good and free their bed | |
| [ ] | Settlements: go on, or catch up, while no one is near; and near joined players in a world opened to LAN | |
| [ ] | Save shades with the world | |
| [ ] | Try hot reloading on Linux | |
| [ ] | Texture packs: pick a cel-shaded default, and tune the ink lines in game | |
| [ ] | ukiyo_e: draw the per-block tiles (furnace, chest, table, lamp, icons) with curves too | |
| [ ] | ukiyo_e: a test scene with stone, grass, water, an ore and a machine, to check near, mid and far (see [the art direction](docs/art/ukiyo_e.md)) | |
| [ ] | Things that grow and die over time, with the ecs `Scheduler`: leaves decay when no log is near, bamboo and trees grow | |
| [ ] | Bamboo: cutting a stalk drops everything above it | |
| [ ] | Shades: dumb down their pathfinding, perhaps smarter the higher the difficulty | |
| [ ] | Third-person camera: in caves, hide the parts the player hasn't reached yet, so the view from further away doesn't spoil them | |
| [ ] | Make the inventory more see-through | |
| [ ] | Use our ECS wherever it fits | |
| [ ] | Outrunning chunk loading: decide whether play should still stop at the area's edge until it loads | |
| [ ] | Review the pickup, hurt, eating and block-breaking sounds | |
| [ ] | Menus: move the Controls screen and the pause menu onto the `Table` layout | |
