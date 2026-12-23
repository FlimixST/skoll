const std = @import("std");
const Server = @import("../server.zig").Server;
const View = @import("view.zig").View;
const Box = @import("../wm/types.zig").Box;
const ffi = @import("../ffi/wlroots.zig");
const fx = @import("../ffi/scene_fx.zig");
const wl = ffi.wl;
const wlr = ffi.wlr;
const Configure = wlr.XwaylandSurface.event.Configure;

const config_window_x: u16 = 1 << 0;
const config_window_y: u16 = 1 << 1;
const config_window_width: u16 = 1 << 2;
const config_window_height: u16 = 1 << 3;
const wm_hint_urgency: u32 = 1 << 8;
const configure_replies_max: u8 = 4;

pub const Shell = struct {
    server: *Server,
    object: ?*wlr.Xwayland,
    ready: wl.Listener(void) = ffi.bind(Shell, "ready", onReady),
    new_surface: wl.Listener(*wlr.XwaylandSurface) = ffi.bind(Shell, "new_surface", onSurface),
    destroy: wl.Listener(void) = ffi.bind(Shell, "destroy", onDestroy),

    pub fn init(shell: *Shell, server: *Server, compositor: *wlr.Compositor) !void {
        shell.* = .{ .server = server, .object = null };
        // Lazy: spawn Xwayland when the first X client connects, not at startup.
        const object = try wlr.Xwayland.create(server.display, compositor, true);
        shell.object = object;
        object.events.new_surface.add(&shell.new_surface);
        object.events.ready.add(&shell.ready);
        object.events.destroy.add(&shell.destroy);
        object.setSeat(server.input.seat);
        // Children launched from the compositor need the display before it is ready.
        _ = ffi.setenv("DISPLAY", object.display_name, 1);
        std.log.info("XWayland on DISPLAY={s}", .{std.mem.span(object.display_name)});
    }

    fn onSurface(shell: *Shell, object: *wlr.XwaylandSurface) void {
        const view = shell.server.createView() catch {
            std.log.err("cannot allocate X11 view", .{});
            object.close();
            return;
        };
        view.role = .{ .x11 = .{ .view = view, .object = object } };
        object.data = view;
        const toplevel = &view.role.x11;
        object.events.associate.add(&toplevel.associate);
        object.events.dissociate.add(&toplevel.dissociate);
        object.events.destroy.add(&toplevel.destroy);
        object.events.request_configure.add(&toplevel.request_configure);
        object.events.set_geometry.add(&toplevel.set_geometry);
        object.events.set_override_redirect.add(&toplevel.set_override_redirect);
        object.events.request_activate.add(&toplevel.request_activate);
        object.events.request_fullscreen.add(&toplevel.request_fullscreen);
        object.events.set_title.add(&toplevel.set_title);
        object.events.set_class.add(&toplevel.set_class);
        object.events.set_hints.add(&toplevel.set_hints);
        object.events.set_size_hints.add(&toplevel.set_size_hints);
    }

    pub fn setDefaultCursor(shell: *Shell) void {
        const object = shell.object orelse return;
        const xcursor = shell.server.input.cursor.theme.getXcursor("default", 1) orelse return;
        if (xcursor.image_count == 0) return;
        const image = xcursor.images[0];
        object.setCursor(image.getBuffer(), @intCast(image.hotspot_x), @intCast(image.hotspot_y));
    }

    fn onReady(shell: *Shell) void {
        shell.setDefaultCursor();
        std.log.info("XWayland ready: DISPLAY={s}", .{std.mem.span(shell.object.?.display_name)});
    }

    fn onDestroy(shell: *Shell) void {
        ffi.unlinkAll(shell);
        shell.object = null;
    }

    pub fn deinit(shell: *Shell) void {
        if (shell.object) |object| object.destroy();
    }
};

