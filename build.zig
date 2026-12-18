const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // dvui with our own (custom) backend; the Vulkan renderer is exposed as a separate module.
    const dvui_dep = b.dependency("dvui", .{
        .target = target,
        .optimize = optimize,
        .backend = .custom,
        .renderer = .vulkan_external,
        .libc = true,
        .@"stb-image" = true,
        .freetype = false,
        .@"tree-sitter" = false,
    });
    const dvui_mod = dvui_dep.module("dvui");
    const vk_renderer_mod = dvui_dep.module("dvui_vulkan_renderer");
    addDvuiVulkanShaders(b, dvui_dep, vk_renderer_mod);

    // SDL3 built from source
    const sdl3_dep = b.dependency("sdl3", .{
        .target = target,
        .optimize = optimize,
    });
    const sdl3_lib = sdl3_dep.artifact("SDL3");

    const sdl_translate_c = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/sdl3-c.h"),
        .target = target,
        .optimize = optimize,
    });
    sdl_translate_c.addIncludePath(sdl3_lib.getEmittedIncludeTree());
    const sdl_c_mod = sdl_translate_c.createModule();
    sdl_c_mod.linkLibrary(sdl3_lib);

    // custom dvui backend: SDL3 for platform/events, dvui's Vulkan renderer for drawing
    const backend_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/SdlVkBackend.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "dvui", .module = dvui_mod },
            .{ .name = "dvui_vulkan_renderer", .module = vk_renderer_mod },
            .{ .name = "sdl3-c", .module = sdl_c_mod },
        },
    });
    dvui_mod.addImport("backend", backend_mod);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "dvui", .module = dvui_mod },
            .{ .name = "dvui_vulkan_renderer", .module = vk_renderer_mod },
            .{ .name = "sdl3-c", .module = sdl_c_mod },
            .{ .name = "sdl_vk_backend", .module = backend_mod },
        },
    });
    const exe = b.addExecutable(.{
        .name = "zig_vox_renderer",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    // assets are loaded at startup from `assets/` next to the executable (see src/Assets.zig)
    addShader(b, optimize, "src/shaders/voxel.vert");
    addShader(b, optimize, "src/shaders/voxel.frag");
    addShader(b, optimize, "src/shaders/sky.vert");
    addShader(b, optimize, "src/shaders/sky.frag");
    addShader(b, optimize, "src/shaders/outline.vert");
    addShader(b, optimize, "src/shaders/outline.frag");
    addShader(b, optimize, "src/shaders/overlay.vert");
    addShader(b, optimize, "src/shaders/overlay.frag");
    b.installDirectory(.{
        .source_dir = b.path("assets/textures"),
        .install_dir = .bin,
        .install_subdir = "assets/textures",
    });

    // `zig build textures` regenerates the block atlas from tools/gen_textures.zig
    const gen_textures = b.addExecutable(.{
        .name = "gen_textures",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gen_textures.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{
                .{
                    .name = "block",
                    .module = b.createModule(.{ .root_source_file = b.path("src/world/block.zig") }),
                },
            },
        }),
    });
    const gen_textures_run = b.addRunArtifact(gen_textures);
    const atlas = gen_textures_run.addOutputFileArg("blocks.png");
    const update_atlas = b.addUpdateSourceFiles();
    update_atlas.addCopyFileToSource(atlas, "assets/textures/blocks.png");
    const textures_step = b.step("textures", "Regenerate assets/textures/blocks.png");
    textures_step.dependOn(&update_atlas.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// dvui's exported `dvui_vulkan_renderer` module (`.renderer = .vulkan_external`) embeds
/// `dvui.vert.spv` / `dvui.frag.spv` but dvui's build.zig doesn't attach them to that
/// module, only to its built-in wio one. Compile them the same way dvui does.
fn addDvuiVulkanShaders(
    b: *std.Build,
    dvui_dep: *std.Build.Dependency,
    renderer_mod: *std.Build.Module,
) void {
    // spirv32: spirv64 would require PhysicalStorageBufferAddresses and Int64
    const shader_target = b.resolveTargetQuery(.{
        .cpu_arch = .spirv32,
        .os_tag = .vulkan,
        .cpu_model = .{ .explicit = &std.Target.spirv.cpu.generic },
        .ofmt = .spirv,
    });
    for ([_][]const u8{ "vert", "frag" }) |stage| {
        const obj = b.addObject(.{
            .name = b.fmt("dvui.{s}", .{stage}),
            .root_module = b.createModule(.{
                .root_source_file = dvui_dep.path(b.fmt(
                    "src/backends/render/vulkan/dvui.{s}.zig",
                    .{stage},
                )),
                .target = shader_target,
                .optimize = .small,
            }),
            .use_llvm = false,
        });
        renderer_mod.addAnonymousImport(
            b.fmt("dvui.{s}.spv", .{stage}),
            .{ .root_source_file = obj.getEmittedBin() },
        );
    }
}

/// Compiles a GLSL shader to SPIR-V with glslc (from the Vulkan SDK) and installs it
/// as `bin/assets/shaders/<file name>.spv`, e.g. `voxel.vert.spv`.
fn addShader(b: *std.Build, optimize: std.builtin.OptimizeMode, source: []const u8) void {
    const name = b.fmt("{s}.spv", .{std.fs.path.basename(source)});
    const glslc = b.addSystemCommand(&.{ "glslc", "--target-env=vulkan1.3" });
    if (optimize != .debug) glslc.addArg("-O") else glslc.addArg("-g");
    glslc.addArg("-o");
    const spv = glslc.addOutputFileArg(name);
    glslc.addFileArg(b.path(source));
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        spv,
        .bin,
        b.fmt("assets/shaders/{s}", .{name}),
    ).step);
}
