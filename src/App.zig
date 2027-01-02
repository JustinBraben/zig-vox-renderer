//! The whole game as one value: everything that lives across frames, plus `init`,
//! `iterate` (one frame) and `deinit`. `main.zig` drives it; keeping the state in one
//! place at a stable address is what a hot-reload host needs to swap the frame code.
//!
//! `init` fills an `App` in place, since several fields point at others (the swapchain
//! at the Vulkan context, the dvui window at the backend, the backend at the renderer,
//! the world's workers at the world), so an initialized `App` must not be moved.

const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");

const c = @import("sdl3-c");
const SdlVkBackend = @import("sdl_vk_backend");
const VkRenderer = @import("dvui_vulkan_renderer");
const VulkanContext = @import("gfx.zig").VulkanContext;
const Swapchain = @import("gfx.zig").Swapchain;
const DepthBuffer = @import("gfx.zig").DepthBuffer;
const SceneTarget = @import("gfx.zig").SceneTarget;
const MeshArena = @import("gfx.zig").MeshArena;
const VoxelPipeline = @import("gfx.zig").VoxelPipeline;
const CullPipeline = @import("gfx.zig").CullPipeline;
const DepthPyramid = @import("gfx.zig").DepthPyramid;
const SkyPipeline = @import("gfx.zig").SkyPipeline;
const OutlinePipeline = @import("gfx.zig").OutlinePipeline;
const InkPipeline = @import("gfx.zig").InkPipeline;
const OverlayPipeline = @import("gfx.zig").OverlayPipeline;
const UiPipeline = @import("gfx.zig").UiPipeline;
const AssetWatch = @import("gfx.zig").AssetWatch;
const markers = @import("gfx.zig").markers;
const sprites = @import("gfx.zig").sprites;
const Texture = @import("gfx.zig").Texture;
const skin = @import("gfx.zig").skin;
const texture_pack = @import("gfx.zig").texture_pack;
const figures = @import("net/figures.zig");
const GpuTimer = @import("gfx.zig").GpuTimer;
const Assets = @import("Assets.zig");
const Sounds = @import("sounds.zig").Sounds;
const World = @import("world.zig").World;
const Lod = @import("world.zig").Lod;
const Area = @import("world.zig").Area;
const LoadSpeed = @import("world.zig").LoadSpeed;
const ViewLimit = @import("world.zig").ViewLimit;
const Chunk = @import("world.zig").Chunk;
const Terrain = @import("world.zig").Terrain;
const Tile = @import("world.zig").block.Tile;
const lighting = @import("world.zig").light;
const raycast = @import("world.zig").raycast;
const Player = @import("Player.zig");
const cameras = @import("camera.zig");
const Camera = cameras.Camera;
const FirstPerson = cameras.FirstPerson;
const Orbit = cameras.Orbit;
const Cutaway = cameras.Cutaway;
const Settings = @import("Settings.zig");
/// the command line, which `main` (or the hot-reload guest) reads and passes to `init`
pub const Args = @import("Args.zig");
const time = @import("time.zig");
const file_system = @import("file_system.zig");
const Bench = @import("benchmarks.zig").Bench;
const Record = @import("benchmarks.zig").Record;
const controls = @import("controls.zig");
const debug_ui = @import("ui.zig").debug_ui;
const perf = @import("ui.zig").perf;
const hud = @import("ui.zig").hud;
const inventory_screen = @import("ui.zig").inventory_screen;
const menu_ui = @import("ui.zig").menu;
const widgets = @import("ui.zig").widgets;
const Font = @import("ui.zig").Font;
const CommandLine = @import("ui.zig").CommandLine;
const Banner = @import("ui.zig").Banner;
const controls_help = @import("ui.zig").controls_help;
const commands = @import("game.zig").commands;
const Save = @import("world.zig").Save;
const Game = @import("game.zig").Game;
const systems = @import("game.zig").systems;
const Inventory = @import("game.zig").Inventory;
const Orders = @import("game.zig").Orders;
const pathfind = @import("game.zig").pathfind;
const Blueprint = @import("game.zig").Blueprint;
const Settlements = @import("game.zig").Settlements;
const structures = @import("game.zig").structures;
const ItemId = @import("game.zig").ItemId;
const Entity = @import("game.zig").entities.Entity;
const Villager = @import("game.zig").entities.Villager;
const Mirrored = @import("game.zig").entities.Mirrored;
const game_input = @import("game.zig").input;
const net = @import("net.zig");
const math = @import("math.zig");
const vk = VulkanContext.vk;

const App = @This();

const log = std.log.scoped(.app);

const frames_in_flight = 2;
/// the smallest the mesh arena starts at
const min_arena_bytes = 64 << 20;
/// kept free of chunk meshes, for the distant terrain
const arena_reserve_quads = 512 * 1024;
/// frames between looks at how much memory there is
const memory_poll_frames = 60;
/// player physics rate
const physics_dt = 1.0 / 60.0;
comptime {
    // the host moves joined players by their steps, as long as these
    std.debug.assert(physics_dt == net.steps.dt);
}
/// how far away blocks can be broken or placed
const reach = Game.block_reach;
/// chunk columns around the player's that a physics step sees (world/Area.zig): past
/// where shades go away (Mobs.zig), so they all see the world the same in a replay
const step_area_radius = 3;
/// how quickly the player turns to where they walk in the third-person camera (1/s)
const turn_rate = 14.0;
/// where the skin worn is remembered, in saves/
const skin_file = "skin.txt";
/// The loading screen waits for the columns this many columns around the player's...
const loading_radius = 4;
/// ...but no longer than this, in seconds.
const loading_timeout_s = 10;
/// The camera moving more columns than this in a frame is a teleport (or a respawn),
/// which shows the loading screen if the terrain there isn't ready.
const teleport_columns = 4;

/// The loading screen, until the terrain around the player is ready.
const Loading = struct {
    start_ns: i128,
    progress: World.Progress,
};

const Frame = struct {
    cmd: vk.CommandBuffer,
    image_available: vk.Semaphore,
    in_flight: vk.Fence,
};

gpa: std.mem.Allocator,
io: std.Io,

window: *c.SDL_Window,
vulkan_library_loaded: bool,
assets: Assets,
settings: Settings,
sounds: Sounds,
bench: ?Bench,
/// `--record`: saves the frames of a scene, on its own clock and without input
record: ?Record,
/// `--record-input=<file>`: every physics step's input, for `zig build replay`
input_log: ?InputLog,

// Vulkan
ctx: VulkanContext,
swapchain: Swapchain,
/// the world's depth, at the scaled extent below 100% render scale
depth: DepthBuffer,
/// below 100% render scale: the world's color image, upscaled to the swapchain image
/// before the HUD and menus are drawn over it (SceneTarget.zig); null at 100%
scene: ?SceneTarget,
/// below 100% render scale: depth at the window's size, for what's drawn over the
/// upscaled world (the inventory's figure); null at 100%, where `depth` is used
ui_depth: ?DepthBuffer,
/// the render scale `depth`, `scene` and `pyramid` were made for
scene_scale: f32,
command_pool: vk.CommandPool,
/// the atlas of the texture pack worn (`menu.packName()`), one layer per tile
block_textures: Texture,
/// how the world is shaded with that pack (its pack.zon)
pack_style: texture_pack.Style,
/// the player skins of `skins`, one layer per slot
skin_texture: Texture,
voxel: VoxelPipeline,
/// GPU culling of the chunk draws, when the device has multi-draw indirect
cull: CullPipeline,
/// the last frame's depth, for occlusion culling
pyramid: DepthPyramid,
/// the view `pyramid` was drawn with; null when it holds no usable depth
cull_history: ?CullPipeline.History,
/// draws culled on the GPU, `frames_in_flight` frames old
cull_stats: CullPipeline.Stats,
sky_pipeline: SkyPipeline,
outline: OutlinePipeline,
/// lines over the world for the texture packs that ask for them (`pack_style`)
ink: InkPipeline,
overlay: OverlayPipeline,
/// the menus' font: the baked file, read in place, and its atlas on the GPU
font_file: []u8,
ui_font: Font,
font_texture: Texture,
ui_pipeline: UiPipeline,
/// with `-Dhot`, rebuilds the pipelines when new shaders are installed
shader_watch: AssetWatch.ShaderWatch,
/// with `-Dhot`, uploads the pack worn again when new files for it are installed
texture_watch: AssetWatch.TextureWatch,
/// with `-Dhot` (with `texture_watch`), what assets/skins looked like, and when to
/// look again: a skin fetched or changed is worn at once
skin_stamp: u64,
skin_poll_ns: i128,
gpu_timer: GpuTimer,
arena: MeshArena,
/// how far chunks are drawn, when the render distance asked for doesn't fit in memory
view_limit: ViewLimit,
/// the most the mesh arena may take, in bytes: `--mesh-budget`, to try out a small GPU,
/// or what it had when the GPU refused it more
mesh_budget: ?u64,
frames: [frames_in_flight]Frame,

// dvui
renderer: VkRenderer,
backend: SdlVkBackend,
win: dvui.Window,

// the world and the game
saves_dir: ?std.Io.Dir,
menu: menu_ui.State,
/// the keys and buttons of the game's actions, kept in saves/controls.zon
bindings: controls.Bindings,
/// the menus' input this frame, and what their widgets remember
ui_input: widgets.Input,
ui_memory: widgets.Memory,
/// whether SDL is sending text input events, for the menus' seed field
text_input_on: bool,
/// the command line (`/`) and the answers shown above the hotbar
command_line: CommandLine,
/// says when the mode, peaceful or flying changed
banner: Banner,
/// where the player's controls were last drawn; empty when they weren't
controls_rect: widgets.Rect,
/// the debug window's Go asked to be taken to the biome `/locate` finds
travel_pending: bool,
world: World,
lod: Lod,
/// how much loading a frame may do, from the hardware and what loading costs
load_speed: LoadSpeed,
/// the loading screen, after entering a world or a teleport; the player waits
loading: ?Loading,
/// the camera's chunk column last frame, to notice teleports; null outside a world
last_column: ?[2]i32,
game: Game,
/// at the player's eye, looking where they look, however the world is seen
camera: Camera,
/// the third-person camera with the free mouse
orbit: Orbit,
/// what is being dragged in blueprint mode
drag: ?Blueprint.Drag,
/// the shape drags fill
plan_shape: Blueprint.Shape,
/// what the mouse does in blueprint mode
plan_tool: PlanTool,
/// the building picked from the catalog, what it's made of, and how many quarters it's
/// turned. Not the building itself, whose drawing moves when new code is swapped in
plan_building: usize,
plan_material: structures.Material,
plan_turns: u2,
/// the block picked to plan with; the one in hand when null, or no longer carried
plan_item: ?ItemId,
/// where blueprint mode's controls and list were last drawn, and how far the list is
/// scrolled, in kinds of block
plan_column: hud.PlanColumn,
plan_scroll: f32,
/// the left button (or the break key) is held to break in it, not for the orders
breaking: bool,
/// what the last frame was drawn from: what the mouse points at is in its picture
view: Camera,
/// every player skin in use: the built-in one, the player's own, and the others'
skins: *skin.Library,
/// the player's walk, for their figure's swing, and where their feet were last frame
own_walk: figures.Walk,
own_feet: @Vector(3, f64),
/// in a joined game, how far the host's word last moved the player from where they were
/// predicted to be, drawn as an offset that fades so the view doesn't jump
net_correction: @Vector(3, f64),
/// what the host said happened to the player, for this frame's sounds
net_events: Game.TickEvents,
/// whether a world was picked; the title screen only shows the world, and never saves it
in_world: bool,
/// hosting the world for others on the LAN, or playing in someone else's (whose world
/// is never saved here)
session: ?*net.Session,
/// `--host` and `--join`: menu picks still to make, to try multiplayer quickly
autostart: Autostart,
last_save_ns: i128,
physics_time: f64,
target: ?raycast.Hit,

// the frame loop
frame_counter: u64,
needs_recreate: bool,
/// the one the window is in; `settings.display_mode` is the one asked for
display_mode: Settings.DisplayMode,
/// keys and buttons go to the game, rather than a screen, a menu or the debug windows.
/// The mouse is captured then, but stays free in the third-person camera (`setPlaying`)
playing: bool,
/// the presses waiting for the next physics step (game/input.zig)
actions: game_input.ActionQueue,
/// mouse position in window pixels, for the inventory screen and the third-person camera
mouse: [2]f32,
/// the floating inventory is minimized to its title bar
panel_minimized: bool = false,
/// from the floating inventory's corner to the mouse dragging it
panel_grab: ?[2]f32 = null,
/// whether a screen was open last frame
had_screen: bool = false,
last_frame_ns: i128,
frame_ms: f32,
/// the Performance window's graphs
perf_history: perf.History,
phases: perf.PhaseTimer,

/// Sets up SDL, Vulkan, dvui and the world in `self`, which must stay where it is
/// until `deinit`.
pub fn init(
    self: *App,
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *std.process.Environ.Map,
    args: *const Args,
) !void {
    self.gpa = gpa;
    self.io = io;

    if (!c.SDL_Init(c.SDL_INIT_VIDEO | c.SDL_INIT_AUDIO)) {
        log.err("SDL_Init failed: {s}", .{c.SDL_GetError()});
        return error.SdlInitFailed;
    }
    errdefer c.SDL_Quit();

    self.vulkan_library_loaded = loadVulkanLibrary(environ);
    errdefer if (self.vulkan_library_loaded) c.SDL_Vulkan_UnloadLibrary();

    self.assets = try Assets.init(io, gpa);
    errdefer self.assets.deinit();

    self.record = Record.fromArgs(args);
    self.input_log = if (args.record_input) |path| .{ .path = path, .out = .init(gpa) } else null;
    errdefer if (self.input_log) |*input_log| input_log.out.deinit();
    self.settings = .{};
    self.bench = if (args.bench) |spec| Bench.init(spec, &self.settings) else null;
    // the benchmark and recordings always start from fresh terrain, and don't save; so
    // does recording the input, so a replay can start from the same world
    self.saves_dir = if (self.bench == null and self.record == null and self.input_log == null)
        openSavesDir(io, gpa)
    else
        null;
    errdefer if (self.saves_dir) |dir| dir.close(io);
    // read before there's a window, which opens in the display mode chosen; the
    // benchmark and recordings are always windowed, at a size of their own
    var saved_graphics = loadGraphics(io, gpa, self.saves_dir);
    self.settings.display_mode = if (self.bench == null and self.record == null)
        saved_graphics.display_mode
    else
        .windowed;

    const window_size: [2]c_int = if (self.record != null) Record.window_size else .{ 1600, 900 };
    self.window = c.SDL_CreateWindow(
        "zig-vox-renderer",
        window_size[0],
        window_size[1],
        c.SDL_WINDOW_VULKAN | c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY |
            c.SDL_WINDOW_HIDDEN,
    ) orelse {
        log.err("SDL_CreateWindow failed: {s}", .{c.SDL_GetError()});
        return error.SdlWindowFailed;
    };
    errdefer c.SDL_DestroyWindow(self.window);
    self.applyDisplayMode();
    if (!c.SDL_ShowWindow(self.window)) {
        log.err("SDL_ShowWindow failed: {s}", .{c.SDL_GetError()});
        return error.SdlWindowFailed;
    }

    self.sounds = Sounds.init(gpa, self.settings.master_volume);
    errdefer self.sounds.deinit();

    self.mesh_budget = if (args.mesh_budget_mib) |size|
        @max(@as(u64, size) << 20, min_arena_bytes)
    else
        null;
    // for measuring: the benchmark reads no saved settings
    if (args.render_scale) |scale| self.settings.render_scale = scale;
    // after `--bench`, which turns VSync off
    if (args.vsync) self.settings.vsync = true;
    // recordings don't run in real time, so they needn't wait for the display
    if (self.record != null) self.settings.vsync = false;

    // Vulkan setup
    self.ctx = try VulkanContext.init(gpa, self.window);
    errdefer self.ctx.deinit();
    const device = self.ctx.device;

    const memory = VkRenderer.VkMemory.init(
        self.ctx.memory_properties,
        self.ctx.properties.limits.non_coherent_atom_size,
    ) orelse return error.NoCompatibleMemoryType;

    self.swapchain = try Swapchain.init(
        &self.ctx,
        windowExtent(self.window),
        self.settings.vsync,
        self.record != null,
    );
    errdefer self.swapchain.deinit();

    self.depth = try DepthBuffer.init(device, memory, self.swapchain.extent);
    errdefer self.depth.deinit();
    // made by the first frame when the settings ask for less than 100%
    self.scene = null;
    self.ui_depth = null;
    self.scene_scale = 1;

    self.command_pool = try device.createCommandPool(&.{
        .flags = .{ .reset_command_buffer = true },
        .queue_family_index = self.ctx.graphics_queue_index,
    }, null);
    errdefer device.destroyCommandPool(self.command_pool, null);

    const uploader = self.textureUploader(memory);
    self.menu = .{};
    self.menu.packs = self.assets.listPacks() catch |err| blk: {
        log.err("listing assets/{s} failed: {t}", .{ texture_pack.dir, err });
        break :blk &.{};
    };
    errdefer Assets.freeNames(gpa, self.menu.packs);
    self.menu.pack = loadPackChoice(io, self.saves_dir, self.menu.packs);
    self.block_textures, self.pack_style = try self.loadPack(uploader);
    errdefer self.block_textures.deinit();

    self.skins = try gpa.create(skin.Library);
    errdefer gpa.destroy(self.skins);
    self.skins.init();
    self.skin_texture = try Texture.initSkins(uploader, self.skins);
    errdefer self.skin_texture.deinit();

    self.voxel = try VoxelPipeline.init(
        device,
        memory,
        &self.assets,
        &self.block_textures,
        &self.skin_texture,
        self.swapchain.surface_format.format,
        DepthBuffer.format,
        frames_in_flight,
        self.ctx.multi_draw_indirect,
    );
    errdefer self.voxel.deinit();

    self.pyramid = try DepthPyramid.init(
        device,
        memory,
        &self.assets,
        &self.depth,
        self.swapchain.extent,
    );
    errdefer self.pyramid.deinit();
    self.cull = try CullPipeline.init(
        device,
        memory,
        &self.assets,
        &self.voxel,
        &self.pyramid,
        frames_in_flight,
    );
    errdefer self.cull.deinit();
    self.cull_history = null;
    self.cull_stats = .{};

    self.sky_pipeline = try SkyPipeline.init(
        device,
        &self.assets,
        &self.voxel,
        self.swapchain.surface_format.format,
        DepthBuffer.format,
    );
    errdefer self.sky_pipeline.deinit();

    self.outline = try OutlinePipeline.init(
        device,
        &self.assets,
        &self.voxel,
        self.swapchain.surface_format.format,
        DepthBuffer.format,
    );
    errdefer self.outline.deinit();

    self.ink = try InkPipeline.init(
        device,
        &self.assets,
        &self.depth,
        self.swapchain.surface_format.format,
    );
    errdefer self.ink.deinit();

    self.overlay = try OverlayPipeline.init(
        device,
        memory,
        &self.assets,
        &self.voxel,
        self.swapchain.surface_format.format,
        DepthBuffer.format,
        frames_in_flight,
    );
    errdefer self.overlay.deinit();

    self.font_file = try self.assets.read("fonts/ui.font");
    errdefer gpa.free(self.font_file);
    self.ui_font = Font.parse(self.font_file) catch |err| {
        log.err("assets/fonts/ui.font is not a baked font: {t}", .{err});
        return err;
    };
    self.font_texture = try Texture.initR8(
        uploader,
        self.ui_font.atlas,
        self.ui_font.header.atlas_width,
        self.ui_font.header.atlas_height,
    );
    errdefer self.font_texture.deinit();
    self.ui_pipeline = try UiPipeline.init(
        device,
        memory,
        &self.assets,
        &self.font_texture,
        self.swapchain.surface_format.format,
        DepthBuffer.format,
        frames_in_flight,
    );
    errdefer self.ui_pipeline.deinit();
    self.shader_watch = .init(&self.assets, "shaders");
    self.texture_watch = .{};
    self.watchPack();
    self.skin_poll_ns = 0;

    self.gpu_timer = try GpuTimer.init(&self.ctx, frames_in_flight);
    errdefer self.gpu_timer.deinit();

    // the command buffers go with the pool; the semaphores and fences need destroying
    var frames_made: usize = 0;
    errdefer for (self.frames[0..frames_made]) |frame| destroyFrame(device, frame);
    for (&self.frames) |*frame| {
        try device.allocateCommandBuffers(&.{
            .command_pool = self.command_pool,
            .level = .primary,
            .command_buffer_count = 1,
        }, @ptrCast(&frame.cmd));
        frame.image_available = try device.createSemaphore(&.{}, null);
        errdefer device.destroySemaphore(frame.image_available, null);
        frame.in_flight = try device.createFence(&.{ .flags = .{ .signaled = true } }, null);
        frames_made += 1;
    }

    // dvui setup; it draws in the same rendering scope as the world, so it must know the depth format
    self.renderer = try VkRenderer.init(gpa, .{
        .dev = device,
        .gpu_allocator = .{ .builtin = memory },
        .render_pass = .{ .dynamic = .{ .info = .{
            .view_mask = 0,
            .color_attachment_count = 1,
            .p_color_attachment_formats = &.{self.swapchain.surface_format.format},
            .depth_attachment_format = DepthBuffer.format,
            .stencil_attachment_format = .undefined,
        } } },
        .graphics_queue_family_index = self.ctx.graphics_queue_index,
        .max_frames_in_flight = frames_in_flight,
    });
    errdefer self.renderer.deinit();

    self.backend = SdlVkBackend.init(io, self.window, &self.renderer);
    errdefer self.backend.deinit();

    self.win = try dvui.Window.init(@src(), gpa, self.backend.backend(), .{});
    errdefer self.win.deinit();

    // the title screen first (not for the benchmark), over the world played last
    self.menu.screen = if (!self.worldOnly()) .title else null;
    self.menu.worlds = listWorlds(io, gpa, self.saves_dir);
    errdefer gpa.free(self.menu.worlds);
    self.menu.new_seed = menu_ui.seedFrom(self.backend.nanoTime());
    self.bindings = loadControls(io, gpa, self.saves_dir);
    // the first frame remakes the swapchain if VSync or the render scale differ; the
    // benchmark and recordings keep the settings their arguments gave
    if (self.bench == null and self.record == null) {
        // the one the window could open in
        saved_graphics.display_mode = self.settings.display_mode;
        self.settings.applyGraphics(saved_graphics);
    } else {
        // and are seen from the player's eye
        self.settings.camera_view = .first;
    }
    self.menu.skins = self.assets.listSkins() catch |err| blk: {
        log.err("listing assets/skins failed: {t}", .{err});
        break :blk &.{};
    };
    errdefer Assets.freeNames(gpa, self.menu.skins);
    self.menu.skin = loadSkinChoice(io, self.saves_dir, self.menu.skins);
    self.session = null;
    self.applySkin();
    self.skin_stamp = self.skinStamp();
    if (self.menu.worlds.len > 0) self.settings.seed = self.menu.worlds[0].seed;

    // sized for the render distance; it grows when that isn't enough
    self.view_limit = .init(self.machine(0), self.settings.render_distance);
    self.arena = try MeshArena.init(
        gpa,
        device,
        memory,
        self.arenaQuads(),
        frames_in_flight,
    );
    errdefer self.arena.deinit();
    self.arena.reserve = arena_reserve_quads;
    self.logViewLimit();

    self.world = try World.init(gpa, io, self.settings.seed);
    errdefer self.world.deinit();
    self.world.startWorkers(World.defaultWorkerCount());
    if (self.saves_dir) |dir| self.world.openSave(dir) catch |err| log.err(
        "opening the saved world failed: {t}; edits won't be saved",
        .{err},
    );
    self.lod = try Lod.init(gpa, io);
    errdefer self.lod.deinit();
    self.load_speed = .init(self.loadTier(args.load_tier));
    if (self.bench) |*b| b.setTarget(args.target_fps, self.load_speed.tier);
    self.loading = null;
    self.last_column = null;
    self.lod.startWorkers(LoadSpeed.lodWorkers(self.load_speed.tier));

    // stand on the terrain at the origin; the benchmark flies high above it instead
    self.game = try Game.init(gpa, spawnPoint(&self.world));
    errdefer self.game.deinit();
    self.camera = .{ .position = self.game.body().eye(1) };
    if (self.worldOnly()) {
        self.game.seedRandom(self.world.terrain.seed);
        self.game.setMode(.creative);
        const player = self.game.body();
        player.* = .init(self.game.spawn + @Vector(3, f64){ 0, 40, 0 });
        player.setFlying(true);
        self.camera.position = player.eye(1);
    } else {
        restorePlayer(&self.world, &self.camera, &self.settings, &self.game);
    }
    if (self.record) |record| {
        self.game.setPeaceful(true);
        if (record.scene == .fly) self.liftOverMountains();
        if (record.scene == .title) {
            const player = self.game.body();
            player.* = .init(self.game.spawn + @Vector(3, f64){ 0, Record.title_height, 0 });
            self.camera.position = player.eye(1);
        }
    }
    self.in_world = self.worldOnly();
    self.autostart = .none;
    self.orbit = .{};
    self.game.orders().* = .{};
    self.drag = null;
    self.plan_item = null;
    self.plan_shape = .rectangle;
    self.plan_tool = .place;
    self.plan_building = 0;
    self.plan_material = .timber;
    self.plan_turns = 0;
    self.plan_column = .{};
    self.plan_scroll = 0;
    self.breaking = false;
    self.view = self.camera;
    self.own_walk = .{};
    self.own_feet = self.game.bodyConst().motion.position;
    self.net_correction = @splat(0);
    self.net_events = .{};
    if (self.bench == null and self.record == null) {
        // `--join` wins over `--host`
        if (args.host) self.autostart = .host_play;
        if (args.join) |address| {
            const n = @min(address.len, self.menu.address_buf.len);
            @memcpy(self.menu.address_buf[0..n], address[0..n]);
            self.menu.address_len = n;
            self.menu.screen = .join;
            self.autostart = .join;
        }
        if (args.name) |name| {
            const n = @min(name.len, self.menu.name_buf.len);
            @memcpy(self.menu.name_buf[0..n], name[0..n]);
            self.menu.name_len = n;
        }
    }

    // the frame loop
    self.physics_time = 0;
    self.target = null;
    self.frame_counter = 0;
    self.needs_recreate = false;
    self.playing = false;
    self.actions = .{};
    self.mouse = .{ 0, 0 };
    self.ui_input = .{};
    self.ui_memory = .{};
    self.text_input_on = false;
    self.command_line = .{};
    self.banner = .init(gpa);
    self.controls_rect = no_rect;
    self.travel_pending = false;
    self.frame_ms = 0;
    self.perf_history = .{};
    self.last_save_ns = self.backend.nanoTime();
    self.last_frame_ns = self.backend.nanoTime();
    self.phases = .init(self.last_frame_ns);
}

