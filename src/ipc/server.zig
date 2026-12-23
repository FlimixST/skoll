const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const wl = ffi.wl;
const commands = @import("commands.zig");
const json = @import("json.zig");
const wire = @import("wire.zig");

const line_max = 64 * 1024;
const clients_max = 64;
const output_max = 1024 * 1024;

pub const Ipc = struct {
    server: *Server = undefined,
    gpa: std.mem.Allocator = undefined,
    started: bool = false,
    state: Feed = .{},
    events: Feed = .{},
    last: ?[]u8 = null,
    publish_idle: ?*wl.EventSource = null,

    pub fn init(ipc: *Ipc, server: *Server, socket: [:0]const u8) !void {
        const runtime = std.c.getenv("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
        ipc.* = .{
            .server = server,
            .gpa = server.gpa,
            .started = true,
            .state = .{ .ipc = ipc, .control = true },
            .events = .{ .ipc = ipc, .control = false },
        };
        errdefer ipc.deinit();
        var state_path_buffer: [256]u8 = @splat(0);
        var event_path_buffer: [256]u8 = @splat(0);
        const state_path = try buildPath(
            &state_path_buffer,
            std.mem.span(runtime),
            socket,
            ".sock",
        );
        const event_path = try buildPath(
            &event_path_buffer,
            std.mem.span(runtime),
            socket,
            ".events",
        );
        try ipc.state.listen(server, state_path);
        try ipc.events.listen(server, event_path);
        _ = ffi.setenv("SKOLL_SOCKET", @ptrCast(&ipc.state.path_buffer), 1);
        _ = ffi.setenv("SKOLL_EVENT_SOCKET", @ptrCast(&ipc.events.path_buffer), 1);
        std.log.info("ipc: SKOLL_SOCKET={s}", .{state_path});
        std.log.info("ipc: SKOLL_EVENT_SOCKET={s}", .{event_path});
    }

    pub fn deinit(ipc: *Ipc) void {
        if (!ipc.started) return;
        if (ipc.publish_idle) |source| source.remove();
        ipc.publish_idle = null;
        ipc.state.close(ipc.gpa);
        ipc.events.close(ipc.gpa);
        if (ipc.last) |line| ipc.gpa.free(line);
        ipc.last = null;
        ipc.started = false;
    }

    // Queue one broadcast for the next event-loop iteration. A burst of state
    // changes then builds and compares the snapshot once.
    pub fn publish(ipc: *Ipc) void {
        if (!ipc.started or ipc.publish_idle != null) return;
        ipc.publish_idle = ipc.state.loop.addIdle(*Ipc, runPublish, ipc) catch null;
    }

    fn makeSnapshot(ipc: *Ipc) ![]u8 {
        ipc.server.project();
        return json.snapshot(ipc.gpa, ipc.server);
    }

    fn runPublish(ipc: *Ipc) void {
        ipc.publish_idle = null;
        const line = ipc.makeSnapshot() catch |err| {
            std.log.warn("ipc: snapshot failed: {t}", .{err});
            return;
        };
        if (ipc.last) |previous| {
            if (std.mem.eql(u8, previous, line)) {
                ipc.gpa.free(line);
                return;
            }
            ipc.gpa.free(previous);
        }
        ipc.last = line;
        ipc.broadcast(&ipc.state, line);
    }

    fn sendSnapshot(ipc: *Ipc, client: *Client) void {
        const line = ipc.makeSnapshot() catch |err| {
            std.log.warn("ipc: snapshot failed: {t}", .{err});
            return;
        };
        defer ipc.gpa.free(line);
        // A command client may close right after writing. Keep the fd until its
        // queued bytes are read, or the command is lost with the greeting.
        if (!client.send(ipc.gpa, line)) {
            client.dead = true;
            client.clearOutput();
        }
    }

    // Ring one line on the event feed. A null view rings without window keys.
    pub fn bell(ipc: *Ipc, view: ?wire.BellView) void {
        if (!ipc.started) return;
        const line = wire.eventBell(ipc.gpa, view) catch return;
        defer ipc.gpa.free(line);
        ipc.broadcast(&ipc.events, line);
    }

    fn broadcast(ipc: *Ipc, feed: *Feed, line: []const u8) void {
        // Copy first: a failed send drops the client and mutates the list.
        var targets: [clients_max]*Client = undefined;
        const count = @min(feed.clients.items.len, targets.len);
        @memcpy(targets[0..count], feed.clients.items[0..count]);
        for (targets[0..count]) |client| {
            if (client.reading or client.dead) continue;
            if (client.pendingOutput().len > output_max) {
                ipc.dropClient(client);
                continue;
            }
            if (!client.send(ipc.gpa, line)) {
                client.dead = true;
                client.clearOutput();
            }
        }
    }

    fn dropClient(ipc: *Ipc, client: *Client) void {
        const feed = client.feed;
        if (std.mem.findScalar(*Client, feed.clients.items, client)) |index| {
            _ = feed.clients.swapRemove(index);
        }
        client.deinit(ipc.gpa);
    }
};

fn buildPath(
    buffer: *[256]u8,
    runtime: []const u8,
    socket: []const u8,
    suffix: []const u8,
) ![:0]const u8 {
    return std.mem.printSentinel(
        buffer,
        "{s}/skoll-{s}{s}",
        .{ runtime, socket, suffix },
        0,
    ) catch error.PathTooLong;
}

const Feed = struct {
    ipc: *Ipc = undefined,
    control: bool = false,
    loop: *wl.EventLoop = undefined,
    fd: c_int = -1,
    source: ?*wl.EventSource = null,
    path_buffer: [256]u8 = @splat(0),
    clients: std.ArrayList(*Client) = .empty,

    fn listen(feed: *Feed, server: *Server, path: []const u8) !void {
        var address: std.posix.sockaddr.un = .{ .path = @splat(0) };
        comptime std.debug.assert(address.path.len <= @sizeOf(@FieldType(Feed, "path_buffer")));
        if (path.len + 1 > address.path.len) return error.PathTooLong;
        feed.loop = server.display.getEventLoop();
        @memcpy(feed.path_buffer[0..path.len], path);
        feed.path_buffer[path.len] = 0;
        const fd = std.c.socket(
            std.c.AF.UNIX,
            std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC | std.c.SOCK.NONBLOCK,
            0,
        );
        if (fd < 0) return error.SocketFailed;
        errdefer _ = std.c.close(fd);
        _ = std.c.unlink(@ptrCast(&feed.path_buffer));
        @memcpy(address.path[0..path.len], path);
        address.path[path.len] = 0;
        if (std.c.bind(fd, @ptrCast(&address), @sizeOf(std.posix.sockaddr.un)) < 0) {
            return error.BindFailed;
        }
        if (std.c.listen(fd, 16) < 0) return error.ListenFailed;
        const source = server.display.getEventLoop().addFd(
            *Feed,
            fd,
            .{ .readable = true },
            onListen,
            feed,
        ) catch return error.AddFdFailed;
        feed.fd = fd;
        feed.source = source;
    }

    fn close(feed: *Feed, gpa: std.mem.Allocator) void {
        if (feed.source) |source| source.remove();
        if (feed.fd >= 0) _ = std.c.close(feed.fd);
        feed.source = null;
        feed.fd = -1;
        if (feed.path_buffer[0] != 0) _ = std.c.unlink(@ptrCast(&feed.path_buffer));
        for (feed.clients.items) |client| client.deinit(gpa);
        feed.clients.deinit(gpa);
    }

    fn onListen(fd: c_int, _: wl.EventMask, feed: *Feed) c_int {
        if (feed.clients.items.len >= clients_max) {
            const rejected = std.c.accept4(
                fd,
                null,
                null,
                std.c.SOCK.CLOEXEC | std.c.SOCK.NONBLOCK,
            );
            if (rejected >= 0) _ = std.c.close(rejected);
            return 0;
        }
        const client_fd = std.c.accept4(
            fd,
            null,
            null,
            std.c.SOCK.CLOEXEC | std.c.SOCK.NONBLOCK,
        );
        if (client_fd < 0) return 0;
        const client = feed.ipc.gpa.create(Client) catch {
            _ = std.c.close(client_fd);
            return 0;
        };
        client.* = .{ .feed = feed, .fd = client_fd, .source = undefined };
        client.source = feed.loop.addFd(
            *Client,
            client_fd,
            .{ .readable = true },
            Client.onReadable,
            client,
        ) catch {
            _ = std.c.close(client_fd);
            feed.ipc.gpa.destroy(client);
            return 0;
        };
        feed.clients.append(feed.ipc.gpa, client) catch {
            client.deinit(feed.ipc.gpa);
            return 0;
        };
        if (feed.control) {
            client.greet = feed.loop.addIdle(*Client, Client.onGreet, client) catch null;
        }
        return 0;
    }
};

const Client = struct {
    feed: *Feed,
    fd: c_int,
    source: *wl.EventSource,
    input: std.ArrayList(u8) = .empty,
    output: std.ArrayList(u8) = .empty,
    output_head: usize = 0,
    reading: bool = false,
    dead: bool = false,
    greet: ?*wl.EventSource = null,

    fn deinit(client: *Client, gpa: std.mem.Allocator) void {
        if (client.greet) |source| source.remove();
        client.greet = null;
        // Wayland closes its duplicate, not the accepted socket.
        client.source.remove();
        _ = std.c.close(client.fd);
        client.input.deinit(gpa);
        client.output.deinit(gpa);
        gpa.destroy(client);
    }

    fn pendingOutput(client: *const Client) []const u8 {
        std.debug.assert(client.output_head <= client.output.items.len);
        return client.output.items[client.output_head..];
    }

    fn clearOutput(client: *Client) void {
        client.output.clearRetainingCapacity();
        client.output_head = 0;
    }

    fn send(client: *Client, gpa: std.mem.Allocator, line: []const u8) bool {
        if (client.output_head > 0 and
            (client.output_head * 2 >= client.output.items.len or
                client.output.items.len + line.len > output_max))
        {
            const rest = client.pendingOutput();
            std.mem.copyForwards(u8, client.output.items[0..rest.len], rest);
            client.output.items.len = rest.len;
            client.output_head = 0;
        }
        client.output.appendSlice(gpa, line) catch return false;
        return client.flush();
    }

    fn flush(client: *Client) bool {
        while (client.pendingOutput().len > 0) {
            const remaining = client.pendingOutput();
            const written = std.c.send(
                client.fd,
                remaining.ptr,
                remaining.len,
                std.posix.MSG.NOSIGNAL,
            );
            if (written > 0) {
                client.output_head += @intCast(written);
                continue;
            }
            if (written < 0) {
                if (std.posix.errno(written) == .INTR) continue;
                if (std.posix.errno(written) == .AGAIN) {
                    // Falling this far behind means the peer has stopped reading.
                    if (client.pendingOutput().len > output_max) return false;
                    client.source.fdUpdate(.{ .readable = true, .writable = true }) catch
                        return false;
                    return true;
                }
            }
            return false;
        }
        client.clearOutput();
        client.source.fdUpdate(.{ .readable = true }) catch return false;
        return true;
    }

    fn onGreet(client: *Client) void {
        client.greet = null;
        if (client.feed.control and client.input.items.len == 0) {
            client.feed.ipc.sendSnapshot(client);
        }
    }

    fn onReadable(fd: c_int, mask: wl.EventMask, client: *Client) c_int {
        const ipc = client.feed.ipc;
        if ((mask.writable) and !client.flush()) {
            client.dead = true;
            client.clearOutput();
        }
        if (client.greet) |source| {
            source.remove();
            client.greet = null;
        }
        var eof = false;
        var buffer: [4096]u8 = undefined;
        while (true) {
            const count = std.c.read(fd, &buffer, buffer.len);
            if (count > 0) {
                // One chunk per callback; the fd is level-triggered for the rest.
                if (client.feed.control) {
                    const read: usize = @intCast(count);
                    client.input.appendSlice(ipc.gpa, buffer[0..read]) catch {
                        ipc.dropClient(client);
                        return 0;
                    };
                }
                break;
            }
            if (count < 0) {
                const err = std.posix.errno(count);
                if (err == .INTR) continue;
                if (err == .AGAIN) break;
                eof = true;
                break;
            }
            eof = true;
            break;
        }
        client.reading = true;
        if (client.feed.control) {
            var start: usize = 0;
            while (std.mem.findScalar(u8, client.input.items[start..], '\n')) |relative| {
                const newline = start + relative;
                const line = std.mem.trimEnd(u8, client.input.items[start..newline], "\r");
                commands.handle(ipc.server, line);
                start = newline + 1;
            }
            if (start > 0) {
                const rest = client.input.items.len - start;
                std.mem.copyForwards(
                    u8,
                    client.input.items[0..rest],
                    client.input.items[start..],
                );
                client.input.items.len = rest;
            }
            if (client.input.items.len > line_max) {
                client.reading = false;
                ipc.dropClient(client);
                return 0;
            }
        }
        client.reading = false;
        if (eof or client.dead) ipc.dropClient(client);
        return 0;
    }
};
