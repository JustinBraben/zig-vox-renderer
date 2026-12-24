//! Vulkan instance, surface, physical/logical device and queues.
//!
//! Vulkan 1.3 with dynamic rendering and synchronization2. All vk types come from
//! dvui's Vulkan renderer so handles are interchangeable with it.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const c = @import("sdl3-c");
const VkRenderer = @import("dvui_vulkan_renderer");
pub const vk = VkRenderer.vulkan;

const log = std.log.scoped(.vulkan);

const VulkanContext = @This();

pub const api_version = vk.API_VERSION_1_3;
const enable_validation = builtin.mode == .debug;
const validation_layer = "VK_LAYER_KHRONOS_validation";

allocator: Allocator,

vkb: vk.BaseWrapper,
vki: *vk.InstanceWrapper,
vkd: *vk.DeviceWrapper,

instance: vk.InstanceProxy,
debug_messenger: vk.DebugUtilsMessengerEXT = .null,
surface: vk.SurfaceKHR,

physical_device: vk.PhysicalDevice,
properties: vk.PhysicalDeviceProperties,
memory_properties: vk.PhysicalDeviceMemoryProperties,

device: vk.DeviceProxy,
graphics_queue_index: u32,
present_queue_index: u32,
/// valid bits of timestamps written on the graphics queue; 0 when it has no timestamps
timestamp_valid_bits: u32,
/// `multiDrawIndirect` and `drawIndirectFirstInstance` are enabled: chunk draws go out as
/// one indirect draw per pass instead of one draw per chunk
multi_draw_indirect: bool,
/// `VK_EXT_memory_budget` is enabled (`memoryBudget`)
has_memory_budget: bool,
/// the largest buffer the device takes
max_buffer_bytes: u64,
graphics_queue: vk.Queue,
present_queue: vk.Queue,

var get_instance_proc_addr: vk.PfnGetInstanceProcAddr = undefined;

fn loader(instance: ?vk.Instance, name: [*:0]const u8) vk.PfnVoidFunction {
    return get_instance_proc_addr(instance, name);
}

pub fn init(allocator: Allocator, window: *c.SDL_Window) !VulkanContext {
    get_instance_proc_addr = @ptrCast(c.SDL_Vulkan_GetVkGetInstanceProcAddr() orelse return error.VulkanLoaderNotFound);

    var self: VulkanContext = undefined;
    self.allocator = allocator;
    self.vkb = .load(loader);

    try self.createInstance();
    errdefer self.destroyInstance();

    if (!c.SDL_Vulkan_CreateSurface(
        window,
        @ptrCast(self.instance.handle),
        null,
        @ptrCast(&self.surface),
    )) {
        log.err("SDL_Vulkan_CreateSurface failed: {s}", .{c.SDL_GetError()});
        return error.SurfaceCreationFailed;
    }
    errdefer self.instance.destroySurfaceKHR(self.surface, null);

    try self.pickPhysicalDevice();
    self.properties = self.instance.getPhysicalDeviceProperties(self.physical_device);
    self.memory_properties = self.instance.getPhysicalDeviceMemoryProperties(self.physical_device);
    {
        const families = try self.instance.getPhysicalDeviceQueueFamilyPropertiesAlloc(
            self.physical_device,
            allocator,
        );
        defer allocator.free(families);
        self.timestamp_valid_bits = families[self.graphics_queue_index].timestamp_valid_bits;
    }
    self.max_buffer_bytes = self.maxBufferBytes();
    log.info("using GPU: {s}", .{std.mem.sliceTo(&self.properties.device_name, 0)});

    try self.createLogicalDevice();

    return self;
}

pub fn deinit(self: *VulkanContext) void {
    self.device.destroyDevice(null);
    self.allocator.destroy(self.vkd);
    self.instance.destroySurfaceKHR(self.surface, null);
    self.destroyInstance();
}

/// The size of the largest device-local memory heap: the GPU's own memory on a
/// discrete GPU, shared memory on an integrated one.
pub fn deviceLocalBytes(self: *const VulkanContext) u64 {
    var most: u64 = 0;
    const heaps = self.memory_properties.memory_heaps[0..self.memory_properties.memory_heap_count];
    for (heaps) |heap| if (heap.flags.device_local) {
        most = @max(most, heap.size);
    };
    return most;
}

pub const MemoryBudget = struct {
    /// what this process can use before the system runs short
    budget: u64,
    /// what it uses now; 0 when the driver doesn't tell
    usage: u64,
};