/// Sizes the world's depth, its depth pyramid and, below 100% `scale`, its color image
/// to the swapchain's extent times `scale`. The GPU must be idle.
fn resizeTargets(self: *App, scale: f32) !void {
    const device = self.ctx.device;
    const window = self.swapchain.extent;
    const scaled = scale < 1;
    const extent = if (scaled) SceneTarget.scaledExtent(window, scale) else window;
    if (self.scene) |*target| target.deinit();
    if (self.ui_depth) |*d| d.deinit();
    self.scene = null;
    self.ui_depth = null;
    try self.depth.recreate(extent);
    self.ink.setDepth(&self.depth);
    try self.pyramid.recreate(&self.depth, extent);
    self.cull.setPyramid(&self.pyramid);
    if (scaled) {
        const memory = self.depth.memory_types;
        self.scene = try SceneTarget.init(
            device,
            memory,
            self.swapchain.surface_format.format,
            extent,
        );
        self.ui_depth = try DepthBuffer.init(device, memory, window);
    }
    self.scene_scale = scale;
}

/// Saves the world (if one was picked) and frees everything, in the reverse order of `init`.
pub fn deinit(self: *App) void {
    const device = self.ctx.device;
    // wait for the GPU before anything is destroyed
    device.deviceWaitIdle() catch {};
    if (self.record) |*record| record.deinit();
    if (self.input_log) |*input_log| input_log.finish(self.io, &self.game);
    // saved again on the way out, and every `autosave_interval_ns`
    if (self.in_world and self.savesLocally()) saveGame(
        &self.world,
        &self.camera,
        &self.settings,
        &self.game,
    );
    // tells the other players
    if (self.session) |session| {
        session.release(&self.world, &self.game);
        session.destroy();
    }

    self.banner.deinit();
    self.game.deinit();
    self.lod.deinit();
    self.world.deinit();
    self.gpa.free(self.menu.worlds);
    Assets.freeNames(self.gpa, self.menu.skins);
    Assets.freeNames(self.gpa, self.menu.packs);
    // the game may close with the Graphics screen open
    saveGraphics(self.io, self.gpa, self.saves_dir, &self.settings);
    if (self.saves_dir) |dir| dir.close(self.io);

    self.win.deinit();
    self.backend.deinit();
    self.renderer.deinit();

    for (self.frames) |frame| destroyFrame(device, frame);
    self.arena.deinit();
    self.gpu_timer.deinit();
    self.ui_pipeline.deinit();
    self.font_texture.deinit();
    self.gpa.free(self.font_file);
    self.overlay.deinit();
    self.ink.deinit();
    self.outline.deinit();
    self.sky_pipeline.deinit();
    self.cull.deinit();
    self.pyramid.deinit();
    self.voxel.deinit();
    self.skin_texture.deinit();
    self.gpa.destroy(self.skins);
    self.block_textures.deinit();
    device.destroyCommandPool(self.command_pool, null);
    if (self.scene) |*target| target.deinit();
    if (self.ui_depth) |*d| d.deinit();
    self.depth.deinit();
    self.swapchain.deinit();
    self.ctx.deinit();

    self.sounds.deinit();
    c.SDL_DestroyWindow(self.window);
    self.assets.deinit();
    if (self.vulkan_library_loaded) c.SDL_Vulkan_UnloadLibrary();
    c.SDL_Quit();
    self.* = undefined;
}

/// Hot reload: called on the running code just before the host swaps in a new build.
/// The world's workers run this build's code, so they stop until `reloaded`.
pub fn beforeReload(self: *App) void {
    // its timer points at this build's code
    self.banner.clear();
    self.world.stopWorkers();
    self.lod.stopWorkers();
    // the network's receive task too: the host joins every thread before the swap
    if (self.session) |session| session.suspendTasks();
}

/// Hot reload: called on the new build right after the swap, or on the running one
/// again when the swap failed. The new build's globals start out at their initial
/// values and the state still holds the old build's function pointers, so this points
/// them at this build.
pub fn reloaded(self: *App) void {
    // set by `SdlVkBackend.init`
    dvui.io = self.io;
    self.win.backend = self.backend.backend();
    self.world.reloaded();
    self.world.startWorkers(World.defaultWorkerCount());
    self.lod.reloaded();
    self.lod.startWorkers(LoadSpeed.lodWorkers(self.load_speed.tier));
    if (self.session) |session| session.resumeTasks();
    log.info("game code reloaded", .{});
    // shaders that `zig build game -Dhot` recompiled along with the code
    if (self.shader_watch.check(&self.assets)) |hash| self.reloadShaders(hash);
    // textures that `zig build game -Dhot` installed along with the code (the new code
    // may also have a different number of block tiles)
    if (self.texture_watch.check(&self.assets)) |hash| self.reloadTextures(hash);
}

/// Hot reload: rebuilds every pipeline from the shaders now installed, whose hash is
/// `hash`. A pipeline whose new shaders don't build keeps its old ones.
fn reloadShaders(self: *App, hash: u64) void {
    self.ctx.device.deviceWaitIdle() catch |err| {
        log.err("shader reload: waiting for the GPU failed: {t}", .{err});
        return;
    };
    const color_format = self.swapchain.surface_format.format;
    const assets = &self.assets;
    var failed = false;
    inline for (.{
        "voxel",
        "cull",
        "pyramid",
        "sky_pipeline",
        "outline",
        "ink",
        "overlay",
        "ui_pipeline",
    }) |field| {
        @field(self, field).reloadShaders(assets, color_format, DepthBuffer.format) catch |err| {
            log.err("shader reload failed for {s}: {t}; keeping its old shaders", .{ field, err });
            failed = true;
        };
    }
    self.shader_watch.loaded(hash);
    if (!failed) log.info("shaders reloaded", .{});
}

/// Hot reload: uploads the pack worn again from the files now installed, whose hash is
/// `hash`. If the new files don't load, the old pack stays.
fn reloadTextures(self: *App, hash: u64) void {
    // a pack added meanwhile
    self.refreshPacks();
    if (self.swapPack()) log.info("textures reloaded", .{});
    // a skin fetched or changed meanwhile
    self.refreshSkins();
    self.texture_watch.loaded(hash);
}

/// Wears the texture pack picked in the menus (`menu.pack`) from now on, and saves the
/// choice. A pack that doesn't load falls back to the classic one.
fn applyTexturePack(self: *App) void {
    savePackChoice(self.io, self.saves_dir, self.menu.packName());
    if (self.swapPack()) {
        log.info("wearing texture pack {s}", .{self.menu.packName() orelse "(none)"});
    }
    self.watchPack();
}

/// Lists assets/textures/packs again (for a `-Dhot` build that added one), keeping the
/// pack worn picked.
fn refreshPacks(self: *App) void {
    const names = self.assets.listPacks() catch |err| {
        log.err("listing assets/{s} failed: {t}", .{ texture_pack.dir, err });
        return;
    };
    var index: usize = 0;
    if (self.menu.packName()) |worn| {
        for (names, 0..) |name, i| if (std.mem.eql(u8, name, worn)) {
            index = i;
        };
    }
    Assets.freeNames(self.gpa, self.menu.packs);
    self.menu.packs = names;
    self.menu.pack = index;
}

/// Points `texture_watch` at the pack worn.
fn watchPack(self: *App) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const name = self.menu.packName() orelse texture_pack.default_name;
    const dir = std.fmt.bufPrint(&buf, texture_pack.dir ++ "/{s}", .{name}) catch return;
    self.texture_watch.watch(&self.assets, dir);
}

/// Uploads the pack worn and puts it in place of the running one; returns whether it
/// did. Waits for the GPU, which is rare enough: a pack picked or reinstalled.
fn swapPack(self: *App) bool {
    self.ctx.device.deviceWaitIdle() catch |err| {
        log.err("texture upload: waiting for the GPU failed: {t}", .{err});
        return false;
    };
    const memory = VkRenderer.VkMemory.init(
        self.ctx.memory_properties,
        self.ctx.properties.limits.non_coherent_atom_size,
    ) orelse {
        log.err("texture upload: no compatible memory type", .{});
        return false;
    };
    var new, const style = self.loadPack(self.textureUploader(memory)) catch |err| {
        log.err("loading the texture pack failed: {t}; keeping the old one", .{err});
        return false;
    };
    std.mem.swap(Texture, &self.block_textures, &new);
    self.pack_style = style;
    self.voxel.setTextures(&self.block_textures, &self.skin_texture);
    // the replaced textures, now unused
    new.deinit();
    return true;
}

/// The atlas and style of the pack worn (`menu.pack`); the classic pack when it
/// doesn't load.
fn loadPack(self: *const App, uploader: Texture.Uploader) !struct { Texture, texture_pack.Style } {
    const name = self.menu.packName() orelse texture_pack.default_name;
    if (loadBlockTextures(&self.assets, uploader, name)) |pack| return pack else |err| {
        if (std.mem.eql(u8, name, texture_pack.default_name)) return err;
        log.err("texture pack {s} doesn't load: {t}; wearing {s}", .{
            name,
            err,
            texture_pack.default_name,
        });
        return loadBlockTextures(&self.assets, uploader, texture_pack.default_name);
    }
}

/// Reads `skin.Skin`s from PNGs for `Session.updateSkins`.
const SkinDecoder = struct {
    pub fn decode(png: []const u8) !skin.Skin {
        return Texture.decodeSkin(png, null);
    }
};

/// The skin in `slot`, to draw a figure in.
fn figure(self: *const App, slot: u32) figures.Figure {
    return .{
        .slot = slot,
        .model = self.skins.skins[slot].model,
        .shell = &self.skins.shells[slot],
    };
}

/// Wears the skin picked in the menus (`menu.skin`): reads its PNG from assets/skins,
/// puts it in `skin.own_slot` and passes it to the other players. One that doesn't
/// load is logged and the built-in skin worn instead.
fn applySkin(self: *App) void {
    const gpa = self.gpa;
    var png: []u8 = &.{};
    defer gpa.free(png);
    var worn = skin.default();
    if (self.menu.skinName()) |name| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "skins/{s}.png", .{name}) catch "";
        if (self.assets.read(path)) |bytes| {
            png = bytes;
            if (Texture.decodeSkin(bytes, skin.modelFromName(name))) |decoded| {
                worn = decoded;
                log.info("wearing skin {s} ({t} arms)", .{ name, decoded.model });
            } else |err| {
                log.err("assets/{s} isn't a skin that loads: {t}", .{ path, err });
            }
        } else |_| {}
    }
    self.skins.set(skin.own_slot, worn);
    if (self.session) |session| session.setSkin(png) catch |err| {
        log.err("passing on the skin failed: {t}", .{err});
    };
}

/// Lists assets/skins again (after a texture reload: one may have been fetched), keeps
/// wearing the same skin if it's still there, and reads it again.
fn refreshSkins(self: *App) void {
    const names = self.assets.listSkins() catch |err| {
        log.err("listing assets/skins failed: {t}", .{err});
        return;
    };
    var index: usize = 0;
    if (self.menu.skinName()) |worn| {
        for (names, 1..) |name, i| if (std.mem.eql(u8, name, worn)) {
            index = i;
        };
    }
    Assets.freeNames(self.gpa, self.menu.skins);
    self.menu.skins = names;
    self.menu.skin = index;
    self.applySkin();
}

/// What assets/skins holds, as a hash of its skins' names, sizes and times, for the
/// `-Dhot` watch.
fn skinStamp(self: *const App) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    const names = self.assets.listSkins() catch return 0;
    defer Assets.freeNames(self.gpa, names);
    for (names) |name| {
        hasher.update(name);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "skins/{s}.png", .{name}) catch continue;
        const st = self.assets.stat(path) catch continue;
        hasher.update(std.mem.asBytes(&st.mtime));
        hasher.update(std.mem.asBytes(&st.size));
    }
    return hasher.final();
}

/// Uploads the skins again once some changed. Waits for the GPU, which is rare
/// enough: a player joins or changes skin.
fn uploadSkins(self: *App) void {
    self.ctx.device.deviceWaitIdle() catch |err| {
        log.err("skin upload: waiting for the GPU failed: {t}", .{err});
        return;
    };
    const memory = VkRenderer.VkMemory.init(
        self.ctx.memory_properties,
        self.ctx.properties.limits.non_coherent_atom_size,
    ) orelse {
        log.err("skin upload: no compatible memory type", .{});
        return;
    };
    self.skin_texture.updateSkins(self.textureUploader(memory), self.skins) catch |err| {
        log.err("uploading the skins failed: {t}", .{err});
        // not again every frame
        self.skins.dirty = .empty;
    };
}

/// The camera drawn from: the player's eye in first person.
fn viewCamera(self: *const App) Camera {
    return switch (self.settings.camera_view) {
        .first => self.camera,
        .behind => FirstPerson.outside(&self.world, self.camera, .behind),
        .front => FirstPerson.outside(&self.world, self.camera, .front),
        .orbit => self.orbit.camera(),
    };
}

/// Whether the third-person camera and its free mouse steer the player now. The
/// benchmarks and recordings steer them on their own.
fn orbiting(self: *const App) bool {
    return self.settings.camera_view == .orbit and !self.worldOnly() and self.record == null;
}

/// Whether an unlocked camera may be away from the player.
fn panning(self: *const App) bool {
    return self.orbiting() and !self.orbit.locked and self.in_world;
}

/// Where the terrain loads around: the player, or what an unlocked camera looks at.
fn streamCenter(self: *const App) @Vector(3, f64) {
    return if (self.panning()) self.orbit.focus else self.camera.position;
}

/// What isn't drawn because it hides the player.
fn cutaway(self: *const App) Cutaway {
    if (!self.orbiting() or !self.in_world) return .{};
    var cut = self.orbit.cutaway();
    const at = @floor(self.orbit.focus);
    const packed_light = self.world.getLight(
        @intFromFloat(at[0]),
        @intFromFloat(at[1]),
        @intFromFloat(at[2]),
    );
    if (packed_light) |both| cut.deep = lighting.level(both, .sky) == 0;
    return cut;
}

/// The world as the third-person camera shows it, for what the mouse points at.
fn seenWorld(self: *const App) Seen {
    return .{ .inner = &self.world, .cut = self.cutaway() };
}

const Seen = Cutaway.View(*const World);

/// What the mouse points at in the last frame's picture.
const Pointed = struct {
    /// the spot on it, just inside a block; far away in that direction with nothing there
    point: @Vector(3, f64),
    /// the block, unless a shade is in front of it
    hit: ?raycast.Hit,
};

/// The direction from the last frame's camera through the mouse.
fn mouseRay(self: *const App) math.Vec3 {
    const ext = windowExtent(self.window);
    const w: f32 = @floatFromInt(@max(ext.width, 1));
    const h: f32 = @floatFromInt(@max(ext.height, 1));
    return self.view.ray(
        2 * self.mouse[0] / w - 1,
        2 * self.mouse[1] / h - 1,
        self.settings.fov_deg,
        w / h,
    );
}

fn pointed(self: *const App) Pointed {
    const from = self.view.position;
    const dir = self.mouseRay();
    var hit = raycast.cast(self.seenWorld(), from, dir, Orbit.pick_reach);
    // from inside a hill, there is only rock
    if (hit != null and std.meta.eql(hit.?.normal, .{ 0, 0, 0 })) hit = null;
    const block_distance = if (hit) |found| found.distance else Orbit.pick_reach;
    if (self.game.mobAt(from, dir, block_distance)) |mob| return .{
        .point = from + @as(@Vector(3, f64), @floatCast(math.scale(dir, mob.distance))),
        .hit = null,
    };
    // breaking goes past villagers; anything else is with them
    if (self.orbit.mode != .normal) if (self.game.villagerAt(from, dir, block_distance)) |who| return .{
        .point = from + @as(@Vector(3, f64), @floatCast(math.scale(dir, who.distance + 0.2))),
        .hit = null,
    };
    var point = from + @as(@Vector(3, f64), @floatCast(math.scale(dir, block_distance)));
    // a little inside, so looking at it from elsewhere hits the block
    if (hit) |found| inline for (0..3) |i| {
        point[i] -= @as(f64, @floatFromInt(found.normal[i])) * 0.01;
    };
    return .{ .point = point, .hit = hit };
}

/// A free block the mouse points at, to put something in.
const Spot = struct { cell: [3]i32, normal: [3]i32, against: bool };

/// The block in front of the face pointed at in `world`: the world, or it with the
/// blocks still to place (`Orders.Overlay`) or planned (`Blueprint.Overlay`).
fn pointedSpot(self: *const App, world: anytype) ?Spot {
    const hit = raycast.cast(world, self.view.position, self.mouseRay(), Orbit.pick_reach) orelse
        return null;
    // a block right in front of the camera would hide everything
    if (std.meta.eql(hit.normal, .{ 0, 0, 0 }) or hit.distance < 2) return null;
    // grass and flowers in the world make way
    const there = self.world.getBlock(hit.block[0], hit.block[1], hit.block[2]);
    const plant = hit.id.isPlant() and there == hit.id;
    return .{
        .cell = if (plant) hit.block else hit.adjacent(),
        .normal = hit.normal,
        .against = !plant,
    };
}

fn queuedSpot(self: *const App) ?Spot {
    const overlay: Orders.Overlay(Seen) = .{ .world = self.seenWorld(), .orders = self.game.ordersConst() };
    return self.pointedSpot(overlay);
}

fn plannedSpot(self: *const App) ?Spot {
    return self.pointedSpot(self.withBlueprint(true));
}

/// The world as it is shown, with the plan in it; with `cleared`, without the blocks to dig.
fn withBlueprint(self: *const App, cleared: bool) Blueprint.Overlay(Seen) {
    return .{
        .world = self.seenWorld(),
        .game = &self.game,
        .cleared = cleared,
    };
}

/// The block pointed at that could be marked to be dug, past those that are already.
fn pointedClear(self: *const App) ?raycast.Hit {
    const hit = raycast.cast(
        self.withBlueprint(true),
        self.view.position,
        self.mouseRay(),
        Orbit.pick_reach,
    ) orelse return null;
    return if (std.meta.eql(hit.normal, .{ 0, 0, 0 })) null else hit;
}

/// The block of the plan pointed at.
fn pointedPlan(self: *const App) ?raycast.Hit {
    const hit = raycast.cast(
        self.withBlueprint(false),
        self.view.position,
        self.mouseRay(),
        Orbit.pick_reach,
    ) orelse return null;
    return if (self.game.blueprint.get(hit.block) != null) hit else null;
}

/// The block to outline: in the third-person camera, what a click would break, or where
/// it would put a block; when placing with Shift (for the orders) or in blueprint mode,
/// however far.
fn outlinedCell(self: *const App) ?[3]i32 {
    if (self.orbiting() and self.controls_rect.contains(self.mouse)) return null;
    if (self.screenFloats()) return null;
    if (self.orbiting()) switch (self.orbit.mode) {
        .blueprint => {
            if (self.drag != null or self.plan_column.contains(self.mouse)) return null;
            if (modHeld(c.SDL_KMOD_CTRL)) return if (self.pointedPlan()) |hit| hit.block else null;
            return switch (self.plan_tool) {
                .clear => if (self.pointedClear()) |hit| hit.block else null,
                .place, .copy => if (self.plannedSpot()) |spot| spot.cell else null,
                // the copy or building itself shows
                .stamp, .building => null,
            };
        },
        .build => if (modHeld(c.SDL_KMOD_SHIFT)) {
            return if (self.queuedSpot()) |spot| spot.cell else null;
        },
        // `drawOrders` marks it
        .normal => if (modHeld(c.SDL_KMOD_SHIFT)) return null,
        .settlement => return null,
    };
    const hit = self.target orelse return null;
    return if (self.orbiting() and self.orbit.mode == .build) self.game.useCell(hit) else hit.block;
}

fn modHeld(mod: c.SDL_Keymod) bool {
    return c.SDL_GetModState() & mod != 0;
}

/// Adds an order for the player, or says there is no room.
fn order(self: *App, new: Orders.Order) void {
    if (self.game.ordersConst().len == Orders.capacity) {
        self.command_line.say("The player has enough to do", self.backend.nanoTime());
        return;
    }
    // one that is there already is left out
    _ = self.game.orders().add(new);
}

/// The player stops what they were told to do, and building the blueprint.
fn clearOrders(self: *App) void {
    if (self.game.ordersConst().digging() and self.game.seat().break_held) self.queue(.break_stop);
    self.game.orders().clear(&self.game);
    self.game.blueprint.building = false;
}

/// The right button in the third-person camera: the player walks to the block pointed
/// at, with Shift after what they were told before. Flying, they hover there.
fn orbitWalk(self: *App) void {
    const hit = self.pointed().hit orelse return;
    if (!modHeld(c.SDL_KMOD_SHIFT)) self.clearOrders();
    const cell = if (hit.id.isSolid()) hit.adjacent() else hit.block;
    self.order(.{ .walk = if (self.game.bodyConst().flying)
        pathfind.roomAt(&self.world, cell)
    else
        Orders.groundUnder(&self.world, cell) });
}

/// The left button in the third-person camera: breaks, places or plans, by its mode;
/// with Shift, the player goes there and does it after what they were told before.
fn orbitUse(self: *App) void {
    const shift = modHeld(c.SDL_KMOD_SHIFT);
    if (self.orbit.mode == .blueprint) return self.startDrag();
    if (self.orbit.mode == .settlement) return self.switchJob();
    if (shift) switch (self.orbit.mode) {
        .normal => if (self.pointed().hit) |hit| self.order(.{ .dig = hit.block }),
        .build => {
            const item = self.heldBlock() orelse return;
            const spot = self.queuedSpot() orelse return;
            self.order(.{ .place = .{ .cell = spot.cell, .item = item } });
        },
        .blueprint, .settlement => unreachable,
    } else {
        self.clearOrders();
        if (self.orbit.leftClick()) |command| self.queue(command);
        self.breaking = self.orbit.mode == .normal;
    }
}

/// The villager the mouse points at.
fn pointedVillager(self: *const App) ?Entity {
    const from = self.view.position;
    const dir = self.mouseRay();
    const hit = raycast.cast(self.seenWorld(), from, dir, Orbit.pick_reach);
    const who = self.game.villagerAt(from, dir, if (hit) |found| found.distance else Orbit.pick_reach) orelse
        return null;
    return who.entity;
}

