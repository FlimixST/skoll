const std = @import("std");
const Server = @import("../server.zig").Server;
const wl = @import("../ffi/wlroots.zig").wl;
const watch = @import("inotify.zig");

pub const Watcher = struct {
    server: *Server = undefined,
    source: ?*wl.EventSource = null,
    inotify: watch.Inotify = .{},

    pub fn start(self: *Watcher, server: *Server) void {
        self.server = server;
        const path = server.config.path orelse return;
        const dir = std.fs.path.dirname(path) orelse return;

        var inotify = watch.Inotify.init() catch return;
        _ = inotify.addDir(dir) catch {
            inotify.deinit();
            return;
        };
        self.source = server.display.getEventLoop().addFd(
            *Watcher,
            inotify.fd,
            .{ .readable = true },
            onEvent,
            self,
        ) catch {
            inotify.deinit();
            return;
        };
        self.inotify = inotify;
        std.log.info("config: watching {s} for changes", .{dir});
    }

    pub fn deinit(self: *Watcher) void {
        if (self.source) |source| source.remove();
        self.source = null;
        self.inotify.deinit();
    }

    fn onEvent(_: c_int, _: wl.EventMask, self: *Watcher) c_int {
        const server = self.server;
        const path = server.config.path orelse return 0;
        const target_name = std.fs.path.basename(path);
        if (self.inotify.drainMatch(target_name)) {
            server.reload();
        }
        return 0;
    }
};
