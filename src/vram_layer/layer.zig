const std = @import("std");
const vk = @import("vulkan");
const rules = @import("rules.zig");

const gpa = std.heap.c_allocator;

const max_heaps = vk.VK_MAX_MEMORY_HEAPS;
const max_types = vk.VK_MAX_MEMORY_TYPES;
const max_pnext_walk: usize = 64;
const max_cmdline_bytes: usize = 16 * 1024;
const max_rules_file_bytes: usize = 64 * 1024;

const SpinLock = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *SpinLock) void {
        var spins: u32 = 0;
        while (!self.inner.tryLock()) {
            spins += 1;
            if (spins < 64) {
                std.atomic.spinLoopHint();
            } else {
                _ = std.os.linux.sched_yield();
                spins = 0;
            }
        }
    }

    fn unlock(self: *SpinLock) void {
        self.inner.unlock();
    }
};

const InstanceState = struct {
    next_gipa: vk.PFN_vkGetInstanceProcAddr,
    destroy_instance: vk.PFN_vkDestroyInstance,
    get_mem_props: vk.PFN_vkGetPhysicalDeviceMemoryProperties,
    get_mem_props2: vk.PFN_vkGetPhysicalDeviceMemoryProperties2,
    get_mem_props2_khr: vk.PFN_vkGetPhysicalDeviceMemoryProperties2KHR,
    create_device: vk.PFN_vkCreateDevice,
};

const AllocRecord = struct {
    heap_index: u32,
    size: u64,
};

const DeviceState = struct {
    lock: SpinLock = .{},
    next_gdpa: vk.PFN_vkGetDeviceProcAddr,
    destroy_device: vk.PFN_vkDestroyDevice,
    allocate_memory: vk.PFN_vkAllocateMemory,
    free_memory: vk.PFN_vkFreeMemory,
    mem_props: vk.VkPhysicalDeviceMemoryProperties,
    heap_caps: [max_heaps]u64 = @splat(0),
    heap_used: [max_heaps]u64 = @splat(0),
    allocs: std.AutoHashMapUnmanaged(u64, AllocRecord) = .empty,
    logged_cap_hit: bool = false,
};

const GlobalState = struct {
    lock: SpinLock = .{},
    rule_loaded: bool = false,
    rule: ?rules.Rule = null,
    instances: std.AutoHashMapUnmanaged(usize, *InstanceState) = .empty,
    devices: std.AutoHashMapUnmanaged(usize, *DeviceState) = .empty,
};

var global: GlobalState = .{};

fn dispatchKey(handle: ?*anyopaque) usize {
    const ptr: *const usize = @ptrCast(@alignCast(handle orelse return 0));
    return ptr.*;
}

fn loadActiveRule() ?rules.Rule {
    global.lock.lock();
    defer global.lock.unlock();
    if (global.rule_loaded) return global.rule;
    global.rule_loaded = true;
    global.rule = detectRule();
    return global.rule;
}

fn detectRule() ?rules.Rule {
    if (std.c.getenv("DISABLE_SKOLL_VRAM_LAYER")) |disabled| {
        if (std.mem.eql(u8, std.mem.span(disabled), "1")) return null;
    }

    const rules_path_c = std.c.getenv("SKOLL_VRAM_LIMITS_FILE") orelse return null;
    const rules_path = std.mem.span(rules_path_c);
    if (rules_path.len == 0) return null;

    var rules_buf: [max_rules_file_bytes]u8 = undefined;
    const rules_text = readSmallFile(rules_path, &rules_buf) orelse return null;
    if (rules_text.len == 0) return null;

    var cmd_buf: [max_cmdline_bytes]u8 = undefined;
    const cmd_raw = readSmallFile("/proc/self/cmdline", &cmd_buf) orelse
        readSmallFile("/proc/self/comm", &cmd_buf) orelse return null;
    const cmdline = rules.normalizeCmdline(cmd_raw);
    if (cmdline.len == 0) return null;

    return rules.matchRuleText(rules_text, cmdline);
}

