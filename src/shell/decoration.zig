const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const fx = @import("../ffi/scene_fx.zig");
const wl = ffi.wl;
const wlr = ffi.wlr;

// The compositor draws the frame, so clients must not draw a second one.
// xdg-decoration covers most toolkits; the legacy KDE protocol is the only
// decoration lever GTK/libadwaita honors.
pub const Decoration = struct {
    server: *Server,
    new_decoration: wl.Listener(*wlr.XdgToplevelDecorationV1) =
        ffi.bind(Decoration, "new_decoration", onNewDecoration),

    pub fn init(decoration: *Decoration, server: *Server) !void {
        decoration.* = .{ .server = server };
        const manager = try wlr.XdgDecorationManagerV1.create(server.display);
        manager.events.new_toplevel_decoration.add(&decoration.new_decoration);
        const kde: ?*fx.c.struct_wlr_server_decoration_manager = @ptrCast(
            fx.c.wlr_server_decoration_manager_create(@ptrCast(server.display)),
        );
        if (kde) |legacy| {
            fx.c.wlr_server_decoration_manager_set_default_mode(
                legacy,
                fx.c.WLR_SERVER_DECORATION_MANAGER_MODE_SERVER,
            );
        }
    }

    pub fn deinit(decoration: *Decoration) void {
        ffi.unlinkAll(decoration);
    }
};

const Handle = struct {
    decoration: *Decoration,
    object: *wlr.XdgToplevelDecorationV1,
    request_mode: wl.Listener(*wlr.XdgToplevelDecorationV1) =
        ffi.bind(Handle, "request_mode", onRequestMode),
    surface_commit: wl.Listener(*wlr.Surface) =
        ffi.bind(Handle, "surface_commit", onSurfaceCommit),
    destroy: wl.Listener(*wlr.XdgToplevelDecorationV1) =
        ffi.bind(Handle, "destroy", onDestroy),
};

fn force(handle: *Handle, always: bool) void {
    const object = handle.object;
    // set_mode schedules a configure, which wlroots refuses before the first commit.
    if (!object.toplevel.base.initialized) return;
    if (!always and object.scheduled_mode == .server_side) return;
    _ = object.setMode(.server_side);
}

fn onNewDecoration(decoration: *Decoration, object: *wlr.XdgToplevelDecorationV1) void {
    const gpa = decoration.server.gpa;
    const handle = gpa.create(Handle) catch return;
    handle.* = .{ .decoration = decoration, .object = object };
    object.events.request_mode.add(&handle.request_mode);
    object.toplevel.base.surface.events.commit.add(&handle.surface_commit);
    object.events.destroy.add(&handle.destroy);
    force(handle, false);
}

fn onRequestMode(handle: *Handle, _: *wlr.XdgToplevelDecorationV1) void {
    force(handle, true);
}

fn onSurfaceCommit(handle: *Handle, _: *wlr.Surface) void {
    force(handle, false);
}

fn onDestroy(handle: *Handle, _: *wlr.XdgToplevelDecorationV1) void {
    const gpa = handle.decoration.server.gpa;
    ffi.unlinkAll(handle);
    gpa.destroy(handle);
}