/// The budget of the largest device-local heap, as it stands now, with other programs'
/// use taken off; without `VK_EXT_memory_budget`, half the heap.
pub fn memoryBudget(self: *const VulkanContext) MemoryBudget {
    const heaps = self.memory_properties.memory_heaps[0..self.memory_properties.memory_heap_count];
    var largest: ?usize = null;
    for (heaps, 0..) |heap, i| if (heap.flags.device_local) {
        if (largest == null or heap.size > heaps[largest.?].size) largest = i;
    };
    const heap = largest orelse return .{ .budget = 0, .usage = 0 };
    if (!self.has_memory_budget) return .{ .budget = heaps[heap].size / 2, .usage = 0 };
    var budget: vk.PhysicalDeviceMemoryBudgetPropertiesEXT = .{
        .heap_budget = @splat(0),
        .heap_usage = @splat(0),
    };
    var properties: vk.PhysicalDeviceMemoryProperties2 = .{
        .p_next = &budget,
        .memory_properties = undefined,
    };
    self.instance.getPhysicalDeviceMemoryProperties2(self.physical_device, &properties);
    return .{
        .budget = @min(budget.heap_budget[heap], heaps[heap].size),
        .usage = budget.heap_usage[heap],
    };
}

/// The largest buffer the device takes, in one allocation, that a shader can read whole
/// (the mesh arena is a storage buffer).
fn maxBufferBytes(self: *const VulkanContext) u64 {
    var buffer: vk.PhysicalDeviceMaintenance4Properties = .{ .max_buffer_size = 0 };
    var allocation: vk.PhysicalDeviceMaintenance3Properties = .{
        .p_next = &buffer,
        .max_per_set_descriptors = 0,
        .max_memory_allocation_size = 0,
    };
    var properties: vk.PhysicalDeviceProperties2 = .{
        .p_next = &allocation,
        .properties = undefined,
    };
    self.instance.getPhysicalDeviceProperties2(self.physical_device, &properties);
    return @min(
        buffer.max_buffer_size,
        allocation.max_memory_allocation_size,
        properties.properties.limits.max_storage_buffer_range,
    );
}

/// Whether the GPU is Apple's (vendor 0x106B), as it is under MoltenVK on a Mac.
pub fn appleGpu(self: *const VulkanContext) bool {
    return self.properties.vendor_id == 0x106B or builtin.os.tag == .macos;
}

fn createInstance(self: *VulkanContext) !void {
    var enabled_layers: std.ArrayList([*:0]const u8) = .empty;
    defer enabled_layers.deinit(self.allocator);

    var enabled_extensions: std.ArrayList([*:0]const u8) = .empty;
    defer enabled_extensions.deinit(self.allocator);

    var sdl_extension_count: u32 = 0;
    const sdl_extensions = c.SDL_Vulkan_GetInstanceExtensions(&sdl_extension_count) orelse {
        log.err("SDL_Vulkan_GetInstanceExtensions failed: {s}", .{c.SDL_GetError()});
        return error.MissingInstanceExtensions;
    };
    for (sdl_extensions[0..sdl_extension_count]) |ext| {
        try enabled_extensions.append(self.allocator, @ptrCast(ext));
    }

    var has_validation = false;
    if (enable_validation) {
        const layers = try self.vkb.enumerateInstanceLayerPropertiesAlloc(self.allocator);
        defer self.allocator.free(layers);
        for (layers) |layer| {
            if (std.mem.eql(u8, std.mem.sliceTo(&layer.layer_name, 0), validation_layer)) {
                try enabled_layers.append(self.allocator, validation_layer);
                try enabled_extensions.append(
                    self.allocator,
                    vk.instance_extensions.ext_debug_utils.name,
                );
                has_validation = true;
                break;
            }
        }
        if (!has_validation) log.warn(
            "{s} not available, running without validation",
            .{validation_layer},
        );
    }

    var has_portability = false;
    const extensions = try self.vkb.enumerateInstanceExtensionPropertiesAlloc(null, self.allocator);
    defer self.allocator.free(extensions);
    for (extensions) |extension| {
        const name = std.mem.sliceTo(&extension.extension_name, 0);
        if (std.mem.eql(u8, name, vk.instance_extensions.khr_portability_enumeration.name)) {
            try enabled_extensions.append(
                self.allocator,
                vk.instance_extensions.khr_portability_enumeration.name,
            );
            has_portability = true;
        }
    }

    const debug_info = debugMessengerCreateInfo();
    const handle = try self.vkb.createInstance(&.{
        .p_next = if (has_validation) &debug_info else null,
        .flags = .{ .enumerate_portability_khr = has_portability },
        .p_application_info = &.{
            .p_application_name = "zig-vox-renderer",
            .application_version = 0,
            .p_engine_name = "zig-vox-renderer",
            .engine_version = 0,
            .api_version = @bitCast(api_version),
        },
        .enabled_layer_count = @intCast(enabled_layers.items.len),
        .pp_enabled_layer_names = enabled_layers.items.ptr,
        .enabled_extension_count = @intCast(enabled_extensions.items.len),
        .pp_enabled_extension_names = enabled_extensions.items.ptr,
    }, null);

    self.vki = try self.allocator.create(vk.InstanceWrapper);
    self.vki.* = .load(handle, loader);
    self.instance = .init(handle, self.vki);

    self.debug_messenger = .null;
    if (has_validation) {
        self.debug_messenger = try self.instance.createDebugUtilsMessengerEXT(&debug_info, null);
    }
}