fn readSmallFile(path: []const u8, buf: []u8) ?[]u8 {
    var path_z: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= path_z.len) return null;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;

    const fd_rc = std.os.linux.open(@ptrCast(&path_z), .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(fd_rc)) < 0) return null;
    const fd: i32 = @intCast(fd_rc);
    defer _ = std.os.linux.close(fd);

    var total: usize = 0;
    while (total < buf.len) {
        const read_rc = std.os.linux.read(fd, buf[total..].ptr, buf.len - total);
        const signed: isize = @bitCast(read_rc);
        if (signed <= 0) break;
        total += @intCast(signed);
    }
    return buf[0..total];
}

fn findInstanceLink(p_next: ?*const anyopaque) ?*vk.VkLayerInstanceCreateInfo {
    var cur = p_next;
    var steps: usize = 0;
    while (cur != null and steps < max_pnext_walk) : (steps += 1) {
        const header: *const vk.VkBaseInStructure = @ptrCast(@alignCast(cur.?));
        if (header.sType == vk.VK_STRUCTURE_TYPE_LOADER_INSTANCE_CREATE_INFO) {
            const info: *vk.VkLayerInstanceCreateInfo = @ptrCast(@alignCast(@constCast(cur.?)));
            if (info.function == vk.VK_LAYER_LINK_INFO) return info;
        }
        cur = header.pNext;
    }
    return null;
}

fn findDeviceLink(p_next: ?*const anyopaque) ?*vk.VkLayerDeviceCreateInfo {
    var cur = p_next;
    var steps: usize = 0;
    while (cur != null and steps < max_pnext_walk) : (steps += 1) {
        const header: *const vk.VkBaseInStructure = @ptrCast(@alignCast(cur.?));
        if (header.sType == vk.VK_STRUCTURE_TYPE_LOADER_DEVICE_CREATE_INFO) {
            const info: *vk.VkLayerDeviceCreateInfo = @ptrCast(@alignCast(@constCast(cur.?)));
            if (info.function == vk.VK_LAYER_LINK_INFO) return info;
        }
        cur = header.pNext;
    }
    return null;
}

fn isExternalImport(p_next: ?*const anyopaque) bool {
    var cur = p_next;
    var steps: usize = 0;
    while (cur != null and steps < max_pnext_walk) : (steps += 1) {
        const header: *const vk.VkBaseInStructure = @ptrCast(@alignCast(cur.?));
        if (header.sType == vk.VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR or
            header.sType == vk.VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT)
        {
            return true;
        }
        cur = header.pNext;
    }
    return false;
}

fn canSpillAllocation(p_next: ?*const anyopaque) bool {
    var cur = p_next;
    var steps: usize = 0;
    while (cur != null and steps < max_pnext_walk) : (steps += 1) {
        const header: *const vk.VkBaseInStructure = @ptrCast(@alignCast(cur.?));
        if (header.sType == vk.VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO or
            header.sType == vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO)
        {
            return false;
        }
        cur = header.pNext;
    }
    return true;
}

fn findSpillMemoryType(
    props: *const vk.VkPhysicalDeviceMemoryProperties,
    requested_index: u32,
) ?u32 {
    if (requested_index >= props.memoryTypeCount or requested_index >= max_types) return null;
    const requested = props.memoryTypes[requested_index];
    const required_flags = requested.propertyFlags & ~@as(u32, vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);

    var best: ?u32 = null;
    var index: u32 = 0;
    const count = @min(props.memoryTypeCount, max_types);
    while (index < count) : (index += 1) {
        const mem_type = props.memoryTypes[index];
        if (mem_type.heapIndex >= props.memoryHeapCount or mem_type.heapIndex >= max_heaps) continue;
        const heap = props.memoryHeaps[mem_type.heapIndex];
        if ((heap.flags & vk.VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) != 0) continue;
        if ((mem_type.propertyFlags & required_flags) != required_flags) continue;
        if ((mem_type.propertyFlags & vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) == 0) continue;

        if (best == null) {
            best = index;
        } else if ((mem_type.propertyFlags & vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) != 0) {
            return index;
        }
    }
    return best;
}

