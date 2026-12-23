const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;
const wm = @import("../wm/workspace.zig");

pub const Manager = struct {
    server: *Server,
    manager: ?*wlr.ExtWorkspaceManagerV1 = null,
    group: ?*wlr.ExtWorkspaceGroupHandleV1 = null,
    handles: [wm.workspaces_max]?*wlr.ExtWorkspaceHandleV1 = @splat(null),
    names: [wm.workspaces_max][16]u8 = undefined,
    commit: wl.Listener(*wlr.ExtWorkspaceManagerV1.event.Commit) =
        ffi.bind(Manager, "commit", onCommit),

    pub fn init(self: *Manager, server: *Server) !void {
        self.* = .{ .server = server };
        const manager = try wlr.ExtWorkspaceManagerV1.create(server.display, 1);
        self.manager = manager;
        self.group = try manager.createGroup(.{});
        manager.events.commit.add(&self.commit);
    }

    pub fn deinit(self: *Manager) void {
        ffi.unlinkAll(self);
    }

    pub fn sync(self: *Manager) void {
        const server = self.server;
        const manager = self.manager orelse return;
        const group = self.group.?;
        const count = server.policy.workspace_count;

        for (0..count) |index| {
            if (self.handles[index] == null) {
                const name = std.mem.printSentinel(
                    &self.names[index],
                    "{d}",
                    .{index + 1},
                    0,
                ) catch continue;
                const handle = manager.createWorkspace(name.ptr, .{ .activate = true }) catch continue;
                handle.setName(name.ptr);
                var coord: [1]u32 = .{@intCast(index)};
                handle.setCoordinates(&coord);
                handle.setGroup(group);
                self.handles[index] = handle;
            }
        }
        for (count..self.handles.len) |index| {
            if (self.handles[index]) |handle| handle.destroy();
            self.handles[index] = null;
        }

        var urgent_mask: [wm.workspaces_max]bool = @splat(false);
        var views = server.views.valueIterator();
        while (views.next()) |entry| {
            const view = entry.*;
            if (!view.urgent or view.window == null) continue;
            const place = server.policy.placement(view.ref) orelse continue;
            urgent_mask[place.workspace] = true;
        }

        for (0..count) |index| {
            const id: wm.WorkspaceId = @intCast(index);
            const handle = self.handles[index].?;
            const active = server.policy.isVisible(id);
            const occupied = active or server.policy.hasWindows(id);
            handle.setActive(active);
            handle.setUrgent(urgent_mask[index]);
            handle.setHidden(!occupied);
        }

        for (server.outputs.slots) |slot| {
            if (slot.live) |output| group.outputEnter(output.object);
        }
    }

    fn onCommit(self: *Manager, event: *wlr.ExtWorkspaceManagerV1.event.Commit) void {
        var iterator = event.requests.iterator(.forward);
        while (iterator.next()) |request| {
            if (request.type != .activate) continue;
            const workspace = request.data.activate.workspace orelse continue;
            for (self.handles, 0..) |handle, index| {
                if (handle == workspace) {
                    self.server.dispatch(.{ .select = @intCast(index) });
                    break;
                }
            }
        }
    }
};