fn destroyInstance(self: *VulkanContext) void {
    if (self.debug_messenger != .null) self.instance.destroyDebugUtilsMessengerEXT(
        self.debug_messenger,
        null,
    );
    self.instance.destroyInstance(null);
    self.allocator.destroy(self.vki);
}

fn debugMessengerCreateInfo() vk.DebugUtilsMessengerCreateInfoEXT {
    return .{
        .message_severity = .{ .warning_ext = true, .error_ext = true },
        .message_type = .{
            .general_ext = true,
            .validation_ext = true,
            .performance_ext = true,
        },
        .pfn_user_callback = debugCallback,
    };
}

fn debugCallback(
    severity: vk.DebugUtilsMessageSeverityFlagsEXT,
    _: vk.DebugUtilsMessageTypeFlagsEXT,
    data: ?*const vk.DebugUtilsMessengerCallbackDataEXT,
    _: ?*anyopaque,
) callconv(vk.vulkan_call_conv) vk.Bool32 {
    const message: [*:0]const u8 = if (data) |d| d.p_message orelse "(null)" else "(null)";
    if (severity.error_ext) {
        log.err("{s}", .{message});
    } else {
        log.warn("{s}", .{message});
    }
    return .false;
}

fn pickPhysicalDevice(self: *VulkanContext) !void {
    const physical_devices = try self.instance.enumeratePhysicalDevicesAlloc(self.allocator);
    defer self.allocator.free(physical_devices);

    var fallback: ?struct { device: vk.PhysicalDevice, graphics: u32, present: u32 } = null;

    for (physical_devices) |handle| {
        const props = self.instance.getPhysicalDeviceProperties(handle);
        if (props.api_version < @as(u32, @bitCast(api_version))) {
            const got: vk.Version = @bitCast(props.api_version);
            log.warn("skipping {s}: reports Vulkan {d}.{d}.{d}, need {d}.{d} (on macOS that means MoltenVK older than 1.3)", .{
                std.mem.sliceTo(&props.device_name, 0),
                got.major,
                got.minor,
                got.patch,
                api_version.major,
                api_version.minor,
            });
            continue;
        }

        var has_swapchain = false;
        const extensions = try self.instance.enumerateDeviceExtensionPropertiesAlloc(
            handle,
            null,
            self.allocator,
        );
        defer self.allocator.free(extensions);
        for (extensions) |extension| {
            if (std.mem.eql(
                u8,
                std.mem.sliceTo(&extension.extension_name, 0),
                vk.device_extensions.khr_swapchain.name,
            )) {
                has_swapchain = true;
            }
        }
        if (!has_swapchain) continue;

        var surface_format_count: u32 = 0;
        _ = try self.instance.getPhysicalDeviceSurfaceFormatsKHR(
            handle,
            self.surface,
            &surface_format_count,
            null,
        );
        var present_mode_count: u32 = 0;
        _ = try self.instance.getPhysicalDeviceSurfacePresentModesKHR(
            handle,
            self.surface,
            &present_mode_count,
            null,
        );
        if (surface_format_count == 0 or present_mode_count == 0) continue;

        var graphics: ?u32 = null;
        var present: ?u32 = null;
        const queue_families = try self.instance.getPhysicalDeviceQueueFamilyPropertiesAlloc(
            handle,
            self.allocator,
        );
        defer self.allocator.free(queue_families);
        for (queue_families, 0..) |queue_family, i| {
            const index: u32 = @intCast(i);
            const supports_graphics = queue_family.queue_flags.graphics;
            const supports_present = try self.instance.getPhysicalDeviceSurfaceSupportKHR(
                handle,
                index,
                self.surface,
            ) == .true;
            // prefer a single family that does both
            if (supports_graphics and supports_present) {
                graphics = index;
                present = index;
                break;
            }
            if (graphics == null and supports_graphics) graphics = index;
            if (present == null and supports_present) present = index;
        }
        if (graphics == null or present == null) continue;

        // prefer discrete GPUs
        if (props.device_type == .discrete_gpu) {
            self.physical_device = handle;
            self.graphics_queue_index = graphics.?;
            self.present_queue_index = present.?;
            return;
        }
        if (fallback == null) fallback = .{
            .device = handle,
            .graphics = graphics.?,
            .present = present.?,
        };
    }

    const f = fallback orelse return error.NoSuitableDevice;
    self.physical_device = f.device;
    self.graphics_queue_index = f.graphics;
    self.present_queue_index = f.present;
}