fn applyMemoryPropertyCaps(
    props: *vk.VkPhysicalDeviceMemoryProperties,
    p_next: ?*anyopaque,
    rule: rules.Rule,
) void {
    const heap_count = @min(props.memoryHeapCount, max_heaps);
    var caps: [max_heaps]u64 = @splat(0);
    var heap_index: u32 = 0;
    while (heap_index < heap_count) : (heap_index += 1) {
        const heap = &props.memoryHeaps[heap_index];
        if ((heap.flags & vk.VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) != 0) {
            const capped = rules.effectiveHeapCap(heap.size, rule);
            heap.size = capped;
            caps[heap_index] = capped;
        }
    }

    var cur = p_next;
    var steps: usize = 0;
    while (cur != null and steps < max_pnext_walk) : (steps += 1) {
        const header: *vk.VkBaseOutStructure = @ptrCast(@alignCast(cur.?));
        if (header.sType == vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_BUDGET_PROPERTIES_EXT) {
            const budget: *vk.VkPhysicalDeviceMemoryBudgetPropertiesEXT = @ptrCast(@alignCast(cur.?));
            var idx: u32 = 0;
            while (idx < heap_count) : (idx += 1) {
                if (caps[idx] > 0) {
                    budget.heapBudget[idx] = @min(budget.heapBudget[idx], caps[idx]);
                }
            }
        }
        cur = header.pNext;
    }
}

fn lookupInstance(handle: ?*anyopaque) ?*InstanceState {
    const key = dispatchKey(handle);
    global.lock.lock();
    defer global.lock.unlock();
    return global.instances.get(key);
}

fn lookupDevice(handle: ?*anyopaque) ?*DeviceState {
    const key = dispatchKey(handle);
    global.lock.lock();
    defer global.lock.unlock();
    return global.devices.get(key);
}

fn layerCreateInstance(
    p_create_info: [*c]const vk.VkInstanceCreateInfo,
    p_allocator: [*c]const vk.VkAllocationCallbacks,
    p_instance: [*c]vk.VkInstance,
) callconv(.c) vk.VkResult {
    const chain = findInstanceLink(p_create_info.*.pNext) orelse
        return vk.VK_ERROR_INITIALIZATION_FAILED;
    const layer_info = chain.u.pLayerInfo orelse
        return vk.VK_ERROR_INITIALIZATION_FAILED;
    const next_gipa = layer_info.*.pfnNextGetInstanceProcAddr orelse
        return vk.VK_ERROR_INITIALIZATION_FAILED;
    chain.u.pLayerInfo = layer_info.*.pNext;

    const create_fn_raw = next_gipa(null, "vkCreateInstance") orelse
        return vk.VK_ERROR_INITIALIZATION_FAILED;
    const create_fn: vk.PFN_vkCreateInstance = @ptrCast(create_fn_raw);
    const result = create_fn.?(p_create_info, p_allocator, p_instance);
    if (result != vk.VK_SUCCESS) return result;

    const instance = p_instance.*;
    const state = gpa.create(InstanceState) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    state.* = .{
        .next_gipa = next_gipa,
        .destroy_instance = @ptrCast(next_gipa(instance, "vkDestroyInstance")),
        .get_mem_props = @ptrCast(next_gipa(instance, "vkGetPhysicalDeviceMemoryProperties")),
        .get_mem_props2 = @ptrCast(next_gipa(instance, "vkGetPhysicalDeviceMemoryProperties2")),
        .get_mem_props2_khr = @ptrCast(next_gipa(instance, "vkGetPhysicalDeviceMemoryProperties2KHR")),
        .create_device = @ptrCast(next_gipa(instance, "vkCreateDevice")),
    };

    const key = dispatchKey(instance);
    global.lock.lock();
    defer global.lock.unlock();
    global.instances.put(gpa, key, state) catch {
        gpa.destroy(state);
        return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    };
    return vk.VK_SUCCESS;
}

