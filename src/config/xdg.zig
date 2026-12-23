const std = @import("std");

pub fn envValue(name: [*:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name) orelse return null;
    const value = std.mem.span(raw);
    if (value.len == 0) return null;
    return value;
}

fn homeSubdir(
    gpa: std.mem.Allocator,
    xdg_env: [*:0]const u8,
    fallback_suffix: []const u8,
) ![]u8 {
    if (envValue(xdg_env)) |dir| {
        return gpa.dupe(u8, dir);
    }
    const home = envValue("HOME") orelse return error.NoHomeDir;
    return gpa.print("{s}/{s}", .{ home, fallback_suffix });
}

pub fn configHome(gpa: std.mem.Allocator) ![]u8 {
    return homeSubdir(gpa, "XDG_CONFIG_HOME", ".config");
}

pub fn dataHome(gpa: std.mem.Allocator) ![]u8 {
    return homeSubdir(gpa, "XDG_DATA_HOME", ".local/share");
}

pub fn stateHome(gpa: std.mem.Allocator) ![]u8 {
    return homeSubdir(gpa, "XDG_STATE_HOME", ".local/state");
}

pub fn cacheHome(gpa: std.mem.Allocator) ![]u8 {
    return homeSubdir(gpa, "XDG_CACHE_HOME", ".cache");
}

pub fn runtimeDir(gpa: std.mem.Allocator) ![]u8 {
    const dir = envValue("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
    return gpa.dupe(u8, dir);
}

pub fn appPath(
    gpa: std.mem.Allocator,
    base_dir: []const u8,
    app_name: []const u8,
    subpath: []const u8,
) ![]u8 {
    if (subpath.len == 0) return gpa.print("{s}/{s}", .{ base_dir, app_name });
    return gpa.print("{s}/{s}/{s}", .{ base_dir, app_name, subpath });
}

pub fn skollSocketPath() ?[]const u8 {
    return envValue("SKOLL_SOCKET");
}

pub fn skollEventSocketPath() ?[]const u8 {
    return envValue("SKOLL_EVENT_SOCKET");
}

pub fn shellSocketPath(gpa: std.mem.Allocator) ![]u8 {
    const runtime = try runtimeDir(gpa);
    defer gpa.free(runtime);
    return gpa.print("{s}/hati.sock", .{runtime});
}

pub fn writeFileAtomic(
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    bytes: []const u8,
) !void {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return error.InvalidPath;

    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 1) {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
    }

    const pid = std.os.linux.getpid();
    const tmp_path = try gpa.print("{s}.tmp.{d}", .{ path, pid });
    defer gpa.free(tmp_path);

    var file = try std.Io.Dir.createFileAbsolute(io, tmp_path, .{ .truncate = true });
    var file_open = true;
    errdefer {
        if (file_open) file.close(io);
        std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch |err| {
            std.log.warn("xdg: cleanup {s} failed: {t}", .{ tmp_path, err });
        };
    }

    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    file.close(io);
    file_open = false;

    try std.Io.Dir.renameAbsolute(tmp_path, path, io);
}

test "appPath joins subpaths and skips empty subpath" {
    const gpa = std.testing.allocator;
    const full = try appPath(gpa, "/tmp/data", "hati", "config.json");
    defer gpa.free(full);
    try std.testing.expectEqualStrings("/tmp/data/hati/config.json", full);

    const root_only = try appPath(gpa, "/tmp/data", "hati", "");
    defer gpa.free(root_only);
    try std.testing.expectEqualStrings("/tmp/data/hati", root_only);
}

test "writeFileAtomic creates parent directories and replaces content" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const target = try gpa.print("{s}/nested/state/config.json", .{dir_buf[0..dir_len]});
    defer gpa.free(target);

    try writeFileAtomic(io, gpa, target, "{\"v\":1}");
    try writeFileAtomic(io, gpa, target, "{\"v\":2}");

    var file = try std.Io.Dir.openFileAbsolute(io, target, .{});
    defer file.close(io);
    var r = file.reader(io, &.{});
    const content = try r.interface.allocRemaining(gpa, .limited(64));
    defer gpa.free(content);
    try std.testing.expectEqualStrings("{\"v\":2}", content);
}
