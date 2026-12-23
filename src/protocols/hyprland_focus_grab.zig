const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const fx = @import("../ffi/scene_fx.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;
const generated = @import("wayland").server;

pub const Manager = struct {
    server: *Server,
    global: ?*wl.Global = null,
    active: ?*FocusGrab = null,
    swallow_release: bool = false,

    pub fn init(self: *Manager, server: *Server) !void {
        self.* = .{ .server = server };
        self.global = try wl.Global.create(
            server.display,
            generated.hyprland.FocusGrabManagerV1,
            1,
            *Manager,
            self,
            bind,
        );
    }

    pub fn deinit(self: *Manager) void {
        if (self.active) |grab| self.deactivate(grab, false);
        if (self.global) |global| global.destroy();
        self.global = null;
    }

    pub fn handleButton(self: *Manager, pressed: bool, surface: ?*wlr.Surface) bool {
        if (pressed) {
            const active = self.active orelse return false;
            if (self.server.layer.exclusiveTarget(null)) |exclusive| {
                if (!ownsSurface(active, exclusive)) return false;
            }
            if (ownsSurface(active, surface)) return false;
            self.swallow_release = true;
            self.deactivate(active, true);
            return true;
        }
        if (self.swallow_release) {
            self.swallow_release = false;
            return true;
        }
        return false;
    }

    pub fn target(self: *Manager, focused: ?*wlr.Surface) ?*wlr.Surface {
        const grab = self.active orelse return null;
        if (focused) |surface| {
            if (ownsSurface(grab, surface) and self.server.surfaceVisible(surface)) {
                grab.ever_visible = true;
                return surface;
            }
        }
        for (grab.committed.items) |surface| {
            if (self.server.surfaceVisible(surface)) {
                grab.ever_visible = true;
                return surface;
            }
        }
        // Keep a freshly committed grab alive until its popup surface maps.
        if (grab.ever_visible) self.deactivate(grab, true);
        return null;
    }

    fn deactivate(self: *Manager, grab: *FocusGrab, notify: bool) void {
        if (self.active == grab) {
            self.active = null;
            self.server.changed();
        }
        grab.ever_visible = false;
        grab.pending.clearRetainingCapacity();
        grab.committed.clearRetainingCapacity();
        grab.clearRefs();
        if (notify) grab.resource.sendCleared();
    }

    fn bind(client: *wl.Client, self: *Manager, version: u32, id: u32) void {
        const manager = generated.hyprland.FocusGrabManagerV1.create(
            client,
            version,
            id,
        ) catch {
            client.postNoMemory();
            return;
        };
        manager.setHandler(*Manager, onManagerRequest, null, self);
    }

    fn onManagerRequest(
        manager: *generated.hyprland.FocusGrabManagerV1,
        request: generated.hyprland.FocusGrabManagerV1.Request,
        self: *Manager,
    ) void {
        switch (request) {
            .create_grab => |value| {
                self.createGrab(
                    manager.getClient(),
                    manager.getVersion(),
                    value.grab,
                ) catch manager.postNoMemory();
            },
            .destroy => manager.destroy(),
        }
    }

    fn createGrab(self: *Manager, client: *wl.Client, version: u32, id: u32) !void {
        const resource = generated.hyprland.FocusGrabV1.create(
            client,
            version,
            id,
        ) catch return error.OutOfMemory;
        errdefer resource.destroy();
        const grab = try self.server.gpa.create(FocusGrab);
        grab.* = .{ .manager = self, .resource = resource };
        resource.setHandler(*FocusGrab, onGrabRequest, onGrabDestroy, grab);
    }
};

const FocusGrab = struct {
    manager: *Manager,
    resource: *generated.hyprland.FocusGrabV1,
    pending: std.ArrayList(*wlr.Surface) = .empty,
    committed: std.ArrayList(*wlr.Surface) = .empty,
    refs: std.ArrayList(*SurfaceRef) = .empty,
    ever_visible: bool = false,

    fn addSurface(grab: *FocusGrab, surface: *wlr.Surface) !void {
        const gpa = grab.manager.server.gpa;
        for (grab.refs.items) |ref| {
            if (ref.surface != surface) continue;
            if (ref.pending_remove) {
                try grab.pending.append(gpa, surface);
                ref.pending_remove = false;
            }
            return;
        }
        try grab.pending.append(gpa, surface);
        errdefer _ = grab.pending.pop();
        const ref = try gpa.create(SurfaceRef);
        errdefer gpa.destroy(ref);
        ref.* = .{ .grab = grab, .surface = surface };
        try grab.refs.append(gpa, ref);
        surface.events.destroy.add(&ref.destroy);
        surface.events.map.add(&ref.map);
        surface.events.unmap.add(&ref.unmap);
    }

    fn removeSurface(grab: *FocusGrab, surface: *wlr.Surface) void {
        removeSurfaceFrom(&grab.pending, surface);
        for (grab.refs.items, 0..) |ref, index| {
            if (ref.surface != surface) continue;
            ref.pending_remove = std.mem.findScalar(
                *wlr.Surface,
                grab.committed.items,
                surface,
            ) != null;
            if (!ref.pending_remove) grab.dropRef(index);
            return;
        }
    }

    fn commit(grab: *FocusGrab) !void {
        const manager = grab.manager;
        const gpa = manager.server.gpa;
        try grab.committed.replaceRange(gpa, 0, grab.committed.items.len, grab.pending.items);
        var index = grab.refs.items.len;
        while (index > 0) {
            index -= 1;
            if (grab.refs.items[index].pending_remove) grab.dropRef(index);
        }
        if (grab.committed.items.len == 0) {
            if (manager.active == grab) manager.deactivate(grab, true);
            return;
        }
        if (manager.active != grab) {
            if (manager.active) |old| manager.deactivate(old, true);
            manager.active = grab;
        }
        manager.server.changed();
    }

    fn dropRef(grab: *FocusGrab, index: usize) void {
        const ref = grab.refs.swapRemove(index);
        ffi.unlinkAll(ref);
        grab.manager.server.gpa.destroy(ref);
    }

    fn clearRefs(grab: *FocusGrab) void {
        while (grab.refs.pop()) |ref| {
            ffi.unlinkAll(ref);
            grab.manager.server.gpa.destroy(ref);
        }
    }
};

const SurfaceRef = struct {
    grab: *FocusGrab,
    surface: *wlr.Surface,
    pending_remove: bool = false,
    destroy: wl.Listener(*wlr.Surface) = ffi.bind(SurfaceRef, "destroy", onSurfaceRefDestroy),
    map: wl.Listener(void) = ffi.bind(SurfaceRef, "map", onSurfaceRefMap),
    unmap: wl.Listener(void) = ffi.bind(SurfaceRef, "unmap", onSurfaceRefUnmap),
};

fn ownsSurface(grab: *FocusGrab, surface: ?*wlr.Surface) bool {
    const hit = surface orelse return false;
    const root = hit.getRootSurface();
    for (grab.committed.items) |item| {
        if (item == hit or item == root) return true;
    }
    return false;
}

fn removeSurfaceFrom(list: *std.ArrayList(*wlr.Surface), surface: *wlr.Surface) void {
    if (std.mem.findScalar(*wlr.Surface, list.items, surface)) |index| {
        _ = list.swapRemove(index);
    }
}

fn surfaceFromResource(surface: *generated.wl.Surface) ?*wlr.Surface {
    return @ptrCast(fx.c.wlr_surface_from_resource(@ptrCast(@alignCast(surface))));
}

fn onGrabRequest(
    resource: *generated.hyprland.FocusGrabV1,
    request: generated.hyprland.FocusGrabV1.Request,
    grab: *FocusGrab,
) void {
    switch (request) {
        .add_surface => |value| {
            if (surfaceFromResource(value.surface)) |target| {
                grab.addSurface(target) catch resource.postNoMemory();
            }
        },
        .remove_surface => |value| {
            if (surfaceFromResource(value.surface)) |target| grab.removeSurface(target);
        },
        .commit => grab.commit() catch resource.postNoMemory(),
        .destroy => resource.destroy(),
    }
}

fn onGrabDestroy(_: *generated.hyprland.FocusGrabV1, grab: *FocusGrab) void {
    const manager = grab.manager;
    manager.deactivate(grab, false);
    const gpa = manager.server.gpa;
    grab.pending.deinit(gpa);
    grab.committed.deinit(gpa);
    grab.refs.deinit(gpa);
    gpa.destroy(grab);
}

fn onSurfaceRefDestroy(ref: *SurfaceRef, surface: *wlr.Surface) void {
    const grab = ref.grab;
    const manager = grab.manager;
    std.debug.assert(ref.surface == surface);
    removeSurfaceFrom(&grab.committed, surface);
    grab.removeSurface(surface);
    if (manager.active == grab and grab.committed.items.len == 0) {
        manager.deactivate(grab, true);
    } else if (manager.active == grab) {
        manager.server.changed();
    }
}

fn onSurfaceRefMap(ref: *SurfaceRef) void {
    if (ref.grab.manager.active == ref.grab) ref.grab.manager.server.changed();
}

fn onSurfaceRefUnmap(ref: *SurfaceRef) void {
    if (ref.grab.manager.active == ref.grab) ref.grab.manager.server.changed();
}