fn layerDestroyInstance(
    instance: vk.VkInstance,
    p_allocator: [*c]const vk.VkAllocationCallbacks,
) callconv(.c) void {
    if (instance == null) return;
    const key = dispatchKey(instance);
    var state: ?*InstanceState = null;
    global.lock.lock();
    if (global.instances.fetchRemove(key)) |kv| {
        state = kv.value;
    }
    global.lock.unlock();

    if (state) |inst| {
        if (inst.destroy_instance) |destroy_fn| {
            destroy_fn(instance, p_allocator);
        }
        gpa.destroy(inst);
    }
}

fn layerGetPhysicalDeviceMemoryProperties(
    physical_device: vk.VkPhysicalDevice,
    p_memory_properties: [*c]vk.VkPhysicalDeviceMemoryProperties,
) callconv(.c) void {
    const inst = lookupInstance(physical_device) orelse return;
    const next_fn = inst.get_mem_props orelse return;
    next_fn(physical_device, p_memory_properties);
    if (loadActiveRule()) |rule| {
        applyMemoryPropertyCaps(p_memory_properties, null, rule);
    }
}

fn layerGetPhysicalDeviceMemoryProperties2(
    physical_device: vk.VkPhysicalDevice,
    p_memory_properties: [*c]vk.VkPhysicalDeviceMemoryProperties2,
) callconv(.c) void {
    const inst = lookupInstance(physical_device) orelse return;
    const next_fn = inst.get_mem_props2 orelse return;
    next_fn(physical_device, p_memory_properties);
    if (loadActiveRule()) |rule| {
        applyMemoryPropertyCaps(
            &p_memory_properties.*.memoryProperties,
            p_memory_properties.*.pNext,
            rule,
        );
    }
}

fn layerGetPhysicalDeviceMemoryProperties2KHR(
    physical_device: vk.VkPhysicalDevice,
    p_memory_properties: [*c]vk.VkPhysicalDeviceMemoryProperties2,
) callconv(.c) void {
    const inst = lookupInstance(physical_device) orelse return;
    const next_fn = inst.get_mem_props2_khr orelse inst.get_mem_props2 orelse return;
    next_fn(physical_device, p_memory_properties);
    if (loadActiveRule()) |rule| {
        applyMemoryPropertyCaps(
            &p_memory_properties.*.memoryProperties,
            p_memory_properties.*.pNext,
            rule,
        );
    }
}

