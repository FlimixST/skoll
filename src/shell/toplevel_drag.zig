const std = @import("std");
const Server = @import("../server.zig").Server;
const View = @import("view.zig").View;
const ffi = @import("../ffi/wlroots.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;
const generated = @import("wayland").server;
const types = @import("../wm/types.zig");
const Box = types.Box;

const Drag = struct {
    manager: *Manager,
    resource: *generated.xdg.ToplevelDragV1,
    source: ?*wlr.DataSource = null,
    toplevel: ?*wlr.XdgToplevel = null,
    off_x: i32 = 0,
    off_y: i32 = 0,
    source_destroy: wl.Listener(*wlr.DataSource) = ffi.bind(Drag, "source_destroy", onSourceDestroy),
    toplevel_destroy: wl.Listener(void) = ffi.bind(Drag, "toplevel_destroy", onToplevelDestroy),
};

// xdg-toplevel-drag-v1: bind one toplevel to a specific wl_data_source drag.
pub const Manager = struct {
    server: *Server,
    global: ?*wl.Global = null,
    drags: std.ArrayList(*Drag) = .empty,
    active: ?*Drag = null,
    seat_drag: ?*wlr.Drag = null,
    drag_icon: ?*wlr.SceneTree = null,
    restore_tiled: bool = false,
    origin_tiled: bool = false,
    request_start_drag: wl.Listener(*wlr.Seat.event.RequestStartDrag) =
        ffi.bind(Manager, "request_start_drag", onRequestStartDrag),
    drag_destroy: wl.Listener(*wlr.Drag) = ffi.bind(Manager, "drag_destroy", onSeparateDragDestroy),
    drag_icon_destroy: wl.Listener(*wlr.Drag.Icon) =
        ffi.bind(Manager, "drag_icon_destroy", onDragIconDestroy),

    pub fn init(state: *Manager, server: *Server) !void {
        state.* = .{ .server = server };
        state.global = try wl.Global.create(
            server.display,
            generated.xdg.ToplevelDragManagerV1,
            1,
            *Manager,
            state,
            bind,
        );
        server.input.seat.events.request_start_drag.add(&state.request_start_drag);
    }

    pub fn deinit(state: *Manager) void {
        ffi.unlinkAll(state);
        state.drag_icon = null;
        state.active = null;
        state.seat_drag = null;
        while (state.drags.last()) |drag| drag.resource.destroy();
        state.drags.deinit(state.server.gpa);
        if (state.global) |global| global.destroy();
        state.global = null;
    }

    pub fn attached(state: *Manager) ?*View {
        const drag = state.active orelse return null;
        const toplevel = drag.toplevel orelse return null;
        const data = toplevel.base.data orelse return null;
        const view: *View = @ptrCast(@alignCast(data));
        return if (view.window != null) view else null;
    }

    pub fn adopt(state: *Manager, view: *View, was_floating: bool) ?Box {
        if (state.attached() != view) return null;
        state.restore_tiled = !was_floating;
        return state.cursorBox(view);
    }

    pub fn track(state: *Manager) void {
        const view = state.attached() orelse return;
        const place = state.server.policy.placement(view.ref) orelse return;
        if (place.mode != .floating) return;
        state.server.floatDrag(view.ref, state.cursorBox(view));
    }

    pub fn trackIcon(state: *Manager) void {
        const tree = state.drag_icon orelse return;
        const cursor = state.server.input.cursor.object;
        wlr.SceneNode.setPosition(&tree.node, types.clampCoord(cursor.x), types.clampCoord(cursor.y));
    }

    fn attachIcon(state: *Manager, drag: *wlr.Drag) void {
        const icon = drag.icon orelse return;
        if (state.drag_icon != null) {
            ffi.unlink(&state.drag_icon_destroy);
            state.drag_icon = null;
        }
        const tree = wlr.SceneTree.createSceneDragIcon(
            @ptrCast(state.server.scene.layer(.dnd_icons)),
            icon,
        ) catch return;
        state.drag_icon = tree;
        icon.events.destroy.add(&state.drag_icon_destroy);
        state.trackIcon();
    }

    fn cursorBox(state: *Manager, view: *View) Box {
        const drag = state.active orelse return .{};
        const cursor = state.server.input.cursor.object;
        const border = state.server.config.style.border_width;
        const width = if (view.committed_box.hasArea()) view.committed_box.width else 1;
        const height = if (view.committed_box.hasArea()) view.committed_box.height else 1;
        return .{
            .x = types.clampCoord(cursor.x - @as(f64, @floatFromInt(drag.off_x)) - @as(f64, @floatFromInt(border))),
            .y = types.clampCoord(cursor.y - @as(f64, @floatFromInt(drag.off_y)) - @as(f64, @floatFromInt(border))),
            .width = width,
            .height = height,
        };
    }

    fn begin(state: *Manager, drag: *wlr.Drag, origin: *wlr.Surface) void {
        if (state.active != null) return;
        const source = drag.source orelse return;
        for (state.drags.items) |candidate| {
            if (candidate.source != source) continue;
            state.active = candidate;
            state.seat_drag = drag;
            state.restore_tiled = false;
            state.origin_tiled = if (View.fromSurface(origin)) |view| blk: {
                if (view.window == null) break :blk false;
                const place = state.server.policy.placement(view.ref) orelse break :blk false;
                break :blk place.mode == .tiled;
            } else false;
            ffi.unlink(&state.drag_destroy);
            drag.events.destroy.add(&state.drag_destroy);
            state.engage();
            return;
        }
    }

    fn engage(state: *Manager) void {
        const view = state.attached() orelse return;
        const place = state.server.policy.placement(view.ref) orelse return;
        if (place.mode != .tiled) return;
        state.restore_tiled = true;
        state.server.dispatch(.{
            .float_view = .{ .view = view.ref, .box = state.cursorBox(view) },
        });
    }

    fn finishDrop(state: *Manager) void {
        const view = state.attached();
        const tile = view != null and state.restore_tiled and state.origin_tiled;
        state.active = null;
        state.seat_drag = null;
        state.restore_tiled = false;
        state.origin_tiled = false;
        if (tile) state.server.dispatch(.{ .tile_view = view.?.ref });
    }
};

fn dataSourceFromResource(resource: *wl.DataSource) ?*wlr.DataSource {
    // wlr_client_data_source embeds wlr_data_source at offset 0.
    const raw: *wl.Resource = @ptrCast(resource);
    const data = raw.getUserData() orelse return null;
    return @ptrCast(@alignCast(data));
}

fn bind(client: *wl.Client, state: *Manager, version: u32, id: u32) void {
    const manager = generated.xdg.ToplevelDragManagerV1.create(client, version, id) catch {
        client.postNoMemory();
        return;
    };
    manager.setHandler(*Manager, onManagerRequest, null, state);
}

fn onManagerRequest(
    manager: *generated.xdg.ToplevelDragManagerV1,
    request: generated.xdg.ToplevelDragManagerV1.Request,
    state: *Manager,
) void {
    switch (request) {
        .get_xdg_toplevel_drag => |value| {
            const source = dataSourceFromResource(value.data_source) orelse {
                manager.postError(.invalid_source, "data source is not valid");
                return;
            };
            if (state.server.input.seat.selection_source == source) {
                manager.postError(.invalid_source, "data source is already used for selection");
                return;
            }
            for (state.drags.items) |existing| {
                if (existing.source == source) {
                    manager.postError(.invalid_source, "data source already has a toplevel drag");
                    return;
                }
            }
            createDrag(state, manager, value.id, source) catch manager.postNoMemory();
        },
        .destroy => manager.destroy(),
    }
}

fn onDragRequest(
    resource: *generated.xdg.ToplevelDragV1,
    request: generated.xdg.ToplevelDragV1.Request,
    drag: *Drag,
) void {
    switch (request) {
        .destroy => {
            if (drag.manager.active == drag) {
                if (drag.manager.seat_drag) |seat_drag| {
                    if (!seat_drag.dropped) {
                        resource.postError(.ongoing_drag, "the drag has not ended yet");
                        return;
                    }
                }
            }
            resource.destroy();
        },
        .attach => |value| attach(drag, value.toplevel, value.x_offset, value.y_offset),
    }
}

fn onDragResourceDestroy(_: *generated.xdg.ToplevelDragV1, drag: *Drag) void {
    const state = drag.manager;
    if (state.active == drag) state.finishDrop();
    unwatchSource(drag);
    unwatchToplevel(drag);
    if (std.mem.findScalar(*Drag, state.drags.items, drag)) |index| {
        _ = state.drags.swapRemove(index);
    }
    state.server.gpa.destroy(drag);
}

fn onSourceDestroy(drag: *Drag, _: *wlr.DataSource) void {
    unwatchSource(drag);
}

fn onToplevelDestroy(drag: *Drag) void {
    unwatchToplevel(drag);
}

fn attach(
    drag: *Drag,
    resource: *generated.xdg.Toplevel,
    x_offset: i32,
    y_offset: i32,
) void {
    const toplevel = wlr.XdgToplevel.fromResource(resource) orelse return;
    if (drag.toplevel) |current| {
        if (current != toplevel and current.base.surface.mapped) {
            drag.resource.postError(
                .toplevel_attached,
                "a mapped toplevel is already attached to this drag",
            );
            return;
        }
        unwatchToplevel(drag);
    }
    drag.toplevel = toplevel;
    drag.off_x = x_offset;
    drag.off_y = y_offset;
    toplevel.events.destroy.add(&drag.toplevel_destroy);
    if (drag.manager.active == drag) drag.manager.engage();
}

fn unwatchSource(drag: *Drag) void {
    ffi.unlink(&drag.source_destroy);
    drag.source = null;
}

fn unwatchToplevel(drag: *Drag) void {
    ffi.unlink(&drag.toplevel_destroy);
    drag.toplevel = null;
}

fn onRequestStartDrag(state: *Manager, event: *wlr.Seat.event.RequestStartDrag) void {
    const seat = state.server.input.seat;
    if (!seat.validatePointerGrabSerial(event.origin, event.serial)) {
        if (event.drag.source) |source| wlr.DataSource.destroy(source);
        return;
    }
    seat.startPointerDrag(event.drag, event.serial);
    state.begin(event.drag, event.origin);
    state.attachIcon(event.drag);
}

fn onDragIconDestroy(state: *Manager, _: *wlr.Drag.Icon) void {
    ffi.unlink(&state.drag_icon_destroy);
    state.drag_icon = null;
}

fn onSeparateDragDestroy(state: *Manager, _: *wlr.Drag) void {
    ffi.unlink(&state.drag_destroy);
    state.finishDrop();
}

fn createDrag(
    state: *Manager,
    manager: *generated.xdg.ToplevelDragManagerV1,
    id: u32,
    source: ?*wlr.DataSource,
) !void {
    const gpa = state.server.gpa;
    const drag = try gpa.create(Drag);
    errdefer gpa.destroy(drag);
    const resource = try generated.xdg.ToplevelDragV1.create(
        manager.getClient(),
        manager.getVersion(),
        id,
    );
    errdefer resource.destroy();
    drag.* = .{ .manager = state, .resource = resource, .source = source };
    try state.drags.append(gpa, drag);
    if (source) |src| src.events.destroy.add(&drag.source_destroy);
    resource.setHandler(*Drag, onDragRequest, onDragResourceDestroy, drag);
}

test "lifetime: drag list allocation failure releases the resource and object" {
    const display = try wl.Server.create();
    defer display.destroy();
    var sockets: [2]c_int = undefined;
    const status = std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &sockets);
    try std.testing.expectEqual(@as(c_int, 0), status);
    defer _ = std.c.close(sockets[1]);
    const client = wl.Client.create(display, sockets[0]) orelse {
        _ = std.c.close(sockets[0]);
        return error.WaylandClientCreateFailed;
    };
    defer client.destroy();
    const manager = try generated.xdg.ToplevelDragManagerV1.create(client, 1, 2);
    defer manager.destroy();

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var server: Server = undefined;
    server.gpa = failing.allocator();
    var state: Manager = .{ .server = &server };
    try std.testing.expectError(error.OutOfMemory, createDrag(&state, manager, 3, null));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try std.testing.expect(client.getObject(3) == null);
    try std.testing.expectEqual(@as(usize, 0), state.drags.items.len);
}