/// A press in settlement mode: the villager pointed at goes on to the next job.
fn switchJob(self: *App) void {
    const who = self.pointedVillager() orelse return;
    const own = self.game.registry.get(Villager, who);
    var buf: [96]u8 = undefined;
    const text = if (own.home == null)
        std.fmt.bufPrint(&buf, "{s} lives in no settlement: give them food to come along", .{own.name()})
    else if (own.following)
        std.fmt.bufPrint(&buf, "{s} isn't home yet", .{own.name()})
    else
        std.fmt.bufPrint(&buf, "{s} {s}", .{ own.name(), own.job.next().about() });
    self.command_line.say(text catch return, self.backend.nanoTime());
    // replays know nothing of the plan they would build
    if (self.input_log != null or own.home == null or own.following) return;
    // in a joined game, the host knows them by its own entity
    const known_as = if (self.game.registry.tryGet(Mirrored, who)) |mirrored| mirrored.id else who;
    self.queue(.{ .set_job = .{ .villager = known_as, .job = own.job.next() } });
}

/// The left button (or the break key) is up again in the third-person camera.
fn orbitRelease(self: *App) void {
    if (self.breaking) self.queue(.break_stop);
    self.breaking = false;
    const drag = self.drag orelse return;
    self.drag = null;
    self.applyDrag(drag) catch |err| log.err("planning failed: {t}", .{err});
}

fn applyDrag(self: *App, drag: Blueprint.Drag) !void {
    const plan = &self.game.blueprint;
    if (drag.does != .copy) {
        if (!try plan.apply(&self.game.registry, &self.world, drag)) self.sayFull();
    } else if (try plan.copyFrom(&self.game.registry, &self.world, drag)) {
        self.plan_tool = .stamp;
    } else {
        self.command_line.say("Nothing to copy there, or too much", self.backend.nanoTime());
    }
}

/// What the mouse does in blueprint mode, but for Ctrl, which takes blocks off the plan.
const PlanTool = enum {
    place,
    /// a drag marks blocks to dig
    clear,
    /// a drag copies what is planned or built there
    copy,
    /// a click plans the copy
    stamp,
    /// a click plans the building picked from the catalog
    building,
};

/// The key for copying: selects what to copy, then plans the last copy again, then goes
/// back to placing blocks.
fn nextCopyTool(self: *App) void {
    self.drag = null;
    self.plan_tool = switch (self.plan_tool) {
        .copy => if (self.game.blueprint.copy.parts.items.len > 0) .stamp else .place,
        .stamp => .place,
        else => .copy,
    };
}

/// Where a click would plan the copy: its lowest corner.
fn stampCorner(self: *const App) ?[3]i32 {
    if (self.controls_rect.contains(self.mouse) or self.plan_column.contains(self.mouse)) return null;
    const spot = self.plannedSpot() orelse return null;
    return self.game.blueprint.copy.cornerAt(spot.cell);
}

fn planBuilding(self: *const App) structures.Building {
    return .{
        // new code may come with fewer
        .structure = &structures.catalog[@min(self.plan_building, structures.catalog.len - 1)],
        .material = self.plan_material,
        .turns = self.plan_turns,
    };
}

/// The block over the ground where a click would plan the building: pointing at a hearth,
/// that of the hearth, so that a square goes around it. What is planned
/// doesn't count, so that a building doesn't end up on top of the one just planned.
fn buildingSpot(self: *const App) ?[3]i32 {
    if (self.controls_rect.contains(self.mouse) or self.plan_column.contains(self.mouse)) return null;
    const spot = self.pointedSpot(self.seenWorld()) orelse return null;
    if (spot.against) {
        const hit: [3]i32 = @as(@Vector(3, i32), spot.cell) - @as(@Vector(3, i32), spot.normal);
        if (self.world.getBlock(hit[0], hit[1], hit[2]) == .hearth) return hit;
    }
    return pathfind.groundUnder(&self.world, spot.cell);
}

/// Picks the building under the mouse in the catalog, if that is open.
fn pickBuilding(self: *App) void {
    if (self.orbit.mode != .blueprint or self.plan_tool != .building) return;
    const n = structures.catalog.len;
    self.plan_building = hud.helpLineAt(self.controls_rect, n, self.mouse) orelse return;
}

/// Plans the building picked where the mouse points, and says what is wrong with that.
fn placeBuilding(self: *App) void {
    const cell = self.buildingSpot() orelse return;
    const building = self.planBuilding();
    const went = self.game.blueprint.planBuilding(
        &self.game.registry,
        &self.world,
        building,
        building.cornerAt(cell),
    ) catch |err| return log.err("planning failed: {t}", .{err});
    const now = self.backend.nanoTime();
    switch (went) {
        .planned => {},
        .partly_off_land => self.command_line.say(
            "Some of it is on no settlement's land, where builders don't build",
            now,
        ),
        .full => self.command_line.say("The blueprint has no room for all of it", now),
        .not_loaded => self.command_line.say("Too far away to plan it there", now),
    }
}

fn sayFull(self: *App) void {
    self.command_line.say("The blueprint is full", self.backend.nanoTime());
}

/// A press in blueprint mode: picks a block from the palette, or starts dragging blocks
/// onto the plan, or off it with Ctrl.
fn startDrag(self: *App) void {
    const ext = windowExtent(self.window);
    var buf: [@import("game.zig").Inventory.size]ItemId = undefined;
    const kinds = hud.blockKinds(&self.game.seat().inventory, &buf);
    if (hud.paletteAt(
        kinds.len,
        @floatFromInt(ext.width),
        @floatFromInt(ext.height),
        self.mouse[0],
        self.mouse[1],
    )) |i| {
        self.plan_item = kinds[i];
        self.plan_tool = .place;
    } else if (self.plan_column.contains(self.mouse)) {
        // not onto what the controls or the list hide
    } else if (modHeld(c.SDL_KMOD_CTRL)) {
        const hit = self.pointedPlan() orelse return;
        self.drag = .init(.erase, hit.block, hit.normal, false);
    } else if (self.plan_tool == .stamp) {
        const corner = self.stampCorner() orelse return;
        const fits = self.game.blueprint.stamp(
            &self.game.registry,
            &self.world,
            corner,
        ) catch |err| return log.err("planning failed: {t}", .{err});
        if (!fits) self.sayFull();
    } else if (self.plan_tool == .building) {
        self.placeBuilding();
    } else if (self.plan_tool == .clear) {
        const hit = self.pointedClear() orelse return;
        self.drag = .init(.clear, hit.block, hit.normal, false);
    } else {
        const does: Blueprint.Drag.Does = switch (self.plan_tool) {
            .place => .{ .place = self.planItem() orelse return },
            .copy => .copy,
            .clear, .stamp, .building => unreachable,
        };
        const spot = self.plannedSpot() orelse return;
        self.drag = .init(does, spot.cell, spot.normal, spot.against);
    }
}

fn heldBlock(self: *const App) ?ItemId {
    const item = self.game.seatConst().inventory.held() orelse return null;
    return if (item.block() != null) item else null;
}

/// The block that blueprint mode plans with.
fn planItem(self: *const App) ?ItemId {
    if (self.plan_item) |item| if (self.game.seatConst().inventory.countOf(item) > 0) return item;
    return self.heldBlock();
}

/// Esc in the third-person camera ends one thing at a time: a drag, copying, the orders,
/// the mode. False when there is nothing left to end.
fn escapeOrbit(self: *App) bool {
    if (self.drag != null) {
        self.drag = null;
    } else if (self.orbit.mode == .blueprint and self.plan_tool != .place) {
        self.plan_tool = .place;
    } else if (self.game.ordersConst().len > 0 or self.game.blueprint.building) {
        self.clearOrders();
    } else if (self.orbit.mode != .normal) {
        self.orbit.mode = .normal;
    } else return false;
    return true;
}

/// Whether a screen is open that floats over the game, which goes on around it.
fn screenFloats(self: *const App) bool {
    return self.orbiting() and self.game.seatConst().screen != null;
}

/// Where the open screen's panel is in a window of this size.
fn screenLayout(self: *const App, screen: Game.Screen, width: f32, height: f32) inventory_screen.Layout {
    return .init(
        width,
        height,
        screen,
        self.game.seatConst().mode == .creative,
        if (self.orbiting()) .{
            .at = self.settings.inventory_at,
            .minimized = self.panel_minimized,
        } else null,
    );
}

/// A mouse button with a screen open: it uses the slots, or a floating panel's title bar.
/// Around a floating panel, the player walks and the camera turns, but nothing is broken
/// or placed.
fn screenPressed(self: *App, screen: Game.Screen, button: c.SDL_MouseButtonEvent) void {
    const density = c.SDL_GetWindowPixelDensity(self.window);
    if (!self.orbit.rotating) self.mouse = .{ button.x * density, button.y * density };
    const ext = windowExtent(self.window);
    const layout = self.screenLayout(screen, @floatFromInt(ext.width), @floatFromInt(ext.height));
    const x, const y = self.mouse;
    if (layout.floating != null) {
        if (button.button == c.SDL_BUTTON_MIDDLE or
            (button.button == c.SDL_BUTTON_RIGHT and !layout.contains(x, y)))
        {
            return self.orbitPressed(button);
        }
        if (button.button == c.SDL_BUTTON_LEFT and layout.titleBar().?.contains(x, y)) {
            if (layout.minimized()) {
                self.panel_minimized = false;
            } else if (layout.minimizeButton().?.contains(x, y)) {
                self.panel_minimized = true;
            } else self.panel_grab = .{ x - layout.x, y - layout.y };
            return;
        }
    }
    const clicked: Inventory.Button = switch (button.button) {
        c.SDL_BUTTON_LEFT => .left,
        c.SDL_BUTTON_RIGHT => .right,
        else => return,
    };
    if (layout.hitTest(x, y)) |slot| self.queue(.{ .click_slot = .{
        .slot = slot,
        .button = clicked,
        .shift = modHeld(c.SDL_KMOD_SHIFT),
    } });
}

/// The mouse moved while it drags the floating inventory.
fn dragPanel(self: *App) void {
    const grab = self.panel_grab orelse return;
    const screen = self.game.seatConst().screen orelse return;
    const ext = windowExtent(self.window);
    const width: f32 = @floatFromInt(ext.width);
    const height: f32 = @floatFromInt(ext.height);
    self.settings.inventory_at = self.screenLayout(screen, width, height).placeAt(
        width,
        height,
        self.mouse[0] - grab[0],
        self.mouse[1] - grab[1],
    );
}

/// Lets go of the floating inventory, which stays there from now on.
fn dropPanel(self: *App) void {
    if (self.panel_grab == null) return;
    self.panel_grab = null;
    saveGraphics(self.io, self.gpa, self.saves_dir, &self.settings);
}

/// The next physics step's movement in the third-person camera, from the keys held
/// (`input`): walking relative to the view, or doing what the player was told. Turns
/// them to where they walk, or to what they break or place.
fn steerOrbit(self: *App, input: Player.Input) !Player.Input {
    const body = self.game.bodyConst();
    var move = input;
    var wish: math.Vec3 = .{ 0, 0, 0 };
    // what the orders have the player look at
    var look_at: ?@Vector(3, f64) = null;
    if (self.playing) {
        // unlocked, the keys move the camera instead
        if (self.orbit.locked) {
            wish = self.orbit.heading(input.forward, input.right);
        } else {
            move.jump = false;
            move.up = 0;
        }
        if (math.length(wish) > 0 or self.actions.has(.teleport)) {
            if (self.game.ordersConst().len > 0 or self.game.blueprint.building) self.clearOrders();
        } else {
            // with a screen open the player only walks; the rest waits
            const waits = self.screenFloats();
            if (self.game.ordersConst().len == 0 and self.game.blueprint.building and !waits) {
                self.game.blueprint.knows_chests = !self.joined();
                if (try self.game.blueprint.next(&self.world, &self.game)) |next| {
                    self.order(next);
                } else self.sayBuilt();
            }
            if (self.game.ordersConst().len > 0 and (!waits or self.game.ordersConst().items()[0] == .walk)) {
                const next = try self.game.orders().step(&self.world, &self.game, physics_dt);
                wish = next.heading;
                look_at = next.look;
                move.jump = move.jump or next.jump;
                move.fly_speed = @min(move.fly_speed, next.max_speed);
                // Shift adds orders, so it can't also mean sprinting here
                move.sprint = false;
                if (next.command) |command| self.queue(command);
                if (next.ended) |ended| {
                    try self.game.blueprint.ended(&self.world, &self.game, ended);
                    if (ended.order == .walk and !ended.done) {
                        self.banner.show("You picked quite a spot didn't you?");
                    }
                }
            }
        }
    }
    const camera = &self.camera;
    const aiming = self.breaking or self.actions.has(.place) or self.actions.has(.pick) or
        (self.actions.has(.break_start) and self.game.ordersConst().len == 0);
    if (look_at == null and aiming) look_at = self.pointed().point;
    if (look_at) |point| {
        // from where the eye will be once the step has moved it
        const eye = body.eye(1) + body.motion.velocity * @as(@Vector(3, f64), @splat(physics_dt));
        const look = Orbit.angles(eye, point);
        camera.yaw = look.yaw;
        camera.pitch = look.pitch;
    } else if (math.length(.{ wish[0], 0, wish[2] }) > 0.01) {
        const share: f32 = 1 - @exp(-turn_rate * physics_dt);
        const ahead = std.math.radiansToDegrees(std.math.atan2(wish[0], -wish[2]));
        camera.yaw = Orbit.turn(camera.yaw, ahead, share);
        camera.pitch -= camera.pitch * share;
    }
    Orbit.apply(&move, wish, .{ .yaw = camera.yaw, .pitch = camera.pitch }, body.flying);
    return move;
}

/// How the keys move an unlocked camera up (1) or down (-1). In blueprint mode Ctrl takes
/// blocks off the plan, so it doesn't also lower the camera.
fn panUp(self: *const App, input: Player.Input) f32 {
    const by_ctrl = switch (self.bindings.get(.descend)) {
        .key => |key| key == .left_ctrl or key == .right_ctrl,
        else => false,
    };
    if (self.orbit.mode == .blueprint and by_ctrl) return @max(input.up, 0);
    return input.up;
}

/// Says how building the blueprint went, now that it's over.
fn sayBuilt(self: *App) void {
    const left = self.game.blueprint.count();
    var buf: [96]u8 = undefined;
    const text = if (left == 0)
        "The blueprint is built"
    else
        std.fmt.bufPrint(
            &buf,
            "{d} planned block{s} couldn't be done (red)",
            .{ left, if (left == 1) "" else "s" },
        ) catch return;
    self.command_line.say(text, self.backend.nanoTime());
    if (self.game.blueprint.needs_scaffolds) self.command_line.say(
        "Some are too high: carry scaffolds, made of bamboo and sticks",
        self.backend.nanoTime(),
    );
}

/// The planned blocks, see-through, and what is being dragged; red where they couldn't
/// be placed, or would be taken off.
fn drawBlueprint(self: *const App, batch: *sprites.Batch) void {
    const erasing: ?Blueprint.Drag = blk: {
        const drag = self.drag orelse break :blk null;
        break :blk if (drag.does == .erase) drag else null;
    };
    const registry = &self.game.registry;
    var it = registry.viewConst(.{ Blueprint.Planned, Blueprint.Place });
    while (it.next()) |e| {
        const cell = it.get(Blueprint.Planned, e).cell;
        const erased = if (erasing) |drag| drag.covers(cell) else false;
        self.drawGhost(
            batch,
            cell,
            it.get(Blueprint.Place, e).item,
            if (registry.has(Blueprint.Blocked, e) or erased) sprites.rgba(255, 80, 80, 0) else null,
        );
    }
    var clears = registry.viewConst(.{ Blueprint.Planned, Blueprint.Clear });
    while (clears.next()) |e| {
        const cell = clears.get(Blueprint.Planned, e).cell;
        const erased = if (erasing) |drag| drag.covers(cell) else false;
        const red = erased or registry.has(Blueprint.Blocked, e);
        self.drawMark(batch, cell, if (red) sprites.rgba(255, 40, 40, 170) else clear_color);
    }
    if (self.plan_tool == .stamp and self.orbit.mode == .blueprint and self.drag == null and
        !modHeld(c.SDL_KMOD_CTRL))
    {
        const corner = self.stampCorner() orelse return;
        for (self.game.blueprint.copy.parts.items) |part| {
            const cell = Blueprint.partCell(corner, part);
            if (self.game.blueprint.free(registry, &self.world, cell)) self.drawGhost(batch, cell, part.item, null);
        }
        return;
    }
    if (self.plan_tool == .building and self.orbit.mode == .blueprint and !modHeld(c.SDL_KMOD_CTRL)) {
        const building = self.planBuilding();
        var cells = building.cells(building.cornerAt(self.buildingSpot() orelse return));
        while (cells.next()) |cell| {
            const there = self.world.getBlock(cell.at[0], cell.at[1], cell.at[2]) orelse continue;
            const work = self.game.blueprint.workAt(registry, there, cell);
            if (work.place) |item| self.drawGhost(batch, cell.at, item, null);
            if (work.clear) self.drawMark(batch, cell.at, clear_color);
        }
        return;
    }
    const drag = self.drag orelse return;
    switch (drag.does) {
        .erase => {},
        .clear => self.drawBox(batch, drag, clear_color),
        .copy => self.drawBox(batch, drag, sprites.rgba(120, 190, 255, 70)),
        .place => |item| {
            var cells = drag.cells();
            while (cells.next()) |cell| {
                if (self.game.blueprint.itemAt(registry, cell) != null) continue;
                if (self.game.blueprint.free(registry, &self.world, cell)) self.drawGhost(batch, cell, item, null);
            }
        },
    }
}

/// on the blocks to dig
const clear_color = sprites.rgba(255, 105, 40, 110);

/// Covers the block at `cell` in one color, a little larger so as not to fight with it.
fn drawMark(self: *const App, batch: *sprites.Batch, cell: [3]i32, color: u32) void {
    const at: @Vector(3, f64) = @floatFromInt(@as(@Vector(3, i32), cell));
    batch.cube(
        @as(math.Vec3, @floatCast(at + @as(@Vector(3, f64), @splat(0.5)) - self.view.position)),
        0.505,
        0,
        @splat(sprites.no_texture),
        @splat(color),
    );
}

/// The box around `drag`, in one color, a little larger so its faces are clear of the
/// blocks' own.
fn drawBox(self: *const App, batch: *sprites.Batch, drag: Blueprint.Drag, color: u32) void {
    const low, const high = drag.box();
    var center: @Vector(3, f64) = undefined;
    var half: math.Vec3 = undefined;
    inline for (0..3) |i| {
        const a: f64 = @floatFromInt(low[i]);
        const b: f64 = @floatFromInt(high[i] + 1);
        center[i] = (a + b) / 2;
        half[i] = @floatCast((b - a) / 2 + 0.01);
    }
    batch.box(
        @as(math.Vec3, @floatCast(center - self.view.position)),
        half,
        0,
        @splat(sprites.no_texture),
        @splat(color),
    );
}

/// The settlement that settlement mode shows: the one that what the camera looks at is
/// in, or else the nearest.
fn shownSettlement(self: *const App) ?Entity {
    const at = pathfind.cellAt(self.orbit.focus);
    return Settlements.around(&self.game.registry, at) orelse
        Settlements.nearest(&self.game.registry, at);
}

/// Posts on the ground around the settlement shown, where its land ends.
fn drawBorder(self: *const App, batch: *sprites.Batch) void {
    const e = self.shownSettlement() orelse return;
    const hearth = self.game.registry.storageConst(Settlements.Settlement).getConst(e).?.cell;
    const posts = 72;
    for (0..posts) |i| {
        const angle = @as(f32, @floatFromInt(i)) / posts * 2 * std.math.pi;
        const cell = Orders.groundUnder(&self.world, .{
            hearth[0] + @as(i32, @intFromFloat(@round(@cos(angle) * Settlements.radius))),
            hearth[1] + Settlements.height,
            hearth[2] + @as(i32, @intFromFloat(@round(@sin(angle) * Settlements.radius))),
        });
        const at = pathfind.spot(.walk, cell) + @Vector(3, f64){ 0, 0.4, 0 };
        batch.box(
            @as(math.Vec3, @floatCast(at - self.view.position)),
            .{ 0.08, 0.4, 0.08 },
            -angle,
            @splat(sprites.no_texture),
            @splat(sprites.rgba(255, 176, 72, 220)),
        );
    }
}

fn drawGhost(
    self: *const App,
    batch: *sprites.Batch,
    cell: [3]i32,
    item: ItemId,
    tint: ?u32,
) void {
    const id = item.block() orelse return;
    var faces: sprites.Faces = .of(id);
    if (tint) |color| faces.colors = @splat(color);
    faces = faces.shaded(sprites.face_shade, 1);
    const alpha: u8 = if (tint == null) 150 else 190;
    for (&faces.colors) |*color| color.* = sprites.withAlpha(color.*, alpha);
    const center: @Vector(3, f64) = .{
        @as(f64, @floatFromInt(cell[0])) + 0.5,
        @as(f64, @floatFromInt(cell[1])) + 0.5,
        @as(f64, @floatFromInt(cell[2])) + 0.5,
    };
    const at: math.Vec3 = @floatCast(center - self.view.position);
    if (id.isPlant()) {
        for ([_]f32{ 45, 135 }) |turn| batch.flat(
            at,
            0.48,
            std.math.degreesToRadians(turn),
            faces.layers[0],
            faces.colors[2],
        );
    } else batch.blockCube(id, at, 0.49, 0, faces.layers, faces.colors);
}

/// The marks of `drawOrders`, by how they are drawn.
const OrderMarks = struct {
    /// on the blocks
    blocks: sprites.Range,
    /// the same, for where something is in front
    faint: sprites.Range,
    /// the dotted line
    dots: sprites.Range,
};

/// The blocks to break, tinted, the next one the strongest, and those to place, with a
/// dotted line through them in the order they are done. With Shift held, also what a
/// click would add. The blueprint shows its own blocks.
fn drawOrders(self: *const App, batch: *sprites.Batch, now_ns: i128) OrderMarks {
    const tint = self.settings.order_tint;
    const orders = self.game.ordersConst().items();
    const adding: ?[3]i32 = blk: {
        if (self.orbit.mode != .normal or !modHeld(c.SDL_KMOD_SHIFT)) break :blk null;
        if (self.controls_rect.contains(self.mouse)) break :blk null;
        const hit = self.pointed().hit orelse break :blk null;
        break :blk if (self.game.ordersConst().digs(hit.block)) null else hit.block;
    };

    const first = batch.len;
    for (orders, 0..) |next, i| switch (next) {
        .walk, .take, .store, .rise => {},
        .dig => |cell| {
            const strength = markers.strength(self.game.ordersConst().digsBefore(i));
            self.markDig(batch, cell, strength);
        },
        .place => |p| if (!p.planned) {
            const width = if (p.item.block()) |id| id.width() else 1;
            markers.blockEdges(batch, self.fromView(cellCenter(p.cell)), width, tint, 0.9);
        },
    };
    if (adding) |cell| self.markDig(batch, cell, adding_strength);
    const blocks = batch.since(first);
    const faint = markers.dimmed(batch, blocks, 0.3);

    const dots_first = batch.len;
    const seconds = markerSeconds(now_ns);
    const camera = self.view.position;
    var from = self.own_feet + @Vector(3, f64){ 0, 1, 0 };
    var walked = true;
    for (orders, 0..) |next, i| {
        if (next == .place and next.place.planned) continue;
        const to = cellCenter(next.target());
        // from walk to walk, the line on the ground is enough
        if (!(walked and next == .walk)) {
            const alpha = @max(0.8, markers.strength(self.game.ordersConst().digsBefore(i)));
            markers.dottedLine(batch, camera, from, to, tint, alpha, seconds);
        }
        walked = next == .walk;
        from = to;
    }
    if (adding) |cell| {
        markers.dottedLine(batch, camera, from, cellCenter(cell), tint, 0.65, seconds);
    }
    return .{ .blocks = blocks, .faint = faint, .dots = batch.since(dots_first) };
}

/// how strongly a block is marked that a click would add to the orders
const adding_strength = 0.25;

fn markDig(self: *const App, batch: *sprites.Batch, cell: [3]i32, strength: f32) void {
    const tint = self.settings.order_tint;
    const at = self.fromView(cellCenter(cell));
    const share = strength * self.settings.order_tint_strength;
    const width = self.widthAt(cell);
    markers.blockTint(batch, at, width, markers.colorOf(tint, share));
    // the edges stay clear on snow and sand, where the tint hardly shows
    markers.blockEdges(batch, at, width, tint, @max(0.65, strength));
}

/// `BlockId.width` of the block of the world at `cell`.
fn widthAt(self: *const App, cell: [3]i32) f32 {
    const id = self.world.getBlock(cell[0], cell[1], cell[2]) orelse return 1;
    return id.width();
}

fn cellCenter(cell: [3]i32) @Vector(3, f64) {
    return .{
        @as(f64, @floatFromInt(cell[0])) + 0.5,
        @as(f64, @floatFromInt(cell[1])) + 0.5,
        @as(f64, @floatFromInt(cell[2])) + 0.5,
    };
}

