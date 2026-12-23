const std = @import("std");
const linux = std.os.linux;

const reads_max: usize = 64;

pub const Inotify = struct {
    fd: c_int = -1,

    pub fn init() !Inotify {
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.InotifyInitFailed;
        return .{ .fd = @intCast(rc) };
    }

    pub fn deinit(self: *Inotify) void {
        if (self.fd >= 0) _ = std.c.close(self.fd);
        self.fd = -1;
    }

    pub fn addDir(self: *const Inotify, dir_path: []const u8) !i32 {
        std.debug.assert(self.fd >= 0);
        if (dir_path.len == 0) return error.InvalidPath;
        if (std.mem.findScalar(u8, dir_path, 0) != null) return error.InvalidPath;
        const dir_z = try std.posix.toPosixPath(dir_path);
        const wd = linux.inotify_add_watch(
            self.fd,
            &dir_z,
            linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO,
        );
        if (linux.errno(wd) != .SUCCESS) return error.WatchAddFailed;
        return @intCast(wd);
    }

    pub fn drain(
        self: *const Inotify,
        ctx: anytype,
        comptime on_event: fn (@TypeOf(ctx), i32, []const u8) void,
    ) void {
        std.debug.assert(self.fd >= 0);
        var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        for (0..reads_max) |_| {
            const count = std.c.read(self.fd, &buffer, buffer.len);
            if (count < 0) {
                if (std.posix.errno(count) == .INTR) continue;
                break;
            }
            if (count == 0) break;
            const read_len: usize = @intCast(count);
            var offset: usize = 0;
            while (offset + @sizeOf(linux.inotify_event) <= read_len) {
                const header: *align(1) const linux.inotify_event = @ptrCast(
                    buffer[offset..].ptr,
                );
                const event_size = @sizeOf(linux.inotify_event) + header.len;
                if (offset + event_size > read_len) break;
                if (header.len != 0) {
                    const start = offset + @sizeOf(linux.inotify_event);
                    const raw_name = buffer[start .. offset + event_size];
                    on_event(ctx, header.wd, std.mem.sliceTo(raw_name, 0));
                }
                offset += event_size;
            }
        }
    }

    pub fn drainMatch(self: *const Inotify, target_name: []const u8) bool {
        const State = struct {
            target: []const u8,
            matched: bool = false,

            fn handle(state: *@This(), _: i32, name: []const u8) void {
                if (std.mem.eql(u8, name, state.target)) {
                    state.matched = true;
                }
            }
        };
        var state: State = .{ .target = target_name };
        self.drain(&state, State.handle);
        return state.matched;
    }
};

test "inotify detects matching file write in watched directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..path_len];

    var watcher = try Inotify.init();
    defer watcher.deinit();
    _ = try watcher.addDir(dir_path);

    var file = try tmp.dir.createFile(io, "target.json", .{ .truncate = true });
    try file.writeStreamingAll(io, "{}");
    file.close(io);

    try std.testing.expect(watcher.drainMatch("target.json"));
    try std.testing.expect(!watcher.drainMatch("other.json"));
}