fn layerCreateDevice(
    physical_device: vk.VkPhysicalDevice,
    p_create_info: [*c]const vk.VkDeviceCreateInfo,
    p_allocator: [*c]const vk.VkAllocationCallbacks,
    p_device: [*c]vk.VkDevice,
) callconv(.c) vk.VkResult {
    const chain = findDeviceLink(p_create_info.*.pNext) orelse
        return vk.VK_ERROR_INITIALIZATION_FAILED;
    const layer_info = chain.u.pLayerInfo orelse
        return vk.VK_ERROR_INITIALIZATION_FAILED;
    const next_gipa = layer_info.*.pfnNextGetInstanceProcAddr orelse
        return vk.VK_ERROR_INITIALIZATION_FAILED;
    const next_gdpa = layer_info.*.pfnNextGetDeviceProcAddr orelse
        return vk.VK_ERROR_INITIALIZATION_FAILED;
    chain.u.pLayerInfo = layer_info.*.pNext;

    const create_fn_raw = next_gipa(null, "vkCreateDevice") orelse blk: {
        const inst = lookupInstance(physical_device) orelse
            return vk.VK_ERROR_INITIALIZATION_FAILED;
        break :blk @as(vk.PFN_vkVoidFunction, @ptrCast(inst.create_device)) orelse
            return vk.VK_ERROR_INITIALIZATION_FAILED;
    };
    const create_fn: vk.PFN_vkCreateDevice = @ptrCast(create_fn_raw);
    const result = create_fn.?(physical_device, p_create_info, p_allocator, p_device);
    if (result != vk.VK_SUCCESS) return result;

    const device = p_device.*;
    const state = gpa.create(DeviceState) catch return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    state.* = .{
        .next_gdpa = next_gdpa,
        .destroy_device = @ptrCast(next_gdpa(device, "vkDestroyDevice")),
        .allocate_memory = @ptrCast(next_gdpa(device, "vkAllocateMemory")),
        .free_memory = @ptrCast(next_gdpa(device, "vkFreeMemory")),
        .mem_props = std.mem.zeroes(vk.VkPhysicalDeviceMemoryProperties),
    };

    if (lookupInstance(physical_device)) |inst| {
        if (inst.get_mem_props) |get_props| {
            get_props(physical_device, &state.mem_props);
            if (loadActiveRule()) |rule| {
                const heap_count = @min(state.mem_props.memoryHeapCount, max_heaps);
                var idx: u32 = 0;
                while (idx < heap_count) : (idx += 1) {
                    const heap = state.mem_props.memoryHeaps[idx];
                    if ((heap.flags & vk.VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) != 0) {
                        state.heap_caps[idx] = rules.effectiveHeapCap(heap.size, rule);
                    }
                }
            }
        }
    }

    const key = dispatchKey(device);
    global.lock.lock();
    defer global.lock.unlock();
    global.devices.put(gpa, key, state) catch {
        gpa.destroy(state);
        return vk.VK_ERROR_OUT_OF_HOST_MEMORY;
    };
    return vk.VK_SUCCESS;
}

fn layerDestroyDevice(
    device: vk.VkDevice,
    p_allocator: [*c]const vk.VkAllocationCallbacks,
) callconv(.c) void {
    if (device == null) return;
    const key = dispatchKey(device);
    var state: ?*DeviceState = null;
    global.lock.lock();
    if (global.devices.fetchRemove(key)) |kv| {
        state = kv.value;
    }
    global.lock.unlock();

    if (state) |dev| {
        if (dev.destroy_device) |destroy_fn| {
            destroy_fn(device, p_allocator);
        }
        dev.allocs.deinit(gpa);
        gpa.destroy(dev);
    }
}