/// `point` relative to the camera.
fn fromView(self: *const App, point: @Vector(3, f64)) math.Vec3 {
    return @floatCast(point - self.view.position);
}

/// The time that the marks move by, small enough to keep its precision.
fn markerSeconds(now_ns: i128) f64 {
    const wrapped: f64 = @floatFromInt(@mod(now_ns, 1000 * std.time.ns_per_s));
    return wrapped / std.time.ns_per_s;
}

/// The way the player goes, with a ring where they were told to go: first the way they
/// found, then straight to each later stop, whose way isn't known yet. A dashed line
/// along the ground, or a dotted one through the air when flying. The way to a later
/// block to place is drawn when it's out of reach; to one to break, `drawOrders` draws
/// a line.
fn drawRoute(self: *const App, batch: *sprites.Batch, now_ns: i128) void {
    const seconds = markerSeconds(now_ns);
    const flying = self.game.bodyConst().flying;
    // wide enough to see from further away
    const half_width = 0.04 + self.orbit.shown * 0.003;
    var from = self.own_feet;
    for (self.game.ordersConst().items(), 0..) |next, i| {
        const target = next.target();
        const stop = pathfind.spot(
            .walk,
            if (flying) target else Orders.groundUnder(&self.world, target),
        );
        const style: markers.Style = .{
            .half_width = half_width,
            .color = sprites.rgba(140, 230, 255, if (i == 0) 240 else 150),
        };
        if (next == .walk) markers.ring(batch, self.view.position, stop, 0.42, style);
        if (i == 0) if (self.game.route()) |route| {
            from = self.drawWay(batch, route.ahead(), from, flying, style, seconds);
            // it may end short of the stop, or go on with another search
            if (next != .walk or route.end != .search) continue;
        };
        const d = stop - from;
        if (next != .walk and @sqrt(d[0] * d[0] + d[2] * d[2]) < reach) continue;
        if (next != .dig) self.drawLeg(batch, from, stop, flying, style, seconds);
        from = stop;
    }
}

/// Draws the way through `cells`, with one line for each straight piece; returns where
/// it ends.
fn drawWay(
    self: *const App,
    batch: *sprites.Batch,
    cells: []const pathfind.Cell,
    start: @Vector(3, f64),
    flying: bool,
    style: markers.Style,
    seconds: f64,
) @Vector(3, f64) {
    var from = start;
    for (cells, 0..) |cell, i| {
        if (i > 0 and i + 1 < cells.len) {
            const before = cells[i - 1];
            const after = cells[i + 1];
            if (cell[0] - before[0] == after[0] - cell[0] and
                cell[1] - before[1] == after[1] - cell[1] and
                cell[2] - before[2] == after[2] - cell[2]) continue;
        }
        const to = pathfind.spot(.walk, cell);
        self.drawLeg(batch, from, to, flying, style, seconds);
        from = to;
    }
    return from;
}

/// One straight line of the way, between where the feet are.
fn drawLeg(
    self: *const App,
    batch: *sprites.Batch,
    from: @Vector(3, f64),
    to: @Vector(3, f64),
    flying: bool,
    style: markers.Style,
    seconds: f64,
) void {
    if (!flying) {
        markers.line(batch, &self.world, self.view.position, from, to, style, seconds);
        return;
    }
    const alpha = @as(f32, @floatFromInt(style.color >> 24)) / 255;
    markers.dottedLine(
        batch,
        self.view.position,
        from,
        to,
        .{ 140.0 / 255.0, 230.0 / 255.0, 1 },
        alpha,
        seconds,
    );
}

/// Changes how the world is seen, now and the next time the game starts.
fn setView(self: *App, view: cameras.View) void {
    // the button that stops it may be another one in the new view
    if (self.game.seat().break_held) self.queue(.break_stop);
    self.resetOrbit();
    self.settings.camera_view = view;
    saveGraphics(self.io, self.gpa, self.saves_dir, &self.settings);
    self.updateMouse();
    if (self.orbiting()) self.centerMouse();
}

/// Starts the third-person camera over at the player, in a world just entered.
fn resetOrbit(self: *App) void {
    self.clearOrders();
    self.drag = null;
    self.breaking = false;
    self.orbit.enter(self.camera);
    self.updateMouse();
}

/// The player in their skin on the inventory screen, filling `rect` (window pixels),
/// turned towards the mouse the way Minecraft's does.
fn drawInventoryFigure(self: *App, batch: *sprites.Batch, rect: inventory_screen.Rect) void {
    // the figure with its hat is a little over 1.9 blocks tall
    const scale = rect.h / 2.1;
    const cx = rect.x + rect.w / 2;
    const feet_y = rect.y + rect.h - rect.h * 0.04;
    const head_y = feet_y - Player.eye_height * scale;
    // -1..1 with the mouse from the head, a head's height away being about halfway
    const reach_px = scale * 0.6;
    const tx = std.math.atan((self.mouse[0] - cx) / reach_px) / (std.math.pi / 2.0);
    const ty = std.math.atan((head_y - self.mouse[1]) / reach_px) / (std.math.pi / 2.0);
    const body_yaw = tx * 30;
    figures.draw(
        batch,
        .screen(cx, feet_y, scale, body_yaw),
        .{
            // the figure's right is the screen's left
            .head_yaw = -tx * 30,
            .pitch = ty * 40,
            .walk = self.own_walk,
        },
        self.figure(skin.own_slot),
        1,
    );
}

/// What `Texture` needs to upload images, on the graphics queue.
fn textureUploader(self: *const App, memory: VkRenderer.VkMemory) Texture.Uploader {
    return .{
        .device = self.ctx.device,
        .memory = memory,
        .queue = self.ctx.graphics_queue,
        .command_pool = self.command_pool,
    };
}

fn destroyFrame(device: vk.DeviceProxy, frame: Frame) void {
    device.destroySemaphore(frame.image_available, null);
    device.destroyFence(frame.in_flight, null);
}

/// Whether only the world is shown, without the title screen, the menus and the HUD: in
/// the benchmarks and the recordings of the world.
fn worldOnly(self: *const App) bool {
    if (self.record) |record| return record.scene != .title;
    return self.bench != null;
}

/// Moves the flying player high enough to clear the mountains, before the game runs
/// (later, queue a `teleport` to `overMountains` instead).
fn liftOverMountains(self: *App) void {
    const body = self.game.body();
    body.* = .init(self.overMountains());
    body.setFlying(true);
}

/// Where the player's feet clear the mountains, straight up from where they are.
fn overMountains(self: *const App) [3]f64 {
    const p = self.game.bodyConst().motion.position;
    return .{ p[0], @max(p[1], 170), p[2] };
}