pub const Toplevel = struct {
    view: *View,
    object: *wlr.XwaylandSurface,
    configure_replies: u8 = 0,
    associate: wl.Listener(void) = ffi.bind(Toplevel, "associate", onAssociate),
    dissociate: wl.Listener(void) = ffi.bind(Toplevel, "dissociate", onDissociate),
    destroy: wl.Listener(void) = ffi.bind(Toplevel, "destroy", onDestroy),
    request_configure: wl.Listener(*Configure) =
        ffi.bind(Toplevel, "request_configure", onConfigure),
    set_geometry: wl.Listener(void) = ffi.bind(Toplevel, "set_geometry", onGeometry),
    set_override_redirect: wl.Listener(void) =
        ffi.bind(Toplevel, "set_override_redirect", onOverrideRedirect),
    request_activate: wl.Listener(void) = ffi.bind(Toplevel, "request_activate", onActivate),
    request_fullscreen: wl.Listener(void) = ffi.bind(Toplevel, "request_fullscreen", onFullscreen),
    set_title: wl.Listener(void) = ffi.bind(Toplevel, "set_title", onChanged),
    set_class: wl.Listener(void) = ffi.bind(Toplevel, "set_class", onChanged),
    set_hints: wl.Listener(void) = ffi.bind(Toplevel, "set_hints", onHints),
    set_size_hints: wl.Listener(void) = ffi.bind(Toplevel, "set_size_hints", onSizeHints),

    pub fn geometry(toplevel: Toplevel, surface: *wlr.Surface) Box {
        return .{
            .x = if (toplevel.object.override_redirect) toplevel.object.x else 0,
            .y = if (toplevel.object.override_redirect) toplevel.object.y else 0,
            .width = surface.current.width,
            .height = surface.current.height,
        };
    }

    pub fn limitBox(box: Box) Box {
        return .{
            .x = std.math.clamp(box.x, std.math.minInt(i16), std.math.maxInt(i16)),
            .y = std.math.clamp(box.y, std.math.minInt(i16), std.math.maxInt(i16)),
            .width = std.math.clamp(box.width, 1, std.math.maxInt(u16)),
            .height = std.math.clamp(box.height, 1, std.math.maxInt(u16)),
        };
    }

    pub fn sendConfigure(toplevel: Toplevel, box: Box) void {
        toplevel.object.configure(
            @intCast(box.x),
            @intCast(box.y),
            @intCast(box.width),
            @intCast(box.height),
        );
    }

    fn onAssociate(toplevel: *Toplevel) void {
        toplevel.view.attach(toplevel.object.surface.?);
    }

    fn onDissociate(toplevel: *Toplevel) void {
        toplevel.view.detach();
    }

    fn onConfigure(toplevel: *Toplevel, event: *Configure) void {
        const view = toplevel.view;
        const obj = toplevel.object;
        const requested = limitBox(.{
            .x = if (event.mask & config_window_x != 0) event.x else obj.x,
            .y = if (event.mask & config_window_y != 0) event.y else obj.y,
            .width = if (event.mask & config_window_width != 0) event.width else obj.width,
            .height = if (event.mask & config_window_height != 0) event.height else obj.height,
        });
        const place = view.server.policy.placement(view.ref);
        // An unmapped or free-floating window owns its geometry: ack what it
        // asked for. A tiled or fullscreen one is compositor-authoritative.
        if (view.window == null or view.unmanaged or (place != null and place.?.mode == .floating)) {
            toplevel.sendConfigure(requested);
            if (view.window != null and !view.unmanaged) {
                const border = @max(0, view.server.config.style.border_width);
                const outer = Box{
                    .x = requested.x - border,
                    .y = requested.y - border,
                    .width = requested.width + 2 * border,
                    .height = requested.height + 2 * border,
                };
                view.configured_box = requested;
                _ = view.server.dispatch(.{ .place_float = .{ .view = view.ref, .box = outer } });
            }
            return;
        }
        const before = view.configured_box;
        if (place) |assigned| view.configure(assigned.assigned_box, assigned.mode);
        if (place == null or std.meta.eql(before, view.configured_box)) {
            if (view.configured_box) |target| {
                if (toplevel.configure_replies < configure_replies_max) {
                    toplevel.configure_replies += 1;
                    toplevel.sendConfigure(target);
                }
            }
        }
    }

    fn onGeometry(toplevel: *Toplevel) void {
        if (!toplevel.object.override_redirect) return;
        toplevel.view.measure();
        // Menus and submenus move themselves; follow on the same event instead
        // of waiting for the next project pass.
        if (toplevel.view.window) |*window| {
            fx.c.wlr_scene_node_set_position(
                &window.root.node,
                toplevel.view.committed_box.x,
                toplevel.view.committed_box.y,
            );
        }
    }

    fn onOverrideRedirect(toplevel: *Toplevel) void {
        if (toplevel.view.window != null) toplevel.view.remap();
    }

    // An X client asks for focus (an override-redirect menu, or a managed dialog).
    fn onActivate(toplevel: *Toplevel) void {
        const view = toplevel.view;
        if (view.window == null) return;
        if (view.unmanaged) {
            if (toplevel.object.overrideRedirectWantsFocus()) {
                view.server.focus.focusOverride(view.server, view);
            }
        } else {
            _ = view.server.focusWindow(view);
        }
    }

    fn onFullscreen(toplevel: *Toplevel) void {
        const view = toplevel.view;
        if (view.unmanaged) return;
        const wants = toplevel.object.fullscreen;
        // wlroots sets _NET_WM_STATE_FULLSCREEN before emitting this signal;
        // clear it back so a Wine/SDL re-request does not stick after leaving fullscreen.
        if (wants and view.fullscreenDenied()) {
            toplevel.object.setFullscreen(false);
            if (view.configured_box) |assigned| {
                const obj = toplevel.object;
                if (obj.x != assigned.x or obj.y != assigned.y or
                    obj.width != assigned.width or obj.height != assigned.height)
                {
                    toplevel.sendConfigure(assigned);
                }
            }
            return;
        }
        // X11 games ask before the first map. Record it and tell the client now;
        // mapView applies it once the policy has placed the window.
        const place = view.server.policy.placement(view.ref) orelse {
            view.pending_fullscreen = wants;
            toplevel.object.setFullscreen(wants);
            return;
        };
        if (wants != (place.mode == .fullscreen)) {
            view.server.dispatch(.{ .toggle_fullscreen = view.ref });
        } else if (wants) {
            toplevel.object.setFullscreen(true);
        }
    }

    fn onChanged(toplevel: *Toplevel) void {
        toplevel.view.server.changed();
    }

    fn onHints(toplevel: *Toplevel) void {
        const hints = toplevel.object.hints orelse return;
        if (hints.flags & wm_hint_urgency != 0) {
            if (toplevel.view.surface) |surface| {
                toplevel.view.server.markUrgent(surface, false);
            }
        }
    }

    fn onSizeHints(toplevel: *Toplevel) void {
        const view = toplevel.view;
        if (view.window == null or view.unmanaged) return;
        view.server.changed();
    }

    fn onDestroy(toplevel: *Toplevel) void {
        toplevel.object.data = null;
        toplevel.view.detach();
        ffi.unlinkAll(toplevel);
        toplevel.view.retire();
    }
};