fn createLogicalDevice(self: *VulkanContext) !void {
    var enabled_extensions: std.ArrayList([*:0]const u8) = .empty;
    defer enabled_extensions.deinit(self.allocator);
    try enabled_extensions.append(self.allocator, vk.device_extensions.khr_swapchain.name);

    const extensions = try self.instance.enumerateDeviceExtensionPropertiesAlloc(
        self.physical_device,
        null,
        self.allocator,
    );
    defer self.allocator.free(extensions);
    // Hard-coded: some vk.xml registries mark this extension disabled, so the generated
    // bindings may lack it, yet MoltenVK still reports it and requires it to be enabled.
    const portability_subset_name = "VK_KHR_portability_subset";
    for (extensions) |extension| {
        if (std.mem.eql(
            u8,
            std.mem.sliceTo(&extension.extension_name, 0),
            portability_subset_name,
        )) {
            try enabled_extensions.append(self.allocator, portability_subset_name);
        }
    }
    self.has_memory_budget = false;
    const budget_name = vk.device_extensions.ext_memory_budget.name;
    for (extensions) |extension| {
        if (!std.mem.eql(u8, std.mem.sliceTo(&extension.extension_name, 0), budget_name)) continue;
        try enabled_extensions.append(self.allocator, budget_name);
        self.has_memory_budget = true;
        break;
    }

    const priorities = [_]f32{1};
    const queue_infos = [_]vk.DeviceQueueCreateInfo{
        .{
            .queue_family_index = self.graphics_queue_index,
            .queue_count = 1,
            .p_queue_priorities = &priorities,
        },
        .{
            .queue_family_index = self.present_queue_index,
            .queue_count = 1,
            .p_queue_priorities = &priorities,
        },
    };

    const supported = self.instance.getPhysicalDeviceFeatures(self.physical_device);
    self.multi_draw_indirect = supported.multi_draw_indirect == .true and
        supported.draw_indirect_first_instance == .true;
    if (!self.multi_draw_indirect) log.warn("no multi-draw indirect, drawing chunks one by one", .{});
    const features: vk.PhysicalDeviceFeatures = .{
        .multi_draw_indirect = if (self.multi_draw_indirect) .true else .false,
        .draw_indirect_first_instance = if (self.multi_draw_indirect) .true else .false,
    };

    var vulkan13_features = vk.PhysicalDeviceVulkan13Features{
        .dynamic_rendering = .true,
        .synchronization_2 = .true,
        // `discard` compiles to OpDemoteToHelperInvocation for Vulkan 1.3 (required by 1.3)
        .shader_demote_to_helper_invocation = .true,
    };

    const handle = try self.instance.createDevice(self.physical_device, &.{
        .p_next = &vulkan13_features,
        .queue_create_info_count = if (self.graphics_queue_index == self.present_queue_index) 1 else 2,
        .p_queue_create_infos = &queue_infos,
        .enabled_extension_count = @intCast(enabled_extensions.items.len),
        .pp_enabled_extension_names = enabled_extensions.items.ptr,
        .p_enabled_features = &features,
    }, null);

    self.vkd = try self.allocator.create(vk.DeviceWrapper);
    errdefer self.allocator.destroy(self.vkd);
    self.vkd.* = .load(handle, self.vki.dispatch.vkGetDeviceProcAddr.?);
    self.device = .init(handle, self.vkd);

    self.graphics_queue = self.device.getDeviceQueue(self.graphics_queue_index, 0);
    self.present_queue = self.device.getDeviceQueue(self.present_queue_index, 0);
}