/// Runs one frame: input, physics, the world update, drawing and the menus. Returns
/// false when the game should quit.
pub fn iterate(self: *App) !bool {
    const device = self.ctx.device;
    const window = self.window;
    const gpa = self.gpa;
    const settings = &self.settings;
    const camera = &self.camera;
    const game = &self.game;
    const world = &self.world;
    const menu = &self.menu;
    // closing the last debug window this frame (its X or F3) gives the mouse back to the game
    const debug_was_open = settings.show_debug or settings.show_perf;

    var event: c.SDL_Event = undefined;
    while (c.SDL_PollEvent(&event)) {
        // a recording can't be disturbed, only closed
        if (self.record != null and event.type != c.SDL_EVENT_QUIT and
            event.type != c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED) continue;
        // while playing or in the inventory, input belongs to the game rather than dvui;
        // in a menu, to the menu
        const in_screen = game.seat().screen != null;
        const in_menu = menu.screen != null;
        // in the game and in every menu
        if (event.type == c.SDL_EVENT_KEY_DOWN and self.togglesBorderless(event.key)) {
            if (!event.key.repeat) self.toggleBorderless();
            continue;
        }
        if (self.command_line.open and !in_menu and self.commandLineEvent(event)) continue;
        // with the mouse free while playing, it can also use the debug windows
        const over_windows = self.playing and self.orbiting() and !self.orbit.rotating and
            (settings.show_debug or settings.show_perf) and isMouse(event.type);
        const over_ui = if ((self.playing and !over_windows) or in_screen or in_menu or self.command_line.open)
            false
        else
            try self.backend.addEvent(&self.win, event);
        if (in_menu) self.menuEvent(event);
        switch (event.type) {
            c.SDL_EVENT_QUIT => return false,
            c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED => self.needs_recreate = true,
            c.SDL_EVENT_WINDOW_FOCUS_LOST => {
                // switching to another app pauses the game
                if (self.playing and self.in_world and !in_screen) menu.screen = .paused;
                self.setPlaying(false);
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                if (game.seat().screen) |screen| {
                    if (!in_menu) self.screenPressed(screen, event.button);
                } else if (!self.playing) {
                    if (!over_ui and menu.screen == null) self.setPlaying(true);
                } else if (self.orbiting()) {
                    if (!over_ui) self.orbitPressed(event.button);
                } else if (self.bindings.actionFor(mouseInput(event.button.button))) |action| {
                    self.actionPressed(action);
                }
            },
            c.SDL_EVENT_MOUSE_BUTTON_UP => if (self.orbiting()) {
                switch (event.button.button) {
                    c.SDL_BUTTON_LEFT => {
                        self.dropPanel();
                        self.orbitRelease();
                    },
                    c.SDL_BUTTON_MIDDLE => {
                        self.orbit.rotating = false;
                        self.updateMouse();
                    },
                    else => {},
                }
            } else {
                if (self.bindings.actionFor(mouseInput(event.button.button)) == .break_block) {
                    self.queue(.break_stop);
                }
            },
            c.SDL_EVENT_KEY_UP => {
                if (self.bindings.actionFor(keyInput(event.key.scancode)) == .break_block) {
                    if (self.orbiting()) self.orbitRelease() else self.queue(.break_stop);
                }
            },
            c.SDL_EVENT_MOUSE_MOTION => if (self.playing and self.orbiting() and self.orbit.rotating) {
                self.orbit.rotate(event.motion.xrel, event.motion.yrel, settings.mouse_sensitivity);
            } else if (self.playing and !self.orbiting()) {
                FirstPerson.look(
                    camera,
                    event.motion.xrel,
                    event.motion.yrel,
                    settings.mouse_sensitivity,
                );
            } else if (in_screen or self.playing) {
                const density = c.SDL_GetWindowPixelDensity(window);
                self.mouse = .{ event.motion.x * density, event.motion.y * density };
                self.dragPanel();
            },
            c.SDL_EVENT_MOUSE_WHEEL => if (self.playing and self.orbiting()) {
                if (over_ui) {
                    // the debug window scrolls
                } else if (in_screen) {
                    self.orbit.zoom(event.wheel.y);
                } else if (self.orbit.mode == .blueprint and self.plan_tool == .building and
                    self.controls_rect.contains(self.mouse))
                {
                    const last = structures.catalog.len - 1;
                    if (event.wheel.y > 0) self.plan_building -|= 1;
                    if (event.wheel.y < 0) self.plan_building = @min(self.plan_building + 1, last);
                } else if (self.orbit.mode == .blueprint and
                    self.plan_column.list.contains(self.mouse))
                {
                    var needs: [Blueprint.max_kinds]Blueprint.Need = undefined;
                    self.plan_scroll = self.plan_column.scrolled(
                        self.plan_scroll,
                        event.wheel.y,
                        self.planNeeds(&needs).len,
                    );
                } else if (self.drag != null and self.drag.?.does.deep()) {
                    if (event.wheel.y != 0) self.drag.?.deepen(if (event.wheel.y > 0) 1 else -1);
                } else self.orbit.zoom(event.wheel.y);
            } else if (self.playing and event.wheel.y != 0) {
                self.queue(.{ .scroll = if (event.wheel.y < 0) 1 else -1 });
            },
            c.SDL_EVENT_KEY_DOWN => if (in_screen and !event.key.repeat) {
                const sc = event.key.scancode;
                const action = self.bindings.actionFor(keyInput(sc));
                // the mouse is captured again once a step has closed it
                if (sc == c.SDL_SCANCODE_ESCAPE or action == .inventory) {
                    self.queue(.close_screen);
                } else if (self.screenFloats() and !in_menu) {
                    // around a floating panel the game goes on
                    if (action == .camera_lock) {
                        self.actionPressed(.camera_lock);
                    } else if (sc >= c.SDL_SCANCODE_1 and sc <= c.SDL_SCANCODE_9) {
                        self.queue(.{ .select_slot = @intCast(sc - c.SDL_SCANCODE_1) });
                    }
                }
            } else if (self.playing and !event.key.repeat) {
                const sc = event.key.scancode;
                if (sc == c.SDL_SCANCODE_ESCAPE and self.orbiting() and self.escapeOrbit()) {
                    // that's what it did
                } else if (sc == c.SDL_SCANCODE_ESCAPE) {
                    self.setPlaying(false);
                    menu.screen = .paused;
                } else if (self.bindings.actionFor(keyInput(sc))) |action| {
                    self.actionPressed(action);
                } else if (sc >= c.SDL_SCANCODE_1 and sc <= c.SDL_SCANCODE_9) {
                    self.queue(.{ .select_slot = @intCast(sc - c.SDL_SCANCODE_1) });
                    self.plan_item = null;
                }
            } else if (!self.playing and !event.key.repeat and event.key.scancode == c.SDL_SCANCODE_ESCAPE) {
                // Esc toggles the pause menu (the title screen stays)
                if (menu.screen == .paused) {
                    menu.screen = null;
                    self.setPlaying(true);
                } else if (menu.screen == null and self.in_world) {
                    menu.screen = .paused;
                }
            } else if (!self.playing and !event.key.repeat and
                self.bindings.actionFor(keyInput(event.key.scancode)) == .debug_window)
            {
                if (menu.screen == null and self.in_world) settings.show_debug = !settings.show_debug;
            },
            else => {},
        }
    }

    if (settings.display_mode != self.display_mode) {
        self.applyDisplayMode();
        self.needs_recreate = true;
    }

    // nothing to render to while minimized
    const extent = windowExtent(window);
    const minimized = c.SDL_GetWindowFlags(window) & c.SDL_WINDOW_MINIMIZED != 0;
    if (minimized or extent.width == 0 or extent.height == 0) {
        _ = c.SDL_WaitEvent(null);
        return true;
    }

    const render_scale = settings.renderScale();
    if (self.needs_recreate or
        settings.vsync != self.swapchain.vsync or
        render_scale != self.scene_scale)
    {
        self.swapchain.vsync = settings.vsync;
        self.swapchain.recreate(extent) catch |err| switch (err) {
            error.ZeroExtent => {
                self.needs_recreate = true;
                _ = c.SDL_WaitEvent(null);
                return true;
            },
            else => return err,
        };
        // swapchain.recreate waited for the device to go idle
        try self.resizeTargets(render_scale);
        self.cull_history = null;
        self.needs_recreate = false;
    }

    // with `-Dhot`: shaders installed by `zig build shaders` (or `game`), between frames
    // and textures installed by `zig build textures` (or `game`)
    const poll_ns = self.backend.nanoTime();
    if (self.shader_watch.poll(&self.assets, poll_ns)) |hash| self.reloadShaders(hash);
    if (self.texture_watch.poll(&self.assets, poll_ns)) |hash| self.reloadTextures(hash);
    if (self.texture_watch.enabled and poll_ns >= self.skin_poll_ns) {
        self.skin_poll_ns = poll_ns + 500 * std.time.ns_per_ms;
        const stamp = self.skinStamp();
        if (stamp != self.skin_stamp) {
            self.skin_stamp = stamp;
            self.refreshSkins();
        }
    }

    const frame_index: usize = @intCast(self.frame_counter % frames_in_flight);
    const frame = &self.frames[frame_index];
    _ = try device.waitForFences(&.{frame.in_flight}, .true, std.math.maxInt(u64));
    const gpu_times = self.gpu_timer.collect(frame_index);
    self.cull_stats = self.cull.collect(frame_index);
    try self.arena.retire(self.frame_counter);
    // skins that changed: the other players', heard last frame, or the one worn
    if (self.session) |session| session.updateSkins(self.skins, SkinDecoder);
    if (self.skins.dirty.count() > 0) self.uploadSkins();

    const acquired = device.acquireNextImageKHR(
        self.swapchain.handle,
        std.math.maxInt(u64),
        frame.image_available,
        .null,
    ) catch |err| switch (err) {
        error.OutOfDateKHR => {
            self.needs_recreate = true;
            return true;
        },
        else => return err,
    };
    if (acquired.result == .suboptimal_khr) self.needs_recreate = true;
    const image_index = acquired.image_index;

    // only reset once we know we will submit work that signals it
    try device.resetFences(&.{frame.in_flight});

    const now_ns = self.backend.nanoTime();
    const dt_ms: f32 = if (self.record) |*record|
        record.takeStep()
    else
        time.toMs(f32, now_ns - self.last_frame_ns);
    self.frame_ms = if (self.frame_ms == 0) dt_ms else self.frame_ms * 0.95 + dt_ms * 0.05;
    self.last_frame_ns = now_ns;
    self.phases.lap(.wait, now_ns);

    // player physics at a fixed rate; the camera interpolates between the last two steps.
    // Nothing moves while a menu is open; the title screen slowly looks around.
    var input: Player.Input = if (self.playing) playerInput(settings, &self.bindings) else .{ .fly_speed = settings.move_speed };
    if (self.bench) |*b| if (b.flying()) {
        input = .{ .forward = 1, .fly_speed = Bench.fly_speed };
        camera.yaw = b.flyYaw(now_ns);
        camera.pitch = 0;
    } else if (b.turnYaw()) |yaw| {
        camera.yaw = yaw;
    };
    if (self.record) |*record| {
        if (record.scene == .fly) input = .{ .forward = 1, .fly_speed = Bench.fly_speed };
        if (record.scene != .title) camera.pitch = 0;
        camera.yaw = record.yaw();
        if (record.timeOfDay()) |hours| settings.time_of_day = hours;
    }
    // the player waits on the loading screen, so they don't fall into missing terrain
    const running = menu.screen == null and self.loading == null;
    if (running) self.physics_time += @min(dt_ms / 1000, 0.25);
    if (menu.screen == .title and self.record == null) camera.yaw = @mod(camera.yaw + @min(dt_ms, 250) / 1000 * title_turn_speed, 360);
    if (settings.day_cycle and running) {
        const hours = @min(dt_ms, 250) / 1000 / (settings.day_minutes * 60) * 24;
        settings.time_of_day = @mod(settings.time_of_day + hours, 24);
    }
    // the mouse let go (a screen or window opened, or another app) stops digging; once,
    // since no step may run for a while (a menu open)
    if (!self.playing and game.seat().break_held and !self.actions.has(.break_stop)) self.queue(.break_stop);
    if (running) self.banner.update(@intFromFloat(@min(dt_ms, 250) * std.time.ns_per_ms));
    const modes_before: Modes = .of(game);
    // the blocks the player changes, for the other players
    var edit_buf: [32]net.protocol.Edit = undefined;
    var edits: std.ArrayList(net.protocol.Edit) = .initBuffer(&edit_buf);
    const logged: EditLog = .{ .world = world, .edits = &edits };
    // the presses queued so far land on the first step; with none this frame, they wait
    var events: Game.TickEvents = .{};
    while (self.physics_time >= physics_dt) : (self.physics_time -= physics_dt) {
        const move = if (self.orbiting()) try self.steerOrbit(input) else input;
        var tick: game_input.TickInput = .{
            .move = move,
            .yaw = camera.yaw,
            .pitch = camera.pitch,
        };
        self.actions.drainInto(&tick);
        const daylight = settings.daylight();
        // replays know nothing of the wanderers that live in the terrain
        if (self.input_log != null) game.terrain = null;
        // the step sees only the area around the player, and waits (applying only the
        // commands) until all of it is loaded; but the benchmark flies on regardless,
        // unless its input is recorded
        const size = self.stepArea();
        const area = Area.around(
            game.bodyConst().motion.position,
            size.radius,
            size.min_y,
            size.max_y,
        );
        const wait = !area.loaded(world) and (self.bench == null or self.input_log != null);
        const kind: game_input.Step.Kind = if (wait) .commands_only else .tick;
        if (self.session) |session| session.addStep(kind, tick);
        if (self.input_log) |*input_log| input_log.add(world.terrain.seed, game, .{
            .kind = kind,
            .daylight = daylight,
            .area = size,
            .tick = tick,
        });
        if (self.joined()) {
            // the host runs it for real, and says how it went (`net_events`)
            try net.steps.predict(game, world, .{ .kind = kind, .tick = tick }, size);
        } else if (wait) {
            events.closed_screen = events.closed_screen or (try game.applyCommands(tick)).closed_screen;
        } else {
            const view: Area.View(EditLog) = .{ .inner = logged, .area = area };
            events.add(try game.tick(view, tick, daylight, physics_dt));
        }
    }
    events.add(self.net_events);
    self.net_events = .{};
    if (events.died) self.clearOrders();
    if (events.picked) self.sounds.play(.pickup);
    if (events.hurt) self.sounds.play(.hurt);
    if (events.hit) self.sounds.play(.hit);
    if (events.dug) self.sounds.playDig();
    if (events.placed) self.sounds.play(.place);
    if (events.ate) self.sounds.play(.eat);
    if (events.talk.text()) |text| self.command_line.say(text, self.backend.nanoTime());
    if (events.talk == .joins) self.sounds.play(.eat);
    // while paused, no step runs, but what the menus and the debug window queued still
    // happens now (recorded as a step of commands only)
    if (!running and self.actions.len > 0) {
        var tick: game_input.TickInput = .{ .yaw = camera.yaw, .pitch = camera.pitch };
        self.actions.drainInto(&tick);
        if (self.session) |session| session.addStep(.commands_only, tick);
        if (self.input_log) |*input_log| input_log.add(world.terrain.seed, game, .{
            .kind = .commands_only,
            .daylight = settings.daylight(),
            .area = self.stepArea(),
            .tick = tick,
        });
        if (self.joined()) {
            const was_open = game.seatConst().screen != null;
            try net.steps.predict(game, world, .{ .kind = .commands_only, .tick = tick }, self.stepArea());
            events.closed_screen = was_open and game.seatConst().screen == null;
        } else {
            events.closed_screen = (try game.applyCommands(tick)).closed_screen;
        }
    }
    if (self.in_world and !self.worldOnly()) self.announce(modes_before);
    // a screen closed, by the player or because they left what it belongs to
    const has_screen = game.seat().screen != null;
    if ((events.closed_screen or self.had_screen) and !has_screen and menu.screen == null and
        !self.playing)
    {
        self.setPlaying(true);
    }
    if (!has_screen) {
        self.dropPanel();
        self.panel_minimized = false;
    }
    self.had_screen = has_screen;
    // the host's corrections fade in over a tenth of a second
    self.net_correction *= @splat(@exp(-@as(f64, @min(dt_ms, 250)) / 100));
    camera.position = game.body().eye(self.physics_time / physics_dt) + self.net_correction;
    {
        const feet = game.bodyConst().motion.interpolated(self.physics_time / physics_dt) + self.net_correction;
        const d = feet - self.own_feet;
        const moved: f32 = @floatCast(@sqrt(d[0] * d[0] + d[2] * d[2]));
        // a jump in place (respawn, teleport) isn't walking
        if (moved < 2) self.own_walk.update(moved, if (running) @min(dt_ms, 250) / 1000 else 0);
        self.own_feet = feet;
    }

    if (self.orbiting()) {
        const pan = if (self.playing and running)
            self.orbit.heading(input.forward, input.right) + math.Vec3{ 0, self.panUp(input), 0 }
        else
            math.Vec3{ 0, 0, 0 };
        self.orbit.update(world, camera.position, pan, @min(dt_ms, 250) / 1000);
    }
    // seen from the eye, or in third person from around the player
    self.view = if (self.in_world and menu.screen != .title) self.viewCamera() else camera.*;
    if (self.drag) |*drag| {
        drag.shape = self.plan_shape;
        drag.equal = modHeld(c.SDL_KMOD_SHIFT);
        drag.moveTo(self.view.position, self.mouseRay());
    }
    // the block outline: what the player looks at (in the third-person camera, would look
    // at to break or place where the mouse points), which a shade in front hides
    const look_dir = if (self.orbiting()) blk: {
        const look = Orbit.angles(camera.position, self.pointed().point);
        break :blk math.fromDirection(look.yaw, look.pitch);
    } else camera.forward();
    self.target = raycast.cast(world, camera.position, look_dir, reach);
    if (game.mobAt(camera.position, look_dir, reach)) |mob| {
        if (self.target != null and mob.distance < self.target.?.distance) self.target = null;
    }
    // a screen just opened (E, or right click on a crafting table) frees the mouse
    if (self.screenFloats()) {
        // the mouse is free already, and the game goes on around the panel
        if (!self.playing and menu.screen == null) self.setPlaying(true);
        self.drag = null;
        self.breaking = false;
    } else if (game.seat().screen != null and self.playing) {
        self.setPlaying(false);
        // the mouse was hidden, so it starts in the middle
        self.centerMouse();
    }

    // the other players: what they did, and what this one did
    if (self.session == null) game.blueprint.changed.clearRetainingCapacity();
    if (self.session) |session| {
        const body = game.bodyConst();
        const outcome = try session.update(NetContext{
            .app = self,
            .world = world,
            .game = game,
            .area = self.stepArea(),
            .edits = edits.items,
            .pose = .{
                .pos = body.motion.position,
                .yaw = camera.yaw,
                .pitch = camera.pitch,
                .flying = body.flying,
            },
            .creative = game.seat().mode == .creative,
            .spawn = game.spawn,
            .time_of_day = settings.time_of_day,
        });
        if (outcome == .ended) {
            var reason_buf: [128]u8 = undefined;
            const reason = reason_buf[0..@min(reason_buf.len, session.endReason().len)];
            @memcpy(reason, session.endReason()[0..reason.len]);
            try self.leaveGame(if (self.in_world) .title else .join, now_ns);
            menu.setNotice("Disconnected: {s}", .{reason});
        } else if (!session.isHost()) {
            // the host's shades and dropped items, where they were a moment ago
            session.placeMirrors(game, @min(dt_ms, 250) / 1000);
        }
    }
    // the terrain loads around here; the ground under the player stays loaded too when
    // an unlocked camera is elsewhere, and on a host that under the joined players
    const stream_center = self.streamCenter();
    {
        var kept_buf: [net.protocol.max_clients + 1]Area = undefined;
        var kept: usize = 0;
        if (self.panning()) {
            const size = self.stepArea();
            kept_buf[0] = .around(
                game.bodyConst().motion.position,
                size.radius,
                size.min_y,
                size.max_y,
            );
            kept = 1;
        }
        if (self.session) |session| {
            kept += session.playerAreas(game, self.stepArea(), kept_buf[kept..]).len;
        }
        _ = try world.keepAreas(kept_buf[0..kept], kept_chunks_per_frame);
    }

    const budgets: LoadSpeed.Budgets = if (settings.load_auto) self.load_speed.budgets() else .{
        .gen = @intCast(@max(settings.gen_budget, 1)),
        .mesh = @intCast(@max(settings.mesh_budget, 1)),
        .lod = @intCast(@max(settings.lod_budget, 1)),
    };
    if (self.bench) |*b| b.step(settings);
    self.view_limit.setWanted(settings.render_distance);
    // the settings as drawn: the fog closes in with the distance
    var drawn = settings.*;
    drawn.render_distance = self.view_limit.drawn;
    const world_config: World.Config = .{
        .render_distance = drawn.render_distance,
        .tight = self.view_limit.reduced(),
        .min_y = settings.min_chunk_y,
        .max_y = settings.max_chunk_y,
        .gen_budget = budgets.gen,
        .mesh_budget = budgets.mesh,
    };
    world.setFastLeaves(settings.fast_leaves);
    // a world being joined waits for all of its edited chunks
    const loading = if (self.session) |session| session.isJoining() else false;
    if (!loading) try world.update(&self.arena, stream_center, world_config, self.frame_counter);
    if (loading) {} else if (settings.lod_enabled) {
        try self.lod.update(&self.arena, world, stream_center, world_config, .{
            .max_level = @intCast(settings.lod_levels),
            .root_radius = settings.lod_root_radius,
            .split_dist = settings.lod_split_dist,
            .build_budget = budgets.lod,
        }, self.frame_counter);
    } else if (self.lod.tiles.count() > 0) {
        try self.lod.clear(&self.arena, self.frame_counter);
    }
    if (!loading) {
        try self.fitView(stream_center);
        self.updateLoading(world_config, now_ns);
        if (settings.load_auto) self.load_speed.update(.{
            .cost_ms = world.stats.update_ms + if (settings.lod_enabled) self.lod.stats.update_ms else 0,
            .gen_full = world.stats.generated_this_frame >= budgets.gen,
            .mesh_full = world.stats.meshed_this_frame >= budgets.mesh,
            .lod_full = settings.lod_enabled and self.lod.stats.in_flight >= budgets.lod,
        }, self.loading != null);
    }

    const capture = if (self.record) |*record| record.ready(
        self.loading != null or Bench.isLoading(&world.stats, &self.lod.stats),
    ) else false;

    const swap_extent = self.swapchain.extent;
    const aspect = @as(f32, @floatFromInt(swap_extent.width)) / @as(f32, @floatFromInt(swap_extent.height));
    const view = self.view;
    const view_proj = Camera.projection(settings.fov_deg, aspect).mul(view.view());
    const eye_block = [3]i32{ @intFromFloat(@floor(view.position[0])), @intFromFloat(@floor(view.position[1])), @intFromFloat(@floor(view.position[2])) };
    const underwater = world.isWater(eye_block[0], eye_block[1], eye_block[2]);
    const cut = if (menu.screen == .title) Cutaway{} else self.cutaway();
    self.voxel.setScene(frame_index, sceneUniforms(
        &drawn,
        view_proj,
        underwater,
        &self.pack_style,
        cut.uniforms(),
    ));

    // overlays: dropped items and shades, the crack on the block being broken, the HUD
    var batch = self.overlay.batch(frame_index);
    const item_light: ItemLight = .{ .world = world, .daylight = settings.daylight() };
    systems.draw.all(
        &game.registry,
        &batch,
        view.position,
        self.physics_time / physics_dt,
        item_light,
    );
    systems.draw.villagers(
        &game.registry,
        &batch,
        view.position,
        self.physics_time / physics_dt,
        item_light,
        self.skins,
    );
    if (self.session) |session| session.drawPlayers(&batch, view.position, self.skins, item_light);
    if (self.settings.camera_view != .first and self.in_world and menu.screen != .title) {
        figures.draw(
            &batch,
            .world(@floatCast(self.own_feet - view.position), camera.yaw),
            .{ .pitch = camera.pitch, .walk = self.own_walk },
            self.figure(skin.own_slot),
            item_light.at(self.own_feet + @Vector(3, f64){ 0, 1, 0 }),
        );
    }
    const items_range = batch.since(0);
    const crack_first = batch.len;
    if (game.crack()) |crack| {
        const center: @Vector(3, f64) = .{ @as(f64, @floatFromInt(crack.block[0])) + 0.5, @as(f64, @floatFromInt(crack.block[1])) + 0.5, @as(f64, @floatFromInt(crack.block[2])) + 0.5 };
        const rel: math.Vec3 = @floatCast(center - view.position);
        // a little larger than the block, so it doesn't z-fight with its faces
        batch.blockCube(
            self.world.getBlock(crack.block[0], crack.block[1], crack.block[2]) orelse .stone,
            rel,
            0.502,
            0,
            @splat(@backingInt(Tile.crack(crack.stage))),
            @splat(sprites.white),
        );
    }
    const crack_range = batch.since(crack_first);
    // the plan and the way to go, the latter faintly through what's in front too
    const in_orbit = self.orbiting() and self.in_world and menu.screen != .title;
    // whatever there is to mark, the HUD still fits
    const all_vertices = batch.vertices;
    batch.vertices = all_vertices[0 .. all_vertices.len - OverlayPipeline.hud_vertices];
    const order_marks: ?OrderMarks = if (in_orbit and menu.screen == null)
        self.drawOrders(&batch, now_ns)
    else
        null;
    const ghosts_first = batch.len;
    if (in_orbit) self.drawBlueprint(&batch);
    if (in_orbit and self.orbit.mode == .settlement) self.drawBorder(&batch);
    const ghosts_range = batch.since(ghosts_first);
    const route_first = batch.len;
    if (in_orbit) self.drawRoute(&batch, now_ns);
    const route_range = batch.since(route_first);
    const faint_range = markers.faded(&batch, route_range, 60);
    batch.vertices = all_vertices;
    const hud_first = batch.len;
    if (!self.worldOnly() and menu.screen != .title) hud.build(&batch, @floatFromInt(swap_extent.width), @floatFromInt(swap_extent.height), .{
        .inventory = &game.seat().inventory,
        .survival = game.seat().mode == .survival,
        .health = game.health().points,
        .max_health = Game.max_health,
        .hunger = game.hunger().points,
        .max_hunger = Game.max_hunger,
        .armor = game.seat().inventory.armorPoints(),
        .hurt = game.health().hurt_timer / Game.hurt_seconds,
    });
    // the player's figure on the inventory screen, with depth, and the stack carried
    // by the mouse over it
    var figure_first: u32 = batch.len;
    var figure_rect: ?inventory_screen.Rect = null;
    var cursor_first: u32 = batch.len;
    // names: the block looked at, or the stack under the mouse in a screen
    var ui_vertices = self.ui_pipeline.batch(frame_index);
    if (!self.worldOnly()) {
        const width: f32 = @floatFromInt(swap_extent.width);
        const height: f32 = @floatFromInt(swap_extent.height);
        var ui: widgets.Ui = .{
            .batch = &ui_vertices,
            .font = &self.ui_font,
            .input = &self.ui_input,
            .memory = &self.ui_memory,
            .scale = hud.textScale(height),
            .time = 0,
        };
        const names = menu.screen == null;
        self.controls_rect = no_rect;
        if (game.seat().screen) |screen| {
            const layout = self.screenLayout(screen, width, height);
            const hovered = inventory_screen.build(
                &batch,
                width,
                height,
                layout,
                game,
                self.mouse[0],
                self.mouse[1],
            );
            figure_first = batch.len;
            if (layout.figureRect()) |rect| {
                self.drawInventoryFigure(&batch, rect);
                figure_rect = rect;
            }
            cursor_first = batch.len;
            inventory_screen.buildCursor(&batch, layout, game, self.mouse[0], self.mouse[1]);
            if (names) if (hovered) |stack| {
                var buf: [32]u8 = undefined;
                const wear: ?[]const u8 = if (stack.item.maxDurability()) |full|
                    std.fmt.bufPrint(
                        &buf,
                        "Durability {d} / {d}",
                        .{ stack.durability, full },
                    ) catch null
                else
                    null;
                _ = ui.tooltip(self.mouse, width, height, stack.item.displayName(), wear);
            };
        } else if (names and in_orbit and self.orbit.mode == .blueprint) {
            self.drawPlanHud(&batch, &ui, width, height);
        } else if (names and in_orbit and self.orbit.mode == .settlement) {
            self.drawSettlementHud(&batch, &ui, width, height);
        } else if (names) if (self.target) |hit| {
            _ = hud.targetBanner(&batch, &ui, width, height, hit.id);
        };
        if (names and self.in_world and self.orbiting()) self.orbitNote(&ui, width, height);
        const covered = game.seat().screen != null and !self.orbiting();
        if (names and !covered and self.in_world and self.loading == null) {
            if (game.seat().screen == null) self.drawControls(&batch, &ui, height);
            if (self.banner.text()) |text| _ = hud.banner(&ui, width, height, text);
        }
        if (menu.screen == null and self.in_world) {
            self.command_line.draw(&ui, width, hud.messagesBottom(height), now_ns);
        }
        if (menu.screen == null) if (self.loading) |l| {
            hud.loadingScreen(&ui, width, height, l.progress.ready, l.progress.total);
        };
    }
    const hud_range: sprites.Range = .{ .first = hud_first, .count = figure_first - hud_first };
    const figure_range: sprites.Range = .{
        .first = figure_first,
        .count = cursor_first - figure_first,
    };
    const cursor_range = batch.since(cursor_first);

    // the title and pause menus, over everything
    var menu_action: menu_ui.Action = .none;
    if (menu.screen != null) {
        const density = c.SDL_GetWindowPixelDensity(window);
        var mx: f32 = 0;
        var my: f32 = 0;
        _ = c.SDL_GetMouseState(&mx, &my);
        self.ui_input.mouse = if (self.record == null) .{ mx * density, my * density } else .{ -1, -1 };
        menu.peaceful = game.peaceful;
        menu.difficulty = game.difficulty;
        const width: f32 = @floatFromInt(swap_extent.width);
        const height: f32 = @floatFromInt(swap_extent.height);
        var ui: widgets.Ui = .{
            .batch = &ui_vertices,
            .font = &self.ui_font,
            .input = &self.ui_input,
            .memory = &self.ui_memory,
            .scale = menu_ui.scaleFor(height),
            .time = @as(f64, @floatFromInt(now_ns)) / std.time.ns_per_s,
        };
        menu_action = menu_ui.draw(&ui, menu, width, height, .{
            .bindings = &self.bindings,
            .settings = settings,
            .window = .{ swap_extent.width, swap_extent.height },
            .distance_limit = self.view_limit.limit(),
            .now_ns = now_ns,
            .net = self.netStatus(),
        });
    } else {
        self.ui_memory = .{};
    }
    switch (self.autostart) {
        .none => {},
        // the world played last (or a new creative one), then open it
        .host_play => {
            menu_action = .{ .play = .{
                .seed = settings.seed,
                .creative = if (menu.exists(settings.seed)) null else true,
            } };
            self.autostart = .host_open;
        },
        .host_open => {
            menu_action = .open_lan;
            self.autostart = .none;
        },
        .join => {
            menu_action = .join;
            self.autostart = .none;
        },
    }
    self.ui_input.nextFrame();
    const typing = (menu.screen != null and self.ui_memory.focus != 0) or self.command_line.open;
    self.setTextInput(typing);
    self.phases.lap(.update, self.backend.nanoTime());

    // record
    const cmd = frame.cmd;
    try device.resetCommandBuffer(cmd, .{});
    try device.beginCommandBuffer(cmd, &.{ .flags = .{ .one_time_submit = true } });
    self.gpu_timer.begin(cmd, frame_index);
    self.arena.recordUploads(cmd);
    self.gpu_timer.mark(cmd, frame_index, .uploads);

    // queue the chunk draws, and cull them on the GPU when it can
    const gpu_cull = self.ctx.multi_draw_indirect;
    const frustum: ?math.Frustum = if (settings.frustum_culling) .fromViewProj(view_proj) else null;
    self.voxel.begin(frame_index, &self.arena);
    // near to far, so the chunks fill the depth buffer before the distant terrain
    world.draw(
        &self.voxel,
        if (self.panning()) stream_center else view.position,
        view.position,
        if (gpu_cull) null else frustum,
        world_config,
        if (settings.lod_enabled) &self.lod.columns else null,
    );
    if (settings.lod_enabled) self.lod.draw(
        &self.voxel,
        view.position,
        if (gpu_cull) null else frustum,
    );
    const solid_draws = self.voxel.endBatch();
    world.drawTranslucent(&self.voxel);
    const translucent_draws = self.voxel.endBatch();
    if (gpu_cull) self.cull.dispatch(
        cmd,
        frame_index,
        self.voxel.queued,
        frustum,
        if (settings.occlusion_culling) self.cull_history else null,
        view.position,
        &self.pyramid,
    );
    self.gpu_timer.mark(cmd, frame_index, .cull);
    // below 100% render scale the world is drawn into its own smaller image and
    // upscaled; the HUD and menus are drawn over it at the window's size
    const scene_target: ?*const SceneTarget = if (self.scene) |*t| t else null;
    const scene_extent = if (scene_target) |t| t.extent else swap_extent;
    // the figure on the inventory screen draws over cleared depth: the world's, unless
    // the world has its own
    const figure_drawn = figure_rect != null and figure_range.count > 0;
    const build_pyramid = gpu_cull and settings.occlusion_culling and
        (scene_target != null or !figure_drawn);

    if (scene_target) |t| {
        t.prepare(cmd);
    } else {
        transitionImage(
            device,
            cmd,
            self.swapchain.images[image_index],
            .undefined,
            .color_attachment_optimal,
        );
    }
    self.depth.transition(cmd);

    // lines over the world, for a cel-shaded texture pack
    const ink_on = settings.ink_outlines and self.pack_style.ink_edges;
    // the clear color is written as is (sRGB): scale it roughly like the linear sky
    const sky_scale = std.math.pow(f32, skyBrightness(settings), 1.0 / 2.2);
    const sky = [3]f32{ settings.sky_color[0] * sky_scale, settings.sky_color[1] * sky_scale, settings.sky_color[2] * sky_scale };
    beginRendering(
        device,
        cmd,
        scene_extent,
        if (scene_target) |t| t.view else self.swapchain.image_views[image_index],
        .{ .clear = sky },
        self.depth.view,
        // kept for the depth pyramid, and for the world's rendering after the ink
        build_pyramid or ink_on,
    );

    self.voxel.bind(cmd, frame_index, scene_extent, &self.arena, .solid, cut.slope > 0);
    self.voxel.drawBatch(cmd, solid_draws);
    self.gpu_timer.mark(cmd, frame_index, .world);
    self.overlay.draw(cmd, &self.voxel, frame_index, scene_extent, .world, items_range);
    if (settings.skybox) self.sky_pipeline.draw(
        cmd,
        &self.voxel,
        frame_index,
        &view,
        settings.fov_deg,
        aspect,
    );
    // blended last, over the sky too
    self.voxel.bind(cmd, frame_index, scene_extent, &self.arena, .translucent, false);
    self.voxel.drawBatch(cmd, translucent_draws);
    if (order_marks) |marks| {
        self.overlay.draw(cmd, &self.voxel, frame_index, scene_extent, .xray, marks.faint);
        self.overlay.draw(cmd, &self.voxel, frame_index, scene_extent, .decal, marks.blocks);
    }
    self.overlay.draw(cmd, &self.voxel, frame_index, scene_extent, .decal, crack_range);
    self.overlay.draw(cmd, &self.voxel, frame_index, scene_extent, .decal, ghosts_range);
    self.overlay.draw(cmd, &self.voxel, frame_index, scene_extent, .xray, faint_range);
    self.overlay.draw(cmd, &self.voxel, frame_index, scene_extent, .decal, route_range);
    // through everything, so the whole order can be followed
    if (order_marks) |marks| {
        self.overlay.draw(cmd, &self.voxel, frame_index, scene_extent, .xray, marks.dots);
    }
    if (ink_on) self.drawInk(
        cmd,
        if (scene_target) |t| t.view else self.swapchain.image_views[image_index],
        scene_extent,
        build_pyramid,
        .{
            .render_scale = if (scene_target != null) settings.renderScale() else 1,
            .near = Camera.near_plane,
            .view_distance = drawn.viewDistance(),
            .light = ambientBrightness(settings),
            .pixel_angle = 2 * @tan(std.math.degreesToRadians(settings.fov_deg) / 2) /
                @as(f32, @floatFromInt(scene_extent.height)),
        },
    );
    self.outline.bind(cmd, &self.voxel, frame_index);
    if (menu.screen == null) {
        if (self.outlinedCell()) |cell| self.outlineBlock(cmd, cell);
    }

    if (scene_target) |t| {
        device.cmdEndRendering(cmd);
        if (build_pyramid) self.pyramid.build(cmd, &self.depth);
        t.blitTo(cmd, self.swapchain.images[image_index], swap_extent);
        const ui_depth = &self.ui_depth.?;
        ui_depth.transition(cmd);
        beginRendering(
            device,
            cmd,
            swap_extent,
            self.swapchain.image_views[image_index],
            .load,
            ui_depth.view,
            false,
        );
        setViewport(device, cmd, swap_extent);
        // the outline's pipeline, for the crosshair
        self.outline.bind(cmd, &self.voxel, frame_index);
    }
    if (self.playing and self.settings.camera_view == .first) self.outline.drawCrosshair(cmd, swap_extent);
    self.overlay.draw(cmd, &self.voxel, frame_index, swap_extent, .screen, hud_range);
    if (figure_rect) |r| if (figure_range.count > 0) {
        // within the window, as clearing must be
        const x0: u32 = @intFromFloat(std.math.clamp(
            r.x,
            0,
            @as(f32, @floatFromInt(swap_extent.width)),
        ));
        const y0: u32 = @intFromFloat(std.math.clamp(
            r.y,
            0,
            @as(f32, @floatFromInt(swap_extent.height)),
        ));
        const x1: u32 = @intFromFloat(std.math.clamp(
            r.x + r.w,
            0,
            @as(f32, @floatFromInt(swap_extent.width)),
        ));
        const y1: u32 = @intFromFloat(std.math.clamp(
            r.y + r.h,
            0,
            @as(f32, @floatFromInt(swap_extent.height)),
        ));
        if (x1 > x0 and y1 > y0) self.overlay.clearDepth(cmd, .{
            .offset = .{ .x = @intCast(x0), .y = @intCast(y0) },
            .extent = .{ .width = x1 - x0, .height = y1 - y0 },
        });
        self.overlay.draw(cmd, &self.voxel, frame_index, swap_extent, .figure, figure_range);
    };
    self.overlay.draw(cmd, &self.voxel, frame_index, swap_extent, .screen, cursor_range);
    self.ui_pipeline.draw(cmd, frame_index, swap_extent, ui_vertices.len);

    self.gpu_timer.mark(cmd, frame_index, .scene);
    self.phases.lap(.record, self.backend.nanoTime());

    // dvui draws on top, inside the same rendering scope
    try self.renderer.beginFrame(cmd, swap_extent);
    try self.win.begin(self.backend.nanoTime());
    // the debug windows are hidden behind the menus
    var actions: debug_ui.Actions = .{};
    if (menu.screen == null and settings.show_debug) actions = debug_ui.draw(settings, game, &self.actions, .{
        .frame_ms = self.frame_ms,
        .camera = camera,
        .biome = world.terrain.biomeName(
            @intFromFloat(@floor(camera.position[0])),
            @intFromFloat(@floor(camera.position[2])),
        ),
        .world = world.stats,
        .lod = self.lod.stats,
        .cull = if (self.ctx.multi_draw_indirect) self.cull_stats else null,
        .arena_used = self.arena.used,
        .arena_capacity = self.arena.capacity,
        .view_limit = &self.view_limit,
        .target = self.target,
        .target_light = if (self.target) |hit| blk: {
            const p = hit.adjacent();
            break :blk world.getLight(p[0], p[1], p[2]);
        } else null,
        .load_speed = &self.load_speed,
    });
    if (!self.worldOnly() and menu.screen == null) perf.draw(&self.perf_history, &settings.show_perf);
    if (debug_was_open and !settings.show_debug and !settings.show_perf and
        !self.playing and self.in_world and menu.screen == null and game.seat().screen == null and
        !self.command_line.open)
    {
        self.setPlaying(true);
    }
    _ = try self.win.end(.{});
    const recorded = try self.renderer.endFrame();
    self.gpu_timer.mark(cmd, frame_index, .ui);
    self.phases.lap(.ui, self.backend.nanoTime());

    device.cmdEndRendering(cmd);
    if (build_pyramid) {
        // built after the world's own rendering scope, when it has one
        if (scene_target == null) self.pyramid.build(cmd, &self.depth);
        self.cull_history = .{ .view_proj = view_proj, .camera_pos = view.position };
    } else self.cull_history = null;
    self.gpu_timer.mark(cmd, frame_index, .pyramid);
    if (capture) try self.record.?.copy(
        device,
        self.arena.gpu.?.memory,
        cmd,
        self.swapchain.images[image_index],
        swap_extent,
    ) else transitionImage(
        device,
        cmd,
        self.swapchain.images[image_index],
        .color_attachment_optimal,
        .present_src_khr,
    );
    try device.endCommandBuffer(cmd);

    // submit (dvui's texture upload prepass, if any, goes first)
    var cmd_infos: [2]vk.CommandBufferSubmitInfo = undefined;
    var cmd_count: u32 = 0;
    if (recorded.prepass) |prepass| {
        cmd_infos[cmd_count] = .{ .command_buffer = prepass, .device_mask = 0 };
        cmd_count += 1;
    }
    cmd_infos[cmd_count] = .{ .command_buffer = recorded.main, .device_mask = 0 };
    cmd_count += 1;

    const render_finished = self.swapchain.render_finished[image_index];
    try device.queueSubmit2(self.ctx.graphics_queue, &.{.{
        .wait_semaphore_info_count = 1,
        .p_wait_semaphore_infos = &.{.{
            .semaphore = frame.image_available,
            .value = 0,
            .stage_mask = .{ .color_attachment_output = true },
            .device_index = 0,
        }},
        .command_buffer_info_count = cmd_count,
        .p_command_buffer_infos = &cmd_infos,
        .signal_semaphore_info_count = 1,
        .p_signal_semaphore_infos = &.{.{
            .semaphore = render_finished,
            .value = 0,
            .stage_mask = .{ .all_commands = true },
            .device_index = 0,
        }},
    }}, frame.in_flight);
    var recorded_all = false;
    if (capture) {
        _ = try device.waitForFences(&.{frame.in_flight}, .true, std.math.maxInt(u64));
        recorded_all = try self.record.?.save(
            gpa,
            self.io,
            swap_extent,
            self.swapchain.surface_format.format,
        );
    }

    const present_result = device.queuePresentKHR(self.ctx.present_queue, &.{
        .wait_semaphore_count = 1,
        .p_wait_semaphores = &.{render_finished},
        .swapchain_count = 1,
        .p_swapchains = &.{self.swapchain.handle},
        .p_image_indices = &.{image_index},
    }) catch |err| switch (err) {
        error.OutOfDateKHR => vk.Result.error_out_of_date_khr,
        else => return err,
    };
    if (present_result != .success) self.needs_recreate = true;
    if (recorded_all) return false;

    // a joined world is the host's to change
    if (actions.regenerate and self.savesLocally()) {
        // the player stays with the world it was in, and returns to where it was in the new one
        saveGame(world, camera, settings, game);
        try world.regenerate(&self.arena, settings.seed, self.frame_counter, .disk);
        try self.lod.clear(&self.arena, self.frame_counter);
        game.spawn = spawnPoint(world);
        restorePlayer(world, camera, settings, game);
        // a new world: the loading screen until the terrain around the player is in
        self.last_column = null;
        self.last_save_ns = now_ns;
    }
    switch (menu_action) {
        .none => {},
        .play => |picked_world| {
            // a new world starts in the mode picked; a saved one in the mode it was saved in
            if (picked_world.creative) |creative| game.setMode(if (creative) .creative else .survival);
            if (picked_world.seed != world.terrain.seed) {
                settings.seed = picked_world.seed;
                try world.regenerate(&self.arena, settings.seed, self.frame_counter, .disk);
                try self.lod.clear(&self.arena, self.frame_counter);
                game.spawn = spawnPoint(world);
                // a new world: the loading screen until the terrain around the player is in
                self.last_column = null;
            }
            restorePlayer(world, camera, settings, game);
            self.banner.clear();
            self.in_world = true;
            self.resetOrbit();
            // written now, so the world is listed even if the game doesn't exit cleanly
            saveGame(world, camera, settings, game);
            self.last_save_ns = now_ns;
            menu.screen = null;
            self.setPlaying(true);
        },
        .back_to_game => {
            menu.screen = null;
            self.setPlaying(true);
        },
        .show_debug => {
            settings.show_debug = true;
            menu.screen = null;
        },
        .toggle_peaceful => self.queue(.{ .set_peaceful = !game.peaceful }),
        .cycle_difficulty => self.queue(.{ .set_difficulty = game.difficulty.next() }),
        .skin_changed => {
            saveSkinChoice(self.io, self.saves_dir, menu.skinName());
            self.applySkin();
        },
        .texture_pack_changed => self.applyTexturePack(),
        .controls_changed => saveControls(self.io, gpa, self.saves_dir, &self.bindings),
        .graphics_closed => saveGraphics(self.io, gpa, self.saves_dir, settings),
        .to_title => {
            saveGame(world, camera, settings, game);
            // the players still here are saved, and told the game stopped
            if (self.session) |session| {
                session.release(world, game);
                session.destroy();
            }
            self.session = null;
            menu.notice_len = 0;
            self.in_world = false;
            gpa.free(menu.worlds);
            menu.worlds = listWorlds(self.io, gpa, self.saves_dir);
            menu.new_seed = menu_ui.seedFrom(now_ns);
            menu.screen = .title;
        },
        .open_lan => if (self.session == null) {
            if (net.Session.host(gpa, self.io, net.protocol.default_port)) |session| {
                self.session = session;
                self.applySkin();
                menu.notice_len = 0;
            } else |err| {
                log.err("opening to LAN failed: {t}", .{err});
                menu.setNotice("Couldn't open to LAN: {t}", .{err});
            }
        },
        .join => if (self.session == null) {
            menu.notice_len = 0;
            if (!net.protocol.validName(menu.name())) {
                menu.setNotice("Pick a name of 1 to 16 letters, digits or symbols.", .{});
            } else if (net.protocol.parseAddress(menu.address())) |address| {
                if (net.Session.join(gpa, self.io, address, menu.name())) |session| {
                    self.session = session;
                    self.applySkin();
                } else |err| {
                    log.err("joining failed: {t}", .{err});
                    menu.setNotice("Couldn't join: {t}", .{err});
                }
            } else |_| {
                menu.setNotice("That isn't an IP address (with an optional :port).", .{});
            }
        },
        .cancel_join => try self.leaveGame(.join, now_ns),
        .disconnect => try self.leaveGame(.title, now_ns),
        .quit => return false,
    }
    const autosave_due = now_ns - self.last_save_ns > autosave_interval_ns;
    if (self.in_world and self.savesLocally() and autosave_due) {
        saveGame(world, camera, settings, game);
        if (self.session) |session| session.savePlayers(world, game);
        self.last_save_ns = now_ns;
    }
    if (actions.go_to_biome) |i| {
        var buf: [64]u8 = undefined;
        // the names are typed with underscores
        var name_buf: [48]u8 = undefined;
        const name = Terrain.biome_names[i];
        const n = @min(name.len, name_buf.len);
        for (name[0..n], name_buf[0..n]) |char, *out| out.* = if (char == ' ') '_' else char;
        const typed = name_buf[0..n];
        const line = std.fmt.bufPrint(&buf, "/locate biome {s}", .{typed}) catch unreachable;
        self.submitCommand(line, true);
    }
    if (actions.volume_changed) {
        self.sounds.setGain(settings.master_volume);
    }
    if (self.bench) |*b| {
        const was_flying = b.flying();
        if (b.frame(
            &world.stats,
            &self.lod.stats,
            world.nearProgress(camera.position, loading_radius, world_config),
            if (self.ctx.multi_draw_indirect) self.cull_stats else null,
            gpu_times,
            self.arena.used,
            &self.view_limit,
            dt_ms,
            now_ns,
        )) return false;
        // through the queue, since the game is running
        if (b.flying() and !was_flying) {
            self.queue(.{ .set_flying = true });
            self.queue(.{ .teleport = self.overMountains() });
        }
    }
    self.phases.lap(.present, self.backend.nanoTime());
    self.perf_history.push(.{
        .frame_ms = dt_ms,
        .cpu = self.phases.take(),
        .gpu = gpu_times,
    });

    self.frame_counter += 1;
    return true;
}

