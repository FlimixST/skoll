const std = @import("std");
const schema = @import("config/schema.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

const layer_lib_name = "libskoll_vram_layer.so";
const layer_dir_name = "skoll-vulkan-layers";
const layer_manifest_name = "VkLayer_skoll_vram.json";
const rules_file_name = "skoll-vram-limits.txt";

pub fn sync(io: std.Io, gpa: std.mem.Allocator, limits: []const schema.VramLimit) void {
    syncInner(io, gpa, limits) catch |err| {
        std.log.warn("vram: failed to publish limits: {t}", .{err});
    };
}

fn syncInner(io: std.Io, gpa: std.mem.Allocator, limits: []const schema.VramLimit) !void {
    const runtime_c = std.c.getenv("XDG_RUNTIME_DIR") orelse return;
    const runtime = std.mem.span(runtime_c);
    if (runtime.len == 0) return;

    const rules_path = try gpa.printSentinel("{s}/{s}", .{ runtime, rules_file_name }, 0);
    defer gpa.free(rules_path);

    const rules_body = try formatRules(gpa, limits);
    defer gpa.free(rules_body);
    try writeFileAtomic(io, gpa, rules_path, rules_body);
    _ = setenv("SKOLL_VRAM_LIMITS_FILE", rules_path.ptr, 1);

    var lib_buf: [std.fs.max_path_bytes]u8 = undefined;
    const lib_path = resolveLayerLib(io, &lib_buf) orelse {
        if (limits.len > 0) {
            std.log.warn("vram: {s} not found next to compositor; limits inactive", .{layer_lib_name});
        }
        return;
    };

    const layer_dir = try gpa.print("{s}/{s}", .{ runtime, layer_dir_name });
    defer gpa.free(layer_dir);
    std.Io.Dir.createDirAbsolute(io, layer_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    const manifest_path = try gpa.print("{s}/{s}", .{ layer_dir, layer_manifest_name });
    defer gpa.free(manifest_path);
    const manifest_body = try formatManifest(gpa, lib_path);
    defer gpa.free(manifest_body);
    try writeFileAtomic(io, gpa, manifest_path, manifest_body);

    const existing_c = std.c.getenv("VK_ADD_IMPLICIT_LAYER_PATH");
    const existing = if (existing_c) |ptr| std.mem.span(ptr) else "";
    const updated_path = try appendLayerPath(gpa, existing, layer_dir);
    defer gpa.free(updated_path);
    _ = setenv("VK_ADD_IMPLICIT_LAYER_PATH", updated_path.ptr, 1);
    _ = setenv("SKOLL_VRAM_LAYER", "1", 1);
}

fn writeFileAtomic(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    content: []const u8,
) !void {
    const tmp_path = try gpa.print("{s}.tmp", .{path});
    defer gpa.free(tmp_path);
    const file = try std.Io.Dir.createFileAbsolute(io, tmp_path, .{ .truncate = true });
    var closed = false;
    defer if (!closed) file.close(io);
    try file.writeStreamingAll(io, content);
    file.close(io);
    closed = true;
    try std.Io.Dir.renameAbsolute(tmp_path, path, io);
}

fn resolveLayerLib(io: std.Io, out: []u8) ?[]const u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.Io.Dir.readLinkAbsolute(io, "/proc/self/exe", &exe_buf) catch return null;
    const exe_dir = std.fs.path.dirname(exe_buf[0..exe_len]) orelse return null;

    if (std.fs.path.dirname(exe_dir)) |prefix| {
        if (std.fmt.bufPrint(out, "{s}/lib/{s}", .{ prefix, layer_lib_name })) |candidate| {
            if (std.Io.Dir.accessAbsolute(io, candidate, .{})) |_| {
                return candidate;
            } else |_| {}
        } else |_| {}
    }

    if (std.fmt.bufPrint(out, "{s}/{s}", .{ exe_dir, layer_lib_name })) |candidate| {
        if (std.Io.Dir.accessAbsolute(io, candidate, .{})) |_| {
            return candidate;
        } else |_| {}
    } else |_| {}

    return null;
}

pub fn formatRules(gpa: std.mem.Allocator, limits: []const schema.VramLimit) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (limits) |rule| {
        const mode = switch (rule.mode) {
            .max => "max",
            .reserve => "reserve",
        };
        const policy = switch (rule.policy) {
            .oom => "oom",
            .spill => "spill",
        };
        const line = try gpa.print("{s}\t{d}\t{s}\t{s}\n", .{ mode, rule.bytes, policy, rule.match });
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
    }
    return out.toOwnedSlice(gpa);
}