fn layerAllocateMemory(
    device: vk.VkDevice,
    p_allocate_info: [*c]const vk.VkMemoryAllocateInfo,
    p_allocator: [*c]const vk.VkAllocationCallbacks,
    p_memory: [*c]vk.VkDeviceMemory,
) callconv(.c) vk.VkResult {
    const dev = lookupDevice(device) orelse return vk.VK_ERROR_INITIALIZATION_FAILED;
    const next_alloc = dev.allocate_memory orelse return vk.VK_ERROR_INITIALIZATION_FAILED;

    const rule = loadActiveRule() orelse {
        return next_alloc(device, p_allocate_info, p_allocator, p_memory);
    };

    if (isExternalImport(p_allocate_info.*.pNext)) {
        return next_alloc(device, p_allocate_info, p_allocator, p_memory);
    }

    const mem_type_index = p_allocate_info.*.memoryTypeIndex;
    const alloc_size = p_allocate_info.*.allocationSize;
    if (mem_type_index >= dev.mem_props.memoryTypeCount or mem_type_index >= max_types) {
        return next_alloc(device, p_allocate_info, p_allocator, p_memory);
    }

    const heap_index = dev.mem_props.memoryTypes[mem_type_index].heapIndex;
    if (heap_index >= max_heaps or dev.heap_caps[heap_index] == 0) {
        return next_alloc(device, p_allocate_info, p_allocator, p_memory);
    }

    const cap = dev.heap_caps[heap_index];
    var over_cap = false;

    dev.lock.lock();
    const next_used, const overflow = @addWithOverflow(dev.heap_used[heap_index], alloc_size);
    if (overflow != 0 or next_used > cap) {
        over_cap = true;
        if (!dev.logged_cap_hit) {
            dev.logged_cap_hit = true;
            std.debug.print(
                "[skoll-vram] heap {d} cap reached ({d} MiB, policy={s})\n",
                .{ heap_index, cap / (1024 * 1024), @tagName(rule.policy) },
            );
        }
    } else {
        dev.heap_used[heap_index] = next_used;
    }
    dev.lock.unlock();

    if (over_cap) {
        if (rule.policy == .spill and canSpillAllocation(p_allocate_info.*.pNext)) {
            if (findSpillMemoryType(&dev.mem_props, mem_type_index)) |fallback_type| {
                var spilled = p_allocate_info.*;
                spilled.memoryTypeIndex = fallback_type;
                const spill_result = next_alloc(device, &spilled, p_allocator, p_memory);
                if (spill_result == vk.VK_SUCCESS) return vk.VK_SUCCESS;
            }
        }
        return vk.VK_ERROR_OUT_OF_DEVICE_MEMORY;
    }

    const result = next_alloc(device, p_allocate_info, p_allocator, p_memory);
    dev.lock.lock();
    defer dev.lock.unlock();
    if (result != vk.VK_SUCCESS) {
        dev.heap_used[heap_index] -|= alloc_size;
        return result;
    }

    const handle_key: u64 = @intFromPtr(p_memory.*);
    dev.allocs.put(gpa, handle_key, .{
        .heap_index = heap_index,
        .size = alloc_size,
    }) catch {
        // Tracking failed; leave the driver allocation alive rather than corrupting state.
        dev.heap_used[heap_index] -|= alloc_size;
    };
    return result;
}

fn layerFreeMemory(
    device: vk.VkDevice,
    memory: vk.VkDeviceMemory,
    p_allocator: [*c]const vk.VkAllocationCallbacks,
) callconv(.c) void {
    const dev = lookupDevice(device) orelse return;
    if (memory != null) {
        const handle_key: u64 = @intFromPtr(memory);
        dev.lock.lock();
        if (dev.allocs.fetchRemove(handle_key)) |kv| {
            dev.heap_used[kv.value.heap_index] -|= kv.value.size;
        }
        dev.lock.unlock();
    }
    if (dev.free_memory) |free_fn| {
        free_fn(device, memory, p_allocator);
    }
}

pub export fn vkGetDeviceProcAddr(
    device: vk.VkDevice,
    p_name: [*:0]const u8,
) callconv(.c) vk.PFN_vkVoidFunction {
    const name = std.mem.span(p_name);
    if (std.mem.eql(u8, name, "vkGetDeviceProcAddr")) return @ptrCast(&vkGetDeviceProcAddr);
    if (std.mem.eql(u8, name, "vkDestroyDevice")) return @ptrCast(&layerDestroyDevice);

    if (loadActiveRule() != null) {
        if (std.mem.eql(u8, name, "vkAllocateMemory")) return @ptrCast(&layerAllocateMemory);
        if (std.mem.eql(u8, name, "vkFreeMemory")) return @ptrCast(&layerFreeMemory);
    }

    const dev = lookupDevice(device) orelse return null;
    const next_gdpa = dev.next_gdpa orelse return null;
    return next_gdpa(device, p_name);
}