const autosave_interval_ns = 30 * std.time.ns_per_s;
/// chunks around joined players a host generates in a frame at most, on the main thread
const kept_chunks_per_frame = 4;

const Autostart = enum { none, host_play, host_open, join };

/// Playing in someone else's game: the host runs the player's steps, this one predicts.
fn joined(self: *const App) bool {
    const session = self.session orelse return false;
    return !session.isHost();
}

/// Whether this game's world is its own, to save: not one joined over the network.
fn savesLocally(self: *const App) bool {
    const session = self.session orelse return true;
    return session.isHost();
}

fn netStatus(self: *const App) menu_ui.Net {
    const session = self.session orelse return .offline;
    return switch (session.status()) {
        .hosting => |h| .{ .hosting = .{ .port = h.port, .players = h.players } },
        .joining => |j| .{ .joining = .{ .received = j.received, .total = j.total } },
        .playing => .joined,
    };
}

/// Leaves a game joined over the network (or stops joining one) for the menu `screen`,
/// with the last world played here behind it again.
fn leaveGame(self: *App, screen: menu_ui.Screen, now_ns: i128) !void {
    const session = self.session orelse return;
    if (session.isHost()) return;
    session.destroy();
    self.session = null;
    const menu = &self.menu;
    const world = &self.world;
    if (self.in_world) {
        // the joined world is dropped; the saved one comes back
        if (menu.worlds.len > 0) self.settings.seed = menu.worlds[0].seed;
        try world.regenerate(&self.arena, self.settings.seed, self.frame_counter, .disk);
        try self.lod.clear(&self.arena, self.frame_counter);
        self.game.spawn = spawnPoint(world);
        restorePlayer(world, &self.camera, &self.settings, &self.game);
    }
    self.in_world = false;
    self.game.seat().screen = null;
    menu.new_seed = menu_ui.seedFrom(now_ns);
    menu.screen = screen;
    self.setPlaying(false);
}

/// What `net.Session.update` asks of the game.
const NetContext = struct {
    app: *App,
    world: *World,
    game: *Game,
    area: game_input.Step.AreaSize,
    edits: []const net.protocol.Edit,
    pose: net.protocol.Pose,
    creative: bool,
    spawn: [3]f64,
    time_of_day: f32,

    /// The host's world arrived: start it, empty but for its seed, as a new player.
    /// Its edited chunks follow, and the world is shown once they're all in (`ready`).
    pub fn welcome(self: NetContext, w: net.protocol.Welcome) !void {
        const app = self.app;
        app.settings.seed = w.seed;
        try app.world.regenerate(&app.arena, w.seed, app.frame_counter, .memory);
        try app.lod.clear(&app.arena, app.frame_counter);
        // a new world: the loading screen until the terrain around the player is in
        app.last_column = null;
        app.game.spawn = w.spawn;
        app.game.setMode(if (w.creative) .creative else .survival);
        // nothing is saved for a joined world, so this starts a new player
        restorePlayer(&app.world, &app.camera, &app.settings, &app.game);
        app.banner.clear();
        app.in_world = true;
        app.resetOrbit();
    }

    pub fn ready(self: NetContext) void {
        const app = self.app;
        app.menu.screen = null;
        app.menu.notice_len = 0;
        app.setPlaying(true);
    }

    pub fn commandResult(self: NetContext, result: net.protocol.CommandResult) void {
        self.app.applyCommandResult(result.text, result.found, result.teleport);
    }

    pub fn chat(self: NetContext, name: []const u8, text: []const u8) void {
        self.app.showChat(name, text);
    }

    pub fn joined(self: NetContext, name: []const u8) void {
        self.app.sayFmt("{s} joined", .{name});
    }

    pub fn left(self: NetContext, name: []const u8) void {
        self.app.sayFmt("{s} left", .{name});
    }

    pub fn setTimeOfDay(self: NetContext, hours: f32) void {
        self.app.settings.time_of_day = hours;
    }

    pub fn predict(
        self: NetContext,
        kind: game_input.Step.Kind,
        tick: game_input.TickInput,
    ) !void {
        try net.steps.predict(self.game, self.world, .{ .kind = kind, .tick = tick }, self.area);
    }

    /// Past a few blocks (a respawn, a teleport) the view jumps with it.
    pub fn corrected(self: NetContext, by: [3]f64) void {
        const app = self.app;
        const d: @Vector(3, f64) = by;
        app.net_correction += d;
        const off = app.net_correction;
        if (@reduce(.Add, off * off) > 4 * 4) app.net_correction = @splat(0);
    }

    pub fn heard(self: NetContext, events: Game.TickEvents) void {
        self.app.net_events.add(events);
    }
};

/// The input of every physics step, kept in memory and written to `path` on exit
/// (game/input.zig has the format). The world is fresh from its seed (nothing is
/// saved), so `zig build replay` can play it again from the same start.
const InputLog = struct {
    path: []const u8,
    out: std.Io.Writer.Allocating,
    steps: u64 = 0,
    /// the world of the first step; a recording holds one world
    seed: u64 = 0,
    /// writing failed (out of memory), or another world started: the rest isn't kept
    stopped: bool = false,

    /// Adds `step`; the first one also writes where the player starts, in `game`.
    fn add(self: *InputLog, seed: u64, game: *const Game, step: game_input.Step) void {
        if (self.stopped) return;
        if (self.steps > 0 and seed != self.seed) {
            log.warn("another world started; the input recorded stops at the first", .{});
            self.stopped = true;
            return;
        }
        self.seed = seed;
        self.write(seed, game, step) catch {
            log.err("recording the input ran out of memory; it stops here", .{});
            self.stopped = true;
        };
    }

    fn write(self: *InputLog, seed: u64, game: *const Game, step: game_input.Step) !void {
        if (self.steps == 0) try (game_input.Recording{
            .seed = seed,
            .position = game.bodyConst().motion.position,
            .spawn = game.spawn,
            .creative = game.seatConst().mode == .creative,
            .flying = game.bodyConst().flying,
            .peaceful = game.peaceful,
            .difficulty = game.difficulty,
        }).writeHeader(&self.out.writer);
        try step.write(&self.out.writer);
        self.steps += 1;
    }

    /// Writes the file, if any step was played, and frees the input. Logs how `game`
    /// ended up, as `zig build replay` prints it, to compare.
    fn finish(self: *InputLog, io: std.Io, game: *const Game) void {
        defer self.out.deinit();
        if (self.steps == 0) return log.warn("no steps played; {s} isn't written", .{self.path});
        file_system.writeFile(
            io,
            file_system.cwd(),
            self.path,
            self.out.written(),
        ) catch |err| return log.err("writing {s} failed: {t}", .{ self.path, err });
        log.info("recorded {d} steps of input in {s}", .{ self.steps, self.path });
        // another world was played after: this one's end isn't known
        if (self.stopped) return;
        const p = game.bodyConst().motion.position;
        log.info("ended at {d:.3} {d:.3} {d:.3}, digest {x:0>16}", .{ p[0], p[1], p[2], game.digest() });
    }
};

/// The world as the game changes it (`Game.dig` and `Game.use`), noting the blocks set
/// for the other players.
const EditLog = net.steps.EditLog(*World);

/// how fast the title screen's camera turns, in degrees per second
const title_turn_speed = 2;

/// The saved worlds, for the title screen; none (logged) when they can't be listed.
/// Free the result with `gpa`.
fn listWorlds(io: std.Io, gpa: std.mem.Allocator, saves: ?std.Io.Dir) []const Save.WorldInfo {
    const dir = saves orelse return &.{};
    return Save.listWorlds(io, gpa, dir) catch |err| {
        log.err("listing the saved worlds failed: {t}", .{err});
        return &.{};
    };
}

/// `saves/` next to the executable, created when missing; null (logged) when that fails.
fn openSavesDir(io: std.Io, gpa: std.mem.Allocator) ?std.Io.Dir {
    return file_system.openSavesDir(io, gpa) catch |err| {
        log.err("no folder for saves ({t}); the world won't be saved", .{err});
        return null;
    };
}

/// Writes the edited chunks, the player, and the chests, furnaces and dropped items; failures are
/// logged, not fatal.
fn saveGame(
    world: *World,
    camera: *const Camera,
    settings: *const Settings,
    game: *const Game,
) void {
    world.saveAll() catch |err| log.err("saving the world failed: {t}", .{err});
    // what's in an open screen's crafting grid and on the cursor counts as carried
    const seat = game.seatConst();
    var inventory = seat.inventory;
    for (seat.craft ++ [1]@import("game.zig").Stack{seat.cursor}) |stack| _ = inventory.addStack(stack);
    const player = game.bodyConst();
    world.savePlayer(.{
        .position = player.motion.position,
        .yaw = camera.yaw,
        .pitch = camera.pitch,
        .flying = player.flying,
        .time_of_day = settings.time_of_day,
        .creative = seat.mode == .creative,
        .health = game.healthConst().points,
        .hunger = game.hungerConst().points,
        .inventory = inventory,
        .peaceful = game.peaceful,
        .difficulty = game.difficulty,
        .random = game.randomState(),
    }) catch |err| log.err("saving the player failed: {t}", .{err});
    saveBlueprint(world, game) catch |err| log.err("saving the blueprint failed: {t}", .{err});
    saveSettlements(world, game) catch |err| log.err("saving the settlements failed: {t}", .{err});
    var entities: std.ArrayList(u8) = .empty;
    defer entities.deinit(game.allocator);
    game.encodeEntities(&entities) catch |err| {
        log.err("saving chests, furnaces and dropped items failed: {t}", .{err});
        return;
    };
    world.saveEntities(entities.items) catch |err| log.err(
        "saving chests, furnaces and dropped items failed: {t}",
        .{err},
    );
}

fn saveBlueprint(world: *World, game: *const Game) !void {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(game.allocator);
    try game.blueprint.encode(&game.registry, &data);
    try world.saveBlueprint(data.items);
}

fn saveSettlements(world: *World, game: *const Game) !void {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(game.allocator);
    try game.settlements.encode(&game.registry, game.allocator, &data);
    try world.saveSettlements(data.items);
}

/// The world's saved settlements and villagers, or none.
fn restoreSettlements(world: *World, game: *Game) void {
    game.terrain = world.terrain;
    const data = world.savedSettlements(game.allocator) orelse return;
    defer game.allocator.free(data);
    game.settlements.decode(&game.registry, data) catch |err| {
        log.err("settlements.dat is damaged ({t}); some settlements or villagers are lost", .{err});
    };
}

/// The world's saved blueprint, or an empty one.
fn restoreBlueprint(world: *World, game: *Game) void {
    game.blueprint.clear(&game.registry);
    const data = world.savedBlueprint(game.allocator) orelse return;
    defer game.allocator.free(data);
    game.blueprint.decode(&game.registry, data) catch |err| {
        log.err("blueprint.dat is damaged ({t}); the blueprint is lost", .{err});
    };
}

/// The world's saved chests, furnaces and dropped items, or none.
fn restoreEntities(world: *World, game: *Game) void {
    game.containers.clear(&game.registry);
    const data = world.savedEntities(game.allocator) orelse return;
    defer game.allocator.free(data);
    game.decodeEntities(data) catch |err| {
        log.err(
            "entities.dat is damaged ({t}); some chests, furnaces or dropped items are lost",
            .{err},
        );
    };
}

/// Puts the player where the world's save left it, with its peaceful setting, or at the
/// spawn point with an empty hotbar and peaceful off in a new world (keeping the game mode).
fn restorePlayer(
    world: *World,
    camera: *Camera,
    settings: *Settings,
    game: *Game,
) void {
    restoreBlueprint(world, game);
    game.seat().mining = null;
    game.seat().break_held = false;
    // shades, dropped items, chests and furnaces; the save brings all but the shades back
    game.clearEntities();
    game.seat().screen = null;
    game.seat().craft = @splat(.{});
    game.seat().cursor = .{};
    game.seat().container = null;
    game.health().hurt_timer = 0;
    restoreEntities(world, game);
    restoreSettlements(world, game);
    // shades are gone, so the player's body stays put from here on
    const player = game.body();
    const saved = world.savedPlayer() orelse {
        player.* = .init(game.spawn);
        camera.position = player.eye(1);
        game.health().* = .full(Game.max_health);
        game.hunger().* = .{ .points = Game.max_hunger };
        game.seat().inventory = .{};
        game.setMode(game.seat().mode);
        game.setPeaceful(false);
        game.setDifficulty(.medium);
        game.seedRandom(world.terrain.seed);
        return;
    };
    player.* = .init(saved.position);
    camera.yaw = saved.yaw;
    camera.pitch = saved.pitch;
    camera.position = player.eye(1);
    settings.time_of_day = saved.time_of_day;
    game.health().points = if (saved.health == 0) Game.max_health else @min(saved.health, Game.max_health);
    game.hunger().* = .{ .points = @min(saved.hunger, Game.max_hunger) };
    game.seat().inventory = saved.inventory;
    game.setMode(if (saved.creative) .creative else .survival);
    game.setPeaceful(saved.peaceful);
    game.setDifficulty(saved.difficulty);
    if (saved.random) |random| game.setRandomState(random) else game.seedRandom(world.terrain.seed);
    if (game.seat().mode == .creative) player.setFlying(saved.flying);
}

/// On the terrain near the origin, away from cave entrances.
fn spawnPoint(world: *const World) @Vector(3, f64) {
    const x, const h, const z = world.terrain.spawnColumn(0, 0);
    return .{ @as(f64, @floatFromInt(x)) + 0.5, @floatFromInt(h + 1), @as(f64, @floatFromInt(z)) + 0.5 };
}

/// Brightness of dropped items from the light where they are, like the chunk shader's.
const ItemLight = struct {
    world: *const World,
    daylight: f32,

    pub fn at(self: ItemLight, p: @Vector(3, f64)) f32 {
        const x: i32 = @intFromFloat(@floor(p[0]));
        const y: i32 = @intFromFloat(@floor(p[1] + 0.1));
        const z: i32 = @intFromFloat(@floor(p[2]));
        const light = self.world.getLight(x, y, z) orelse 0xf0;
        const sky = @as(f32, @floatFromInt(light >> 4)) / 15 * std.math.lerp(
            night_ambient,
            1,
            self.daylight,
        );
        const block = @as(f32, @floatFromInt(light & 0xf)) / 15;
        const level = @max(sky, block);
        return 0.05 + 0.95 * level / (4 - 3 * level);
    }
};

/// SDL3 only `dlopen`s leaf names ("libvulkan.1.dylib", ...) when hunting for the Vulkan
/// loader, and modern dyld no longer searches /usr/local/lib for those, so a LunarG or
/// Homebrew install is never found. Load it from an absolute path ourselves;
/// `SDL_CreateWindow` then reuses the already-loaded library. Returns whether we loaded it.
fn loadVulkanLibrary(environ: *std.process.Environ.Map) bool {
    if (builtin.os.tag != .macos) return false;
    // SDL reads this hint from the environment itself, so let an explicit override win.
    if (environ.get("SDL_VULKAN_LIBRARY") != null) return false;

    if (environ.get("VULKAN_SDK")) |sdk| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.mem.printSentinel(&buf, "{s}/lib/libvulkan.1.dylib", .{sdk}, 0)) |path| {
            if (c.SDL_Vulkan_LoadLibrary(path.ptr)) {
                log.info("loaded Vulkan loader from {s}", .{path});
                return true;
            }
        } else |_| {}
    }

    // A loader is preferred over MoltenVK directly, since it provides the validation
    // layers. Homebrew comes first: it is rolling, while the LunarG system install is a
    // one-shot that tends to go stale, and a MoltenVK below 1.3 only reports Vulkan 1.2
    // and gets rejected by `pickPhysicalDevice`.
    const candidates = [_][*:0]const u8{
        "/opt/homebrew/lib/libvulkan.1.dylib", // brew install vulkan-loader
        "/usr/local/lib/libvulkan.1.dylib", // LunarG SDK, system-global install
        "/opt/homebrew/lib/libMoltenVK.dylib", // brew install molten-vk
        "/usr/local/lib/libMoltenVK.dylib",
    };
    for (candidates) |path| {
        if (c.SDL_Vulkan_LoadLibrary(path)) {
            log.info("loaded Vulkan loader from {s}", .{path});
            return true;
        }
    }

    // fall through: let SDL_CreateWindow try its own defaults and report its own error
    log.warn("no Vulkan loader found; install the Vulkan SDK or set SDL_VULKAN_LIBRARY", .{});
    return false;
}

/// The atlas of the pack `name` in assets/textures/packs, and how to shade with it.
fn loadBlockTextures(
    assets: *const Assets,
    uploader: Texture.Uploader,
    name: []const u8,
) !struct { Texture, texture_pack.Style } {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const atlas = try assets.read(try texture_pack.path(&buf, name, texture_pack.atlas_file));
    defer assets.gpa.free(atlas);
    const tile = try texture_pack.tileSize(atlas);
    var style: texture_pack.Style = .{};
    if (try assets.readOptional(try texture_pack.path(&buf, name, texture_pack.style_file))) |text| {
        defer assets.gpa.free(text);
        const z = try assets.gpa.allocSentinel(u8, text.len, 0);
        defer assets.gpa.free(z);
        @memcpy(z, text);
        style = texture_pack.Style.parse(assets.gpa, z) catch |err| blk: {
            log.err("{s}/{s}/{s} doesn't parse ({t}); shading it plainly", .{
                texture_pack.dir,
                name,
                texture_pack.style_file,
                err,
            });
            break :blk .{};
        };
    }
    return .{ try Texture.initAtlas(uploader, atlas, tile, Tile.count), style };
}

fn playerInput(settings: *const Settings, bindings: *const controls.Bindings) Player.Input {
    var key_count: c_int = 0;
    const keys = c.SDL_GetKeyboardState(&key_count);
    const down: controls.Held = .{
        .keys = keys[0..@intCast(key_count)],
        .buttons = c.SDL_GetMouseState(null, null),
    };
    var input: Player.Input = .{ .fly_speed = settings.move_speed };
    if (bindings.held(.move_right, down)) input.right += 1;
    if (bindings.held(.move_left, down)) input.right -= 1;
    if (bindings.held(.move_forward, down)) input.forward += 1;
    if (bindings.held(.move_back, down)) input.forward -= 1;
    if (bindings.held(.jump, down)) input.up += 1;
    if (bindings.held(.descend, down)) input.up -= 1;
    input.jump = bindings.held(.jump, down);
    input.sprint = bindings.held(.sprint, down);
    return input;
}