pub fn formatManifest(gpa: std.mem.Allocator, lib_path: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("file_format_version");
    try jw.write("1.0.0");
    try jw.objectField("layer");
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write("VK_LAYER_SKOLL_vram_limit");
    try jw.objectField("type");
    try jw.write("GLOBAL");
    try jw.objectField("api_version");
    try jw.write("1.4.304");
    try jw.objectField("library_path");
    try jw.write(lib_path);
    try jw.objectField("implementation_version");
    try jw.write("1");
    try jw.objectField("description");
    try jw.write("Skoll per-process Vulkan VRAM limiter");
    try jw.objectField("functions");
    try jw.beginObject();
    try jw.objectField("vkNegotiateLoaderLayerInterfaceVersion");
    try jw.write("vkNegotiateLoaderLayerInterfaceVersion");
    try jw.objectField("vkGetInstanceProcAddr");
    try jw.write("vkGetInstanceProcAddr");
    try jw.objectField("vkGetDeviceProcAddr");
    try jw.write("vkGetDeviceProcAddr");
    try jw.endObject();
    try jw.objectField("enable_environment");
    try jw.beginObject();
    try jw.objectField("SKOLL_VRAM_LAYER");
    try jw.write("1");
    try jw.endObject();
    try jw.objectField("disable_environment");
    try jw.beginObject();
    try jw.objectField("DISABLE_SKOLL_VRAM_LAYER");
    try jw.write("1");
    try jw.endObject();
    try jw.endObject();
    try jw.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn appendLayerPath(
    gpa: std.mem.Allocator,
    existing: []const u8,
    dir: []const u8,
) ![:0]u8 {
    if (existing.len == 0) return gpa.dupeSentinel(u8, dir, 0);
    var it = std.mem.splitScalar(u8, existing, ':');
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry, dir)) {
            return gpa.dupeSentinel(u8, existing, 0);
        }
    }
    return gpa.printSentinel("{s}:{s}", .{ existing, dir }, 0);
}

test "formatRules serializes tab-delimited entries" {
    const gpa = std.testing.allocator;
    const rules = [_]schema.VramLimit{
        .{ .match = "Palworld", .mode = .reserve, .bytes = 2147483648, .policy = .spill },
        .{ .match = "Cyberpunk", .mode = .max, .bytes = 6442450944, .policy = .oom },
    };
    const text = try formatRules(gpa, &rules);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(
        "reserve\t2147483648\tspill\tPalworld\nmax\t6442450944\toom\tCyberpunk\n",
        text,
    );
}

test "appendLayerPath avoids duplicates and preserves existing entries" {
    const gpa = std.testing.allocator;
    const first = try appendLayerPath(gpa, "", "/run/user/1000/skoll-vulkan-layers");
    defer gpa.free(first);
    try std.testing.expectEqualStrings("/run/user/1000/skoll-vulkan-layers", first);

    const second = try appendLayerPath(gpa, "/opt/vk", "/run/user/1000/skoll-vulkan-layers");
    defer gpa.free(second);
    try std.testing.expectEqualStrings("/opt/vk:/run/user/1000/skoll-vulkan-layers", second);

    const dup = try appendLayerPath(
        gpa,
        "/opt/vk:/run/user/1000/skoll-vulkan-layers:/other",
        "/run/user/1000/skoll-vulkan-layers",
    );
    defer gpa.free(dup);
    try std.testing.expectEqualStrings(
        "/opt/vk:/run/user/1000/skoll-vulkan-layers:/other",
        dup,
    );
}

test "formatManifest produces valid JSON with escaped library path" {
    const gpa = std.testing.allocator;
    const text = try formatManifest(gpa, "/usr/lib/libskoll_vram_layer.so");
    defer gpa.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    const layer = parsed.value.object.get("layer").?.object;
    try std.testing.expectEqualStrings(
        "/usr/lib/libskoll_vram_layer.so",
        layer.get("library_path").?.string,
    );
}