pub export fn vkGetInstanceProcAddr(
    instance: vk.VkInstance,
    p_name: [*:0]const u8,
) callconv(.c) vk.PFN_vkVoidFunction {
    const name = std.mem.span(p_name);
    if (std.mem.eql(u8, name, "vkGetInstanceProcAddr")) return @ptrCast(&vkGetInstanceProcAddr);
    if (std.mem.eql(u8, name, "vkCreateInstance")) return @ptrCast(&layerCreateInstance);
    if (std.mem.eql(u8, name, "vkDestroyInstance")) return @ptrCast(&layerDestroyInstance);
    if (std.mem.eql(u8, name, "vkCreateDevice")) return @ptrCast(&layerCreateDevice);
    if (std.mem.eql(u8, name, "vkGetDeviceProcAddr")) return @ptrCast(&vkGetDeviceProcAddr);
    if (std.mem.eql(u8, name, "vkDestroyDevice")) return @ptrCast(&layerDestroyDevice);

    if (loadActiveRule() != null) {
        if (std.mem.eql(u8, name, "vkGetPhysicalDeviceMemoryProperties")) {
            return @ptrCast(&layerGetPhysicalDeviceMemoryProperties);
        }
        if (std.mem.eql(u8, name, "vkGetPhysicalDeviceMemoryProperties2")) {
            return @ptrCast(&layerGetPhysicalDeviceMemoryProperties2);
        }
        if (std.mem.eql(u8, name, "vkGetPhysicalDeviceMemoryProperties2KHR")) {
            return @ptrCast(&layerGetPhysicalDeviceMemoryProperties2KHR);
        }
        if (std.mem.eql(u8, name, "vkAllocateMemory")) return @ptrCast(&layerAllocateMemory);
        if (std.mem.eql(u8, name, "vkFreeMemory")) return @ptrCast(&layerFreeMemory);
    }

    const inst = lookupInstance(instance) orelse return null;
    const next_gipa = inst.next_gipa orelse return null;
    return next_gipa(instance, p_name);
}

pub export fn vk_layerGetPhysicalDeviceProcAddr(
    instance: vk.VkInstance,
    p_name: [*:0]const u8,
) callconv(.c) vk.PFN_vkVoidFunction {
    const name = std.mem.span(p_name);
    if (loadActiveRule() != null) {
        if (std.mem.eql(u8, name, "vkGetPhysicalDeviceMemoryProperties")) {
            return @ptrCast(&layerGetPhysicalDeviceMemoryProperties);
        }
        if (std.mem.eql(u8, name, "vkGetPhysicalDeviceMemoryProperties2")) {
            return @ptrCast(&layerGetPhysicalDeviceMemoryProperties2);
        }
        if (std.mem.eql(u8, name, "vkGetPhysicalDeviceMemoryProperties2KHR")) {
            return @ptrCast(&layerGetPhysicalDeviceMemoryProperties2KHR);
        }
    }
    const inst = lookupInstance(instance) orelse return null;
    const next_gipa = inst.next_gipa orelse return null;
    return next_gipa(instance, p_name);
}

pub export fn vkNegotiateLoaderLayerInterfaceVersion(
    p_version_struct: [*c]vk.VkNegotiateLayerInterface,
) callconv(.c) vk.VkResult {
    if (p_version_struct == null) return vk.VK_ERROR_INITIALIZATION_FAILED;
    if (p_version_struct.*.sType != vk.LAYER_NEGOTIATE_INTERFACE_STRUCT) {
        return vk.VK_ERROR_INITIALIZATION_FAILED;
    }
    if (p_version_struct.*.loaderLayerInterfaceVersion > 2) {
        p_version_struct.*.loaderLayerInterfaceVersion = 2;
    }
    p_version_struct.*.pfnGetInstanceProcAddr = @ptrCast(&vkGetInstanceProcAddr);
    p_version_struct.*.pfnGetDeviceProcAddr = @ptrCast(&vkGetDeviceProcAddr);
    p_version_struct.*.pfnGetPhysicalDeviceProcAddr = @ptrCast(&vk_layerGetPhysicalDeviceProcAddr);
    return vk.VK_SUCCESS;
}