/// The area a physics step sees (world/Area.zig): `step_area_radius` columns around the
/// player's, no farther than the distance drawn, in the layers the world loads.
fn stepArea(self: *const App) game_input.Step.AreaSize {
    const settings = &self.settings;
    return .{
        .radius = @intCast(std.math.clamp(self.view_limit.drawn, 0, step_area_radius)),
        .min_y = @intCast(std.math.clamp(settings.min_chunk_y, -128, 127)),
        .max_y = @intCast(std.math.clamp(settings.max_chunk_y, -128, 127)),
    };
}

/// Adds `command` for the next physics step; one that doesn't fit is dropped.
fn queue(self: *App, command: game_input.Command) void {
    if (!self.actions.push(command)) log.warn("too many presses waiting; {t} is dropped", .{command});
}

/// What a press of an action's input does while playing: the game's actions are queued
/// for the next physics step (`Game.tick`), the App's own (views and windows) happen now.
/// Held actions (moving, jumping, sprinting) are read each frame by `playerInput` instead.
fn actionPressed(self: *App, action: controls.Action) void {
    const game = &self.game;
    const orbit = self.orbiting();
    switch (action) {
        .break_block => if (orbit) self.orbitUse() else self.queue(.break_start),
        .place_block => if (orbit) self.orbitWalk() else self.queue(.place),
        .pick_block => self.queue(.pick),
        .throw_item => self.queue(.throw),
        .inventory => self.queue(.open_inventory),
        .toggle_fly => self.queue(.toggle_fly),
        .toggle_mode => self.queue(.{ .set_mode = if (game.seat().mode == .creative) .survival else .creative }),
        .toggle_peaceful => self.queue(.{ .set_peaceful = !game.peaceful }),
        .camera_view => self.setView(self.settings.camera_view.next()),
        .camera_lock => if (self.orbiting()) {
            self.orbit.locked = !self.orbit.locked;
        },
        .build_mode => if (orbit) {
            self.drag = null;
            self.orbit.toggleMode(.build);
        },
        .blueprint_mode => if (orbit) {
            self.drag = null;
            self.orbit.toggleMode(.blueprint);
        },
        .settlement_mode => if (orbit) {
            self.drag = null;
            self.orbit.toggleMode(.settlement);
        },
        .build_blueprint => if (orbit) {
            if (self.game.blueprint.count() == 0) {
                self.command_line.say("Nothing is planned to build", self.backend.nanoTime());
            } else {
                const building = self.game.blueprint.building;
                self.clearOrders();
                self.game.blueprint.building = building;
                self.game.blueprint.toggleBuilding(&self.game.registry);
            }
        },
        .blueprint_shape => if (orbit and self.orbit.mode == .blueprint) {
            if (self.plan_tool == .building) {
                self.plan_material = self.plan_material.next();
            } else self.plan_shape = self.plan_shape.next();
        },
        .blueprint_clear => if (orbit and self.orbit.mode == .blueprint) {
            self.drag = null;
            self.plan_tool = if (self.plan_tool == .clear) .place else .clear;
        },
        .blueprint_copy => if (orbit and self.orbit.mode == .blueprint) self.nextCopyTool(),
        .blueprint_turn => if (orbit and self.orbit.mode == .blueprint) {
            if (self.plan_tool == .building) {
                self.plan_turns +%= 1;
            } else self.game.blueprint.copy.turn();
        },
        .blueprint_buildings => if (orbit and self.orbit.mode == .blueprint) {
            self.drag = null;
            self.plan_tool = if (self.plan_tool == .building) .place else .building;
        },
        .blueprint_help => {
            const settings = &self.settings;
            const shown = if (orbit and self.orbit.mode == .blueprint)
                &settings.blueprint_help
            else
                &settings.controls_help;
            shown.* = !shown.*;
        },
        .toggle_borderless => self.toggleBorderless(),
        .debug_window => self.settings.show_debug = !self.settings.show_debug,
        .chat, .command => {
            self.command_line.start(if (action == .chat) .chat else .command);
            // the player stops, and the mouse is free, while typing
            self.setPlaying(false);
        },
        .move_forward,
        .move_back,
        .move_left,
        .move_right,
        .jump,
        .descend,
        .sprint,
        .hotbar_slots,
        .hotbar_scroll,
        .pause,
        => {},
    }
}

/// A mouse button in the third-person camera, where they have uses of their own,
/// whatever they are bound to.
fn orbitPressed(self: *App, button: c.SDL_MouseButtonEvent) void {
    const density = c.SDL_GetWindowPixelDensity(self.window);
    // hidden while turning the camera, the mouse is where it was before
    if (!self.orbit.rotating) self.mouse = .{ button.x * density, button.y * density };
    // not onto what the controls hide, though the camera still turns
    if (button.button != c.SDL_BUTTON_MIDDLE and self.controls_rect.contains(self.mouse)) {
        if (button.button == c.SDL_BUTTON_LEFT) self.pickBuilding();
        return;
    }
    switch (button.button) {
        c.SDL_BUTTON_LEFT => self.orbitUse(),
        c.SDL_BUTTON_RIGHT => self.orbitWalk(),
        c.SDL_BUTTON_MIDDLE => {
            self.orbit.rotating = true;
            self.updateMouse();
        },
        else => if (self.bindings.actionFor(mouseInput(button.button))) |action| {
            self.actionPressed(action);
        },
    }
}

/// Says what the third-person camera is set to, with the keys for it, and how much the
/// player has left to do.
fn orbitNote(self: *const App, ui: *widgets.Ui, width: f32, height: f32) void {
    var keys: [4][16]u8 = undefined;
    const settle = self.bindings.get(.settlement_mode).name(&keys[3]);
    const build = self.bindings.get(.build_mode).name(&keys[0]);
    const lock = self.bindings.get(.camera_lock).name(&keys[1]);
    const start = self.bindings.get(.build_blueprint).name(&keys[2]);
    const planned = self.game.blueprint.count();
    // the blueprint's own orders are counted with it
    var told: usize = 0;
    for (self.game.ordersConst().items()) |next| {
        const planned_too = switch (next) {
            .place => |p| p.planned,
            .dig => |cell| self.game.blueprint.building and
                self.game.blueprint.clears(&self.game.registry, cell),
            .take, .store, .rise => true,
            .walk => false,
        };
        if (!planned_too) told += 1;
    }

    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var gap: []const u8 = "";
    const next_gap = "   |   ";
    switch (self.orbit.mode) {
        .normal => {},
        .build => {
            out.print("Build mode ({s} to leave)", .{build}) catch {};
            gap = next_gap;
        },
        .settlement => {
            out.print("Settlement mode ({s} to leave)", .{settle}) catch {};
            gap = next_gap;
        },
        .blueprint => {
            // its controls are on the right
            out.print("Blueprint", .{}) catch {};
            gap = next_gap;
        },
    }
    if (self.game.blueprint.building) {
        out.print("{s}Building, {d} to go", .{ gap, planned }) catch {};
        if (self.orbit.mode != .blueprint) out.print(" ({s} to pause)", .{start}) catch {};
        gap = next_gap;
    } else if (self.orbit.mode == .blueprint and planned > 0) {
        out.print("{s}{d} planned", .{ gap, planned }) catch {};
        gap = next_gap;
    }
    if (told > 0) {
        out.print("{s}{d} order{s} left (Esc to stop)", .{
            gap,
            told,
            if (told == 1) "" else "s",
        }) catch {};
        gap = next_gap;
    }
    if (!self.orbit.locked) out.print("{s}Camera unlocked ({s} to lock)", .{ gap, lock }) catch {};
    if (out.end > 0) _ = hud.modeNote(ui, width, height, out.buffered());
}

/// nothing drawn there
const no_rect: widgets.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

/// What the banner says the changes of.
const Modes = struct {
    mode: Game.Mode,
    peaceful: bool,
    flying: bool,

    fn of(game: *const Game) Modes {
        return .{
            .mode = game.seatConst().mode,
            .peaceful = game.peaceful,
            .flying = game.bodyConst().flying,
        };
    }
};

/// Shows a banner for what changed since `before`, whatever changed it.
fn announce(self: *App, before: Modes) void {
    const now: Modes = .of(&self.game);
    if (now.mode != before.mode) {
        // survival also ends flying, which goes without saying
        self.banner.show(switch (now.mode) {
            .creative => "Creative mode",
            .survival => "Survival mode",
        });
    } else if (now.peaceful != before.peaceful) {
        self.banner.show(if (now.peaceful) "Peaceful on" else "Peaceful off");
    } else if (now.flying != before.flying) {
        if (!now.flying) return self.banner.show("Flying off");
        var keys: [2][16]u8 = undefined;
        var buf: [96]u8 = undefined;
        self.banner.show(std.fmt.bufPrint(&buf, "Flying on: {s} up, {s} down", .{
            self.bindings.get(.jump).name(&keys[0]),
            self.bindings.get(.descend).name(&keys[1]),
        }) catch "Flying on");
    }
}

/// The player's controls on the left; blueprint mode has its own on the right.
fn drawControls(self: *App, batch: *sprites.Batch, ui: *widgets.Ui, height: f32) void {
    const orbit = self.orbiting();
    if (orbit and self.orbit.mode == .blueprint) return;
    var list: controls_help.List = .{};
    list.build(&self.bindings, .{
        .orbit = orbit,
        .build = self.orbit.mode == .build,
        .settlement = self.orbit.mode == .settlement,
        .locked = self.orbit.locked,
        .creative = self.game.seat().mode == .creative,
        .flying = self.game.bodyConst().flying,
        .shown = self.settings.controls_help,
    });
    self.controls_rect = hud.controlsRect(height, hud.helpBoxSize(ui, list.lines()));
    hud.helpBox(batch, ui, self.controls_rect, list.lines());
}

/// What the list in blueprint mode shows: what the building picked takes, or the plan.
fn planNeeds(self: *const App, buf: []Blueprint.Need) []Blueprint.Need {
    return if (self.plan_tool == .building)
        Blueprint.buildingNeeds(self.planBuilding(), buf)
    else
        Blueprint.needs(&self.game.registry, buf);
}

/// The catalog of buildings on the left, each with its size and beds.
fn drawCatalog(self: *App, batch: *sprites.Batch, ui: *widgets.Ui, height: f32) void {
    const catalog = &structures.catalog;
    var bufs: [catalog.len][64]u8 = undefined;
    var lines: [catalog.len]hud.HelpLine = undefined;
    const picked = self.planBuilding().structure;
    for (catalog, &bufs, &lines, 0..) |*structure, *buf, *line, i| {
        const size = structure.size();
        const beds = structure.beds();
        var out: std.Io.Writer = .fixed(buf);
        out.print("{s}, {d} x {d}", .{ structure.name, size[0], size[2] }) catch {};
        if (beds > 0) out.print(", {d} bed{s}", .{ beds, if (beds == 1) "" else "s" }) catch {};
        line.* = .{
            .keys = if (i == 0 or catalog[i - 1].group != structure.group) structure.group.name() else "",
            .does = out.buffered(),
            .lit = structure == picked,
        };
    }
    self.controls_rect = hud.controlsRect(height, hud.helpBoxSize(ui, &lines));
    hud.helpBox(batch, ui, self.controls_rect, &lines);
}

/// Blueprint mode's palette, and on the right its controls and what the plan takes.
fn drawPlanHud(
    self: *App,
    batch: *sprites.Batch,
    ui: *widgets.Ui,
    width: f32,
    height: f32,
) void {
    const inventory = &self.game.seat().inventory;
    var kinds_buf: [@import("game.zig").Inventory.size]ItemId = undefined;
    const kinds = hud.blockKinds(inventory, &kinds_buf);
    hud.palette(
        batch,
        width,
        height,
        kinds,
        self.planItem(),
        self.mouse,
    );

    // a building is for builders, if it's on a settlement's land
    const planning_building = self.plan_tool == .building;
    const registry = &self.game.registry;
    const at = (if (planning_building) self.buildingSpot() else null) orelse
        pathfind.cellAt(self.game.bodyConst().motion.position);
    const settlement = if (planning_building) Settlements.around(registry, at) else null;
    if (planning_building) self.drawCatalog(batch, ui, height);

    var keys: [8][16]u8 = undefined;
    const help_key = self.bindings.get(.blueprint_help).name(&keys[2]);
    const removing = if (self.drag) |drag| drag.does == .erase else modHeld(c.SDL_KMOD_CTRL);
    const equal = modHeld(c.SDL_KMOD_SHIFT);
    const tool = self.plan_tool;
    var shape_buf: [32]u8 = undefined;
    const shape_line: hud.HelpLine = .{
        .keys = self.bindings.get(.blueprint_shape).name(&keys[3]),
        .does = std.fmt.bufPrint(
            &shape_buf,
            "Shape: {s}",
            .{self.plan_shape.name(equal)},
        ) catch "Shape",
    };
    const equal_line: hud.HelpLine = .{ .keys = "Shift + drag", .does = "Equal sides", .lit = equal };
    const height_line: hud.HelpLine = .{ .keys = "Wheel in a drag", .does = "Higher or lower" };
    const copy_key = self.bindings.get(.blueprint_copy).name(&keys[4]);
    const last_copy = self.game.blueprint.copy.parts.items.len > 0;
    const clear_key = self.bindings.get(.blueprint_clear).name(&keys[6]);
    var material_buf: [32]u8 = undefined;
    const buildings_key = self.bindings.get(.blueprint_buildings).name(&keys[7]);
    const tool_lines: [5]hud.HelpLine = switch (tool) {
        .place => .{
            .{ .keys = "Left click / drag", .does = "Place blocks" },
            shape_line,
            equal_line,
            .{ .keys = copy_key, .does = "Copy" },
            .{ .keys = clear_key, .does = "Clear the ground" },
        },
        .clear => .{
            .{ .keys = "Left click / drag", .does = "Mark blocks to dig", .lit = true },
            height_line,
            shape_line,
            equal_line,
            .{ .keys = clear_key, .does = "Stop clearing" },
        },
        .copy => .{
            .{ .keys = "Left drag", .does = "Copy what is there", .lit = true },
            height_line,
            equal_line,
            .{ .keys = copy_key, .does = if (last_copy) "Paste the last copy" else "Stop copying" },
            .{ .keys = clear_key, .does = "Clear the ground" },
        },
        .stamp => .{
            .{ .keys = "Left click", .does = "Paste the copy", .lit = true },
            .{
                .keys = self.bindings.get(.blueprint_turn).name(&keys[5]),
                .does = "Turn it around",
            },
            .{ .keys = "Mouse wheel", .does = "Zoom" },
            .{ .keys = copy_key, .does = "Stop pasting" },
            .{ .keys = clear_key, .does = "Clear the ground" },
        },
        .building => .{
            .{ .keys = "Left click", .does = "Plan the building", .lit = true },
            .{ .keys = "Click or wheel on list", .does = "Pick a building" },
            .{
                .keys = self.bindings.get(.blueprint_turn).name(&keys[5]),
                .does = "Turn it around",
            },
            .{
                .keys = self.bindings.get(.blueprint_shape).name(&keys[3]),
                .does = std.fmt.bufPrint(
                    &material_buf,
                    "Material: {s}",
                    .{self.plan_material.name()},
                ) catch "Material",
            },
            .{
                .keys = "Below",
                .does = if (settlement != null) "Needed / in the chests" else "Needed / carried",
            },
        },
    };
    const all_lines = tool_lines ++ [_]hud.HelpLine{
        .{
            .keys = buildings_key,
            .does = if (planning_building) "Put the building away" else "Buildings",
        },
        .{ .keys = "Ctrl + click / drag", .does = "Remove blocks", .lit = removing },
        .{ .keys = "1-9 or the row below", .does = "Pick a block" },
        .{
            .keys = self.bindings.get(.build_blueprint).name(&keys[0]),
            .does = if (self.game.blueprint.building) "Pause building" else "Build it",
        },
        .{ .keys = "Esc", .does = "Cancel or go back" },
        .{ .keys = help_key, .does = "Hide these controls" },
    };
    const hidden_lines = [_]hud.HelpLine{
        .{ .keys = help_key, .does = "Show blueprint controls" },
    };
    const lines: []const hud.HelpLine = if (self.settings.blueprint_help)
        &all_lines
    else
        &hidden_lines;

    var needs_buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    const needs = self.planNeeds(&needs_buf);
    self.plan_column = .init(
        width,
        height,
        hud.helpBoxSize(ui, lines),
        needs.len,
        kinds.len,
    );
    var stock_buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    // the list may have become shorter
    self.plan_scroll = self.plan_column.scrolled(self.plan_scroll, 0, needs.len);
    hud.helpBox(batch, ui, self.plan_column.help, lines);
    hud.needList(
        batch,
        ui,
        height,
        self.plan_column,
        self.plan_scroll,
        needs,
        if (settlement) |e|
            .{ .stored = Settlements.stored(registry, &self.game.containers, e, &stock_buf) }
        else if (self.game.seat().mode == .creative)
            .{ .endless = inventory }
        else
            .{ .carried = inventory },
    );
}

/// Settlement mode's panel on the right: who lives in the settlement shown, and what is
/// in its chests.
fn drawSettlementHud(
    self: *App,
    batch: *sprites.Batch,
    ui: *widgets.Ui,
    width: f32,
    height: f32,
) void {
    const registry = &self.game.registry;
    var text_buf: [1024]u8 = undefined;
    var text: std.heap.FixedBufferAllocator = .init(&text_buf);
    var lines: [hud.panel_lines]hud.HelpLine = undefined;
    var n: usize = 0;
    var stock_buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    var stock: []Blueprint.Need = stock_buf[0..0];
    if (self.shownSettlement()) |e| {
        const about = Settlements.about(registry, e);
        lines[n] = .{ .keys = "Settlement", .does = std.fmt.allocPrint(
            text.allocator(),
            "{d} villager{s}, {d} bed{s}",
            .{
                about.villagers,
                if (about.villagers == 1) "" else "s",
                about.beds,
                if (about.beds == 1) "" else "s",
            },
        ) catch "" };
        n += 1;
        var it = registry.viewConst(.{Villager});
        while (it.next()) |who| {
            const own = it.get(Villager, who);
            if (n == lines.len) break;
            if (!own.livesAt(registry.storageConst(Settlements.Settlement).getConst(e).?.cell)) continue;
            const hungry = if (own.hungry()) ", hungry" else "";
            lines[n] = .{ .keys = own.name(), .does = if (own.lacks) |item|
                std.fmt.allocPrint(
                    text.allocator(),
                    "{s}{s}, needs {s}",
                    .{ own.doing(), hungry, item.displayName() },
                ) catch own.doing()
            else
                std.fmt.allocPrint(text.allocator(), "{s}{s}", .{ own.doing(), hungry }) catch own.doing() };
            n += 1;
        }
        stock = Settlements.stored(registry, &self.game.containers, e, &stock_buf);
    } else {
        lines[0] = .{ .keys = "No settlement", .does = "Place a hearth to found one" };
        n = 1;
    }
    hud.settlementPanel(batch, ui, width, height, lines[0..n], stock);
}

/// Outlines a block of the world.
fn outlineBlock(self: *const App, cmd: vk.CommandBuffer, block: [3]i32) void {
    const corner: @Vector(3, f64) = .{
        @floatFromInt(block[0]),
        @floatFromInt(block[1]),
        @floatFromInt(block[2]),
    };
    const origin: math.Vec3 = @floatCast(corner - self.view.position);
    self.outline.drawBlock(cmd, origin, self.widthAt(block));
}

/// Keys and typing while the command line is open; true if `event` was for it.
fn commandLineEvent(self: *App, event: c.SDL_Event) bool {
    const line = &self.command_line;
    switch (event.type) {
        c.SDL_EVENT_TEXT_INPUT => line.typeText(std.mem.span(event.text.text)),
        c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP, c.SDL_EVENT_MOUSE_WHEEL => {},
        c.SDL_EVENT_KEY_DOWN => {
            if (!event.key.repeat) line.keyDown();
            switch (event.key.scancode) {
                c.SDL_SCANCODE_ESCAPE => self.closeCommandLine(),
                c.SDL_SCANCODE_RETURN, c.SDL_SCANCODE_KP_ENTER => {
                    const typed = line.submit();
                    self.closeCommandLine();
                    if (typed) |text| self.submitLine(text);
                },
                c.SDL_SCANCODE_BACKSPACE => line.backspace(),
                c.SDL_SCANCODE_UP => line.recall(true),
                c.SDL_SCANCODE_DOWN => line.recall(false),
                else => {},
            }
        },
        c.SDL_EVENT_KEY_UP => {},
        else => return false,
    }
    return true;
}

fn closeCommandLine(self: *App) void {
    self.command_line.close();
    if (self.in_world and self.menu.screen == null) self.setPlaying(true);
}

/// Runs a typed line that starts with `/`, and says any other to everyone in the game.
fn submitLine(self: *App, text: []const u8) void {
    if (text[0] == '/') return self.submitCommand(text, false);
    const session = self.session orelse {
        self.command_line.say(
            "No one to talk to: open the world to LAN first.",
            self.backend.nanoTime(),
        );
        return;
    };
    session.sendChat(text);
    // a joined player's comes back from the host
    if (session.isHost()) self.showChat(net.protocol.host_name, text);
}

fn showChat(self: *App, name: []const u8, text: []const u8) void {
    self.sayFmt("<{s}> {s}", .{ name, text });
}

/// Shows a message above the hotbar; one too long is left out.
fn sayFmt(self: *App, comptime fmt: []const u8, args: anytype) void {
    var buf: [160]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    self.command_line.say(text, self.backend.nanoTime());
}

/// Runs a command line: here, single-player or when hosting; on the host when joined
/// to someone's game, whose answer comes back to `applyCommandResult`. With `travel`,
/// the player is taken to whatever `/locate` finds.
fn submitCommand(self: *App, line: []const u8, travel: bool) void {
    const creative = self.game.seat().mode == .creative;
    self.travel_pending = travel;
    if (creative and commands.isVillager(line)) return self.queue(.spawn_villager);
    if (self.session) |session| if (!session.isHost()) {
        session.sendCommand(line, creative);
        return;
    };
    const feet = self.game.bodyConst().motion.position;
    const result = commands.run(&self.world.terrain, feet, creative, line);
    self.applyCommandResult(result.text(), result.found, result.teleport);
}

/// Shows a command's answer, and moves the player where it says.
fn applyCommandResult(self: *App, text: []const u8, found: ?[3]f64, teleport: ?[3]f64) void {
    if (text.len > 0) self.command_line.say(text, self.backend.nanoTime());
    var to = teleport;
    if (self.travel_pending) {
        self.travel_pending = false;
        if (found) |f| to = f;
    }
    self.queue(.{ .teleport = to orelse return });
}

/// Starts the loading screen when the player arrived somewhere whose terrain isn't
/// ready (a world just entered, a teleport, a respawn), and ends it once the columns
/// around them are, or after `loading_timeout_s`.
fn updateLoading(self: *App, world_config: World.Config, now_ns: i128) void {
    if (!self.in_world) {
        self.last_column = null;
        self.loading = null;
        return;
    }
    const camera_pos = self.camera.position;
    const pos = Chunk.Pos.fromWorld(camera_pos);
    const column = [2]i32{ pos.x, pos.z };
    const jumped = if (self.last_column) |last|
        @max(@abs(column[0] - last[0]), @abs(column[1] - last[1])) > teleport_columns
    else
        true;
    self.last_column = column;
    // back to the player, so that the terrain there loads
    if (jumped) self.orbit.locked = true;
    const near = self.world.nearProgress(camera_pos, loading_radius, world_config);
    if (jumped and !near.done()) self.loading = .{
        .start_ns = now_ns,
        .progress = near,
    };
    const l = &(self.loading orelse return);
    l.progress = near;
    const timed_out = now_ns - l.start_ns > loading_timeout_s * std.time.ns_per_s;
    if (timed_out) log.warn("the terrain around the player took over {d} s to load", .{loading_timeout_s});
    if (near.done() or timed_out) self.loading = null;
}

/// The memory the world may use, with a mesh arena of `arena_bytes` now.
fn machine(self: *const App, arena_bytes: u64) ViewLimit.Machine {
    const gpu = self.ctx.memoryBudget();
    const ram_mib: u64 = @intCast(@max(c.SDL_GetSystemRAM(), 0));
    return .{
        .mesh_bytes = ViewLimit.meshBytes(.{
            .budget = gpu.budget,
            // without the driver's figure, at least the arena is known
            .usage = @max(gpu.usage, arena_bytes),
            .max_buffer = self.ctx.max_buffer_bytes,
            .arena = arena_bytes,
            .cap = self.mesh_budget,
        }),
        // half for the system and other programs
        .ram_bytes = (ram_mib << 20) / 2,
        .shared = self.ctx.properties.device_type != .discrete_gpu,
    };
}

/// The mesh arena's size, in quads, for the distance drawn.
fn arenaQuads(self: *const App) u32 {
    const view = &self.view_limit;
    const need = ViewLimit.meshNeed(view.drawn, view.column_bytes) +
        arena_reserve_quads * @sizeOf(MeshArena.Quad);
    const bytes = @max(@min(need, view.machine.mesh_bytes), min_arena_bytes);
    return @intCast(bytes / @sizeOf(MeshArena.Quad));
}

fn arenaBytes(self: *const App) u64 {
    return @as(u64, self.arena.capacity) * @sizeOf(MeshArena.Quad);
}

fn logViewLimit(self: *const App) void {
    const view = &self.view_limit;
    log.info("render distance: about {d} chunks fit ({d} MiB for meshes, {d} MiB of system memory{s})", .{
        view.fits,
        view.machine.mesh_bytes >> 20,
        view.machine.ram_bytes >> 20,
        if (view.machine.shared) ", shared" else "",
    });
}

/// After the world and the distant terrain took in their meshes: grows the mesh arena
/// when it runs low, and draws less far when it can't.
fn fitView(self: *App, camera_pos: @Vector(3, f64)) !void {
    const view = &self.view_limit;
    const stats = &self.world.stats;
    const settled = self.world.settled;
    // the arena before the last `grow` would count as another program's memory
    if (!self.arena.growing() and self.frame_counter % memory_poll_frames == 0) {
        const columns: u64 = @intCast((2 * view.drawn + 1) * (2 * view.drawn + 1));
        // a few columns say little
        const measured = settled and stats.range_quads > 0 and view.drawn >= 4;
        view.measure(
            self.machine(self.arenaBytes()),
            if (measured) stats.range_quads * @sizeOf(MeshArena.Quad) / columns else null,
        );
    }
    const waiting = stats.arena_full or self.lod.stats.arena_full;
    var out_of_room = false;
    if ((waiting or self.arena.low()) and !self.arena.growing()) {
        const grown = try self.growArena();
        out_of_room = waiting and !grown;
    }
    const before = view.drawn;
    const pos = Chunk.Pos.fromWorld(camera_pos);
    view.update(.{
        .column = .{ pos.x, pos.z },
        .out_of_room = out_of_room,
        .settled = settled,
        .used = @as(u64, self.arena.used + self.arena.reserve) * @sizeOf(MeshArena.Quad),
    });
    if (view.drawn < before) log.info(
        "no room for more meshes in {d} MiB: drawing {d} of {d} chunks",
        .{ self.arenaBytes() >> 20, view.drawn, view.wanted },
    );
}

/// Makes the mesh arena half as large again, or as large as the distance drawn needs;
/// false when the memory for a useful step isn't there.
fn growArena(self: *App) !bool {
    const capacity = self.arena.capacity;
    const most = self.view_limit.machine.mesh_bytes / @sizeOf(MeshArena.Quad);
    const larger: u32 = @intCast(@min(
        @max(@as(u64, capacity) + capacity / 2, self.arenaQuads()),
        most,
    ));
    // not worth copying everything for a few percent
    if (larger < capacity + capacity / 16) return false;
    if (!try self.arena.grow(larger, self.frame_counter)) {
        log.warn("no GPU memory for a {d} MiB mesh buffer", .{
            @as(u64, larger) * @sizeOf(MeshArena.Quad) >> 20,
        });
        self.mesh_budget = self.arenaBytes();
        self.view_limit.machine.mesh_bytes = self.arenaBytes();
        return false;
    }
    log.info("mesh buffer grown to {d} MiB", .{self.arenaBytes() >> 20});
    return true;
}

/// The loading tier for this machine, from its GPU and cores, or `--load-tier=` (low,
/// mid or high: for comparable benchmarks on different machines, such as CI's).
fn loadTier(self: *const App, given: ?LoadSpeed.Tier) LoadSpeed.Tier {
    if (given) |tier| {
        log.info("loading speed: {s} tier, from --load-tier", .{tier.name()});
        return tier;
    }
    const hardware: LoadSpeed.Hardware = .{
        .cpus = std.Thread.getCpuCount() catch 1,
        .discrete_gpu = self.ctx.properties.device_type == .discrete_gpu,
        .apple = self.ctx.appleGpu(),
        .gpu_memory_bytes = self.ctx.deviceLocalBytes(),
    };
    const tier = LoadSpeed.tierFor(hardware);
    log.info("loading speed: {s} tier ({d} cores, {s} GPU, {d} MiB of GPU memory)", .{
        tier.name(),
        hardware.cpus,
        if (hardware.apple) "Apple" else if (hardware.discrete_gpu) "discrete" else "integrated",
        hardware.gpu_memory_bytes >> 20,
    });
    return tier;
}

fn keyInput(scancode: c.SDL_Scancode) controls.Input {
    return .{ .key = @fromBackingInt(@intCast(@as(u16, @intCast(scancode)))) };
}

fn mouseInput(button: u8) controls.Input {
    return .{ .mouse = @fromBackingInt(@intCast(button)) };
}

comptime {
    // controls.Key numbers keys as SDL's scancodes do, and MouseButton as its buttons
    std.debug.assert(@backingInt(controls.Key.a) == c.SDL_SCANCODE_A);
    std.debug.assert(@backingInt(controls.Key.@"1") == c.SDL_SCANCODE_1);
    std.debug.assert(@backingInt(controls.Key.space) == c.SDL_SCANCODE_SPACE);
    std.debug.assert(@backingInt(controls.Key.f12) == c.SDL_SCANCODE_F12);
    std.debug.assert(@backingInt(controls.Key.up) == c.SDL_SCANCODE_UP);
    std.debug.assert(@backingInt(controls.Key.left_ctrl) == c.SDL_SCANCODE_LCTRL);
    std.debug.assert(@backingInt(controls.Key.right_alt) == c.SDL_SCANCODE_RALT);
    std.debug.assert(@backingInt(controls.MouseButton.middle) == c.SDL_BUTTON_MIDDLE);
    std.debug.assert(@backingInt(controls.MouseButton.right) == c.SDL_BUTTON_RIGHT);
    std.debug.assert(@backingInt(controls.MouseButton.x2) == c.SDL_BUTTON_X2);
}

const controls_file = "controls.zon";
/// largest settings file read from saves/
const max_settings_size = 64 * 1024;

/// where the texture pack worn is remembered, in saves/
const pack_file = "texture_pack.txt";

/// The index in `names` of the pack in saves/texture_pack.txt, else of the classic
/// pack, else 0.
fn loadPackChoice(io: std.Io, saves: ?std.Io.Dir, names: []const []const u8) usize {
    var buf: [256]u8 = undefined;
    const saved: []const u8 = if (saves) |dir|
        std.mem.trim(u8, dir.readFile(io, pack_file, &buf) catch "", " \r\n")
    else
        "";
    for ([_][]const u8{ saved, texture_pack.default_name }) |want| {
        for (names, 0..) |n, i| if (std.mem.eql(u8, n, want)) return i;
    }
    return 0;
}

/// Remembers the texture pack worn (null: none chosen) in saves/texture_pack.txt.
fn savePackChoice(io: std.Io, saves: ?std.Io.Dir, name: ?[]const u8) void {
    const dir = saves orelse return;
    replaceSaveFile(io, dir, pack_file, name orelse "");
}

/// The skin worn last time (saves/skin.txt holds its name) among `names`: its index
/// as `menu_ui.State.skin` has it, 0 (the built-in one) if it's gone.
fn loadSkinChoice(io: std.Io, saves: ?std.Io.Dir, names: []const []const u8) usize {
    const dir = saves orelse return 0;
    var buf: [256]u8 = undefined;
    const text = dir.readFile(io, skin_file, &buf) catch return 0;
    const name = std.mem.trim(u8, text, " \r\n");
    for (names, 1..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return 0;
}

/// Remembers the skin worn (null: the built-in one) in saves/skin.txt.
fn saveSkinChoice(io: std.Io, saves: ?std.Io.Dir, name: ?[]const u8) void {
    const dir = saves orelse return;
    replaceSaveFile(io, dir, skin_file, name orelse "");
}

/// The bindings in saves/controls.zon, or the defaults when there's none (or it can't
/// be read, which is logged).
fn loadControls(io: std.Io, gpa: std.mem.Allocator, saves: ?std.Io.Dir) controls.Bindings {
    const dir = saves orelse return .defaults;
    const text = file_system.readTextOptional(
        io,
        gpa,
        dir,
        controls_file,
        max_settings_size,
    ) catch |err| {
        log.err("reading saves/{s} failed: {t}; using the default controls", .{ controls_file, err });
        return .defaults;
    } orelse return .defaults;
    defer gpa.free(text);
    return controls.Bindings.parse(gpa, text) catch |err| {
        log.err("saves/{s} can't be read ({t}); using the default controls", .{ controls_file, err });
        return .defaults;
    };
}

/// Writes the bindings that differ from the defaults to saves/controls.zon; failures
/// are logged, not fatal.
fn saveControls(
    io: std.Io,
    gpa: std.mem.Allocator,
    saves: ?std.Io.Dir,
    bindings: *const controls.Bindings,
) void {
    const dir = saves orelse return;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    bindings.write(&out.writer) catch {
        log.err("saving the controls failed: out of memory", .{});
        return;
    };
    replaceSaveFile(io, dir, controls_file, out.written());
}

const graphics_file = "graphics.zon";

/// The Graphics screen's settings in saves/graphics.zon, or the defaults when there's
/// none (or it can't be read, which is logged).
fn loadGraphics(io: std.Io, gpa: std.mem.Allocator, saves: ?std.Io.Dir) Settings.Graphics {
    const dir = saves orelse return .{};
    const text = file_system.readTextOptional(
        io,
        gpa,
        dir,
        graphics_file,
        max_settings_size,
    ) catch |err| {
        log.err(
            "reading saves/{s} failed: {t}; using the default graphics",
            .{ graphics_file, err },
        );
        return .{};
    } orelse return .{};
    defer gpa.free(text);
    return Settings.Graphics.parse(gpa, text) catch |err| {
        log.err(
            "saves/{s} can't be read ({t}); using the default graphics",
            .{ graphics_file, err },
        );
        return .{};
    };
}

/// Writes the Graphics screen's settings to saves/graphics.zon; failures are logged,
/// not fatal.
fn saveGraphics(
    io: std.Io,
    gpa: std.mem.Allocator,
    saves: ?std.Io.Dir,
    settings: *const Settings,
) void {
    const dir = saves orelse return;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    settings.graphics().write(&out.writer) catch {
        log.err("saving the graphics settings failed: out of memory", .{});
        return;
    };
    replaceSaveFile(io, dir, graphics_file, out.written());
}

/// Replaces `name` in the saves folder with `data`; failures are logged, not fatal.
fn replaceSaveFile(io: std.Io, dir: std.Io.Dir, name: []const u8, data: []const u8) void {
    file_system.replaceFile(io, dir, name, data) catch |err| {
        log.err("writing saves/{s} failed: {t}", .{ name, err });
    };
}

/// Feeds an SDL event to the menus' widgets.
fn menuEvent(self: *App, event: c.SDL_Event) void {
    const input = &self.ui_input;
    const density = c.SDL_GetWindowPixelDensity(self.window);
    switch (event.type) {
        c.SDL_EVENT_MOUSE_MOTION => input.mouse = .{
            event.motion.x * density,
            event.motion.y * density,
        },
        c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
            if (input.button == null) input.button = event.button.button;
            if (event.button.button == c.SDL_BUTTON_LEFT) {
                input.mouse = .{ event.button.x * density, event.button.y * density };
                input.press();
            }
        },
        c.SDL_EVENT_MOUSE_BUTTON_UP => if (event.button.button == c.SDL_BUTTON_LEFT) {
            input.mouse = .{ event.button.x * density, event.button.y * density };
            input.release();
        },
        c.SDL_EVENT_MOUSE_WHEEL => input.wheel += event.wheel.y,
        c.SDL_EVENT_TEXT_INPUT => input.addText(std.mem.span(event.text.text)),
        c.SDL_EVENT_KEY_DOWN => {
            // the Controls screen rebinds to the first new key of a frame
            if (!event.key.repeat and input.key == null) input.key = @intCast(event.key.scancode);
            const ctrl = c.SDL_GetModState() & c.SDL_KMOD_CTRL != 0;
            switch (event.key.scancode) {
                c.SDL_SCANCODE_BACKSPACE => input.backspaces +|= 1,
                c.SDL_SCANCODE_RETURN, c.SDL_SCANCODE_KP_ENTER => input.enter = true,
                c.SDL_SCANCODE_ESCAPE => input.escape = true,
                c.SDL_SCANCODE_Z => if (ctrl) {
                    input.undo = true;
                },
                // paste into the focused field
                c.SDL_SCANCODE_V => if (ctrl and self.ui_memory.focus != 0) {
                    if (c.SDL_GetClipboardText()) |text| {
                        defer c.SDL_free(text);
                        input.addText(std.mem.span(text));
                    }
                },
                else => {},
            }
        },
        else => {},
    }
}

/// Starts or stops SDL's text input events (and any on-screen keyboard).
fn setTextInput(self: *App, on: bool) void {
    if (on == self.text_input_on) return;
    _ = if (on) c.SDL_StartTextInput(self.window) else c.SDL_StopTextInput(self.window);
    self.text_input_on = on;
}

/// Gives keys and buttons to the game, or takes them back for a screen, a menu or
/// another window.
fn setPlaying(self: *App, playing: bool) void {
    if (playing and self.orbiting()) {
        // where the mouse was left in the menu
        const density = c.SDL_GetWindowPixelDensity(self.window);
        var x: f32 = 0;
        var y: f32 = 0;
        _ = c.SDL_GetMouseState(&x, &y);
        self.mouse = .{ x * density, y * density };
    }
    self.playing = playing;
    if (!playing) {
        self.orbit.rotating = false;
        self.drag = null;
        self.breaking = false;
    }
    self.updateMouse();
}

/// Puts the window in `settings.display_mode`; when SDL can't, that becomes windowed.
fn applyDisplayMode(self: *App) void {
    if (!setDisplayMode(self.window, self.settings.display_mode)) {
        log.err("changing to {t} failed: {s}; staying windowed", .{
            self.settings.display_mode,
            c.SDL_GetError(),
        });
        self.settings.display_mode = .windowed;
        _ = c.SDL_SetWindowFullscreen(self.window, false);
    }
    self.display_mode = self.settings.display_mode;
}

/// False when SDL refuses (see `SDL_GetError`).
fn setDisplayMode(window: *c.SDL_Window, mode: Settings.DisplayMode) bool {
    switch (mode) {
        .windowed => return c.SDL_SetWindowFullscreen(window, false),
        // without a mode of its own, SDL's fullscreen is a borderless window
        .borderless => if (!c.SDL_SetWindowFullscreenMode(window, null)) return false,
        .fullscreen => {
            const desktop = c.SDL_GetDesktopDisplayMode(c.SDL_GetDisplayForWindow(window));
            if (desktop == null or !c.SDL_SetWindowFullscreenMode(window, desktop)) return false;
        },
    }
    return c.SDL_SetWindowFullscreen(window, true);
}

/// Whether a key switches between windowed and borderless: not in the benchmark, while
/// the Controls screen waits for a key, or when it types into a text field.
fn togglesBorderless(self: *const App, key: c.SDL_KeyboardEvent) bool {
    const input = keyInput(key.scancode);
    if (self.bindings.actionFor(input) != .toggle_borderless) return false;
    if (self.bench != null) return false;
    if (self.menu.screen == .controls and self.menu.controls.capturing != null) return false;
    return !self.text_input_on or input.key.isFunction();
}

/// Switches between windowed and borderless, now (the next frame applies it) and the
/// next time the game starts.
fn toggleBorderless(self: *App) void {
    self.settings.display_mode = self.settings.display_mode.toggled();
    saveGraphics(self.io, self.gpa, self.saves_dir, &self.settings);
}

/// Captures the mouse while it turns a camera, and frees it otherwise.
fn updateMouse(self: *App) void {
    const capture = self.playing and (!self.orbiting() or self.orbit.rotating);
    if (c.SDL_GetWindowRelativeMouseMode(self.window) == capture) return;
    _ = c.SDL_SetWindowRelativeMouseMode(self.window, capture);
}

/// Moves the free mouse to the middle of the window.
fn centerMouse(self: *App) void {
    var w: c_int = 0;
    var h: c_int = 0;
    _ = c.SDL_GetWindowSize(self.window, &w, &h);
    const x: f32 = @floatFromInt(@divTrunc(w, 2));
    const y: f32 = @floatFromInt(@divTrunc(h, 2));
    _ = c.SDL_WarpMouseInWindow(self.window, x, y);
    const density = c.SDL_GetWindowPixelDensity(self.window);
    self.mouse = .{ x * density, y * density };
}

fn isMouse(event_type: u32) bool {
    return switch (event_type) {
        c.SDL_EVENT_MOUSE_MOTION,
        c.SDL_EVENT_MOUSE_BUTTON_DOWN,
        c.SDL_EVENT_MOUSE_BUTTON_UP,
        c.SDL_EVENT_MOUSE_WHEEL,
        => true,
        else => false,
    };
}

/// Fog color and distance (in blocks) with the camera underwater.
const underwater_fog_color = [3]f32{ 0.02, 0.08, 0.2 };
const underwater_fog_end = 24;

/// Brightness of the sky and the ambient light at night, relative to the day.
const night_sky = 0.05;
const night_ambient = 0.08;

fn skyBrightness(settings: *const Settings) f32 {
    return std.math.lerp(night_sky, 1, settings.daylight());
}

fn ambientBrightness(settings: *const Settings) f32 {
    return std.math.lerp(night_ambient, 1, settings.daylight());
}

fn sceneUniforms(
    settings: *const Settings,
    view_proj: math.Mat4,
    underwater: bool,
    pack: *const texture_pack.Style,
    cut: Cutaway.Uniforms,
) VoxelPipeline.Scene {
    const sun_dir = math.fromDirection(settings.sunAzimuth(), settings.sunElevation());
    const fog = settings.fogRange() orelse .{ 0, 0 };
    const sky = skyBrightness(settings);
    const ambient = settings.ambient_intensity * ambientBrightness(settings);
    if (underwater) {
        var scene = sceneUniforms(settings, view_proj, false, pack, cut);
        scene.fog_color = .{ underwater_fog_color[0] * sky, underwater_fog_color[1] * sky, underwater_fog_color[2] * sky, 1 };
        scene.params[0] = 0;
        scene.params[1] = underwater_fog_end;
        // flat fog color instead of the sky gradient
        scene.params[3] = 0;
        return scene;
    }
    return .{
        .view_proj = view_proj,
        .sun_dir = .{ sun_dir[0], sun_dir[1], sun_dir[2], 0 },
        .sun_color = linearColor(settings.sun_color, settings.sun_intensity * settings.sunlight()),
        .sky_color = linearColor(settings.sky_color, ambient),
        .ground_color = linearColor(settings.ground_color, ambient),
        .fog_color = linearColor(settings.sky_color, sky),
        .params = .{ fog[0], fog[1], if (settings.ao_enabled) settings.ao_strength else 0, if (settings.skybox) 1 else 0 },
        .light = blk: {
            var light = linearColor(settings.block_light_color, settings.block_light_intensity);
            light[3] = sky;
            break :blk light;
        },
        .toon = .{ @floatFromInt(pack.light_bands), @floatFromInt(pack.span), 0, 0 },
        .spanning = pack.spanning,
        .cut_axis = cut.cut_axis,
        .cut_from = cut.cut_from,
        .cut_floor = cut.cut_floor,
    };
}

/// sRGB UI color to linear, scaled.
fn linearColor(srgb: [3]f32, intensity: f32) [4]f32 {
    var out: [4]f32 = .{ 0, 0, 0, 1 };
    for (srgb, 0..) |v, i| {
        const linear = if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
        out[i] = linear * intensity;
    }
    return out;
}

fn windowExtent(window: *c.SDL_Window) vk.Extent2D {
    var w: c_int = 0;
    var h: c_int = 0;
    _ = c.SDL_GetWindowSizeInPixels(window, &w, &h);
    return .{ .width = @intCast(@max(w, 0)), .height = @intCast(@max(h, 0)) };
}

/// Starts a rendering scope over all of `extent`: `color` cleared to an sRGB color or
/// loaded, and `depth` cleared, and kept for the depth pyramid when `store_depth`.
fn beginRendering(
    device: vk.DeviceProxy,
    cmd: vk.CommandBuffer,
    extent: vk.Extent2D,
    color: vk.ImageView,
    color_load: union(enum) { clear: [3]f32, load },
    depth: vk.ImageView,
    store_depth: bool,
) void {
    const clear = switch (color_load) {
        .clear => |rgb| rgb,
        .load => .{ 0, 0, 0 },
    };
    device.cmdBeginRendering(cmd, &.{
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = extent },
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = 1,
        .p_color_attachments = &.{.{
            .image_view = color,
            .image_layout = .color_attachment_optimal,
            .resolve_mode = .{},
            .resolve_image_layout = .undefined,
            .load_op = if (color_load == .load) .load else .clear,
            .store_op = .store,
            .clear_value = .{ .color = .{ .float_32 = .{ clear[0], clear[1], clear[2], 1 } } },
        }},
        .p_depth_attachment = &.{
            .image_view = depth,
            .image_layout = .depth_attachment_optimal,
            .resolve_mode = .{},
            .resolve_image_layout = .undefined,
            .load_op = .clear,
            .store_op = if (store_depth) .store else .dont_care,
            // reverse-Z: 0 is infinitely far away
            .clear_value = .{ .depth_stencil = .{ .depth = 0, .stencil = 0 } },
        },
    });
}

/// Draws the ink lines of the pack worn over the world drawn so far into `color`, in a
/// rendering scope of its own (the depth buffer is read), then resumes the world's
/// rendering scope: `color` and the depth buffer, both kept, depth stored only when
/// `store_depth`.
fn drawInk(
    self: *App,
    cmd: vk.CommandBuffer,
    color: vk.ImageView,
    extent: vk.Extent2D,
    store_depth: bool,
    view: InkPipeline.View,
) void {
    const device = self.ctx.device;
    device.cmdEndRendering(cmd);
    InkPipeline.transitionDepth(device, cmd, &self.depth, true);
    const color_attachment: vk.RenderingAttachmentInfo = .{
        .image_view = color,
        .image_layout = .color_attachment_optimal,
        .resolve_mode = .{},
        .resolve_image_layout = .undefined,
        .load_op = .load,
        .store_op = .store,
        .clear_value = .{ .color = .{ .float_32 = .{ 0, 0, 0, 0 } } },
    };
    device.cmdBeginRendering(cmd, &.{
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = extent },
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = 1,
        .p_color_attachments = &.{color_attachment},
    });
    setViewport(device, cmd, extent);
    self.ink.draw(cmd, self.pack_style, view);
    device.cmdEndRendering(cmd);
    InkPipeline.transitionDepth(device, cmd, &self.depth, false);
    device.cmdBeginRendering(cmd, &.{
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = extent },
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = 1,
        .p_color_attachments = &.{color_attachment},
        .p_depth_attachment = &.{
            .image_view = self.depth.view,
            .image_layout = .depth_attachment_optimal,
            .resolve_mode = .{},
            .resolve_image_layout = .undefined,
            .load_op = .load,
            .store_op = if (store_depth) .store else .dont_care,
            .clear_value = .{ .depth_stencil = .{ .depth = 0, .stencil = 0 } },
        },
    });
    setViewport(device, cmd, extent);
}

/// Draws to all of `extent`, as `VoxelPipeline.bind` sets it for the world.
fn setViewport(device: vk.DeviceProxy, cmd: vk.CommandBuffer, extent: vk.Extent2D) void {
    device.cmdSetViewport(cmd, 0, &.{.{
        .x = 0,
        .y = 0,
        .width = @floatFromInt(extent.width),
        .height = @floatFromInt(extent.height),
        .min_depth = 0,
        .max_depth = 1,
    }});
    device.cmdSetScissor(cmd, 0, &.{.{ .offset = .{ .x = 0, .y = 0 }, .extent = extent }});
}

fn transitionImage(
    device: vk.DeviceProxy,
    cmd: vk.CommandBuffer,
    image: vk.Image,
    old_layout: vk.ImageLayout,
    new_layout: vk.ImageLayout,
) void {
    const to_attachment = new_layout == .color_attachment_optimal;
    device.cmdPipelineBarrier2(cmd, &.{
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = &.{.{
            .src_stage_mask = .{ .color_attachment_output = true },
            .src_access_mask = if (to_attachment) .{} else .{ .color_attachment_write = true },
            .dst_stage_mask = if (to_attachment) .{ .color_attachment_output = true } else .{},
            .dst_access_mask = if (to_attachment) .{
                .color_attachment_write = true,
                .color_attachment_read = true,
            } else .{},
            .old_layout = old_layout,
            .new_layout = new_layout,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = image,
            .subresource_range = Swapchain.color_subresource_range,
        }},
    });
}
