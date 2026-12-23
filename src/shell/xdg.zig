const Server = @import("../server.zig").Server;
const View = @import("view.zig").View;
const Box = @import("../wm/types.zig").Box;
const ffi = @import("../ffi/wlroots.zig");
const fx = @import("../ffi/scene_fx.zig");
const wl = ffi.wl;
const wlr = ffi.wlr;
const scene = @import("../render/scene.zig");
const lifetime = @import("../lifetime.zig");

pub const Shell = struct {
    server: *Server,
    new_toplevel: wl.Listener(*wlr.XdgToplevel) = ffi.bind(Shell, "new_toplevel", onToplevel),
    new_popup: wl.Listener(*wlr.XdgPopup) = ffi.bind(Shell, "new_popup", onPopup),

    pub fn init(shell: *Shell, server: *Server) !void {
        shell.* = .{ .server = server };
        const xdg = try wlr.XdgShell.create(server.display, 6);
        xdg.events.new_toplevel.add(&shell.new_toplevel);
        xdg.events.new_popup.add(&shell.new_popup);
    }

    pub fn deinit(shell: *Shell) void {
        ffi.unlinkAll(shell);
    }

    fn onToplevel(shell: *Shell, object: *wlr.XdgToplevel) void {
        const view = shell.server.createView() catch {
            object.base.surface.resource.postNoMemory();
            return;
        };
        view.role = .{ .xdg = .{ .view = view, .object = object } };
        const toplevel = &view.role.xdg;
        object.events.destroy.add(&toplevel.destroy);
        object.events.set_title.add(&toplevel.set_title);
        object.events.set_app_id.add(&toplevel.set_app_id);
        object.events.request_fullscreen.add(&toplevel.request_fullscreen);
        object.events.request_maximize.add(&toplevel.request_maximize);
        object.base.surface.events.commit.add(&toplevel.initial_commit);
        object.base.data = view;
        view.attach(object.base.surface);
    }

    fn onPopup(shell: *Shell, object: *wlr.XdgPopup) void {
        const popup = shell.server.gpa.create(Popup) catch {
            object.base.surface.resource.postNoMemory();
            return;
        };
        popup.* = .{ .server = shell.server, .object = object };
        object.base.data = popup;
        object.events.destroy.add(&popup.destroy);
        object.base.surface.events.commit.add(&popup.commit);
    }
};

pub const Toplevel = struct {
    view: *View,
    object: *wlr.XdgToplevel,
    destroy: wl.Listener(void) = ffi.bind(Toplevel, "destroy", onDestroy),
    initial_commit: wl.Listener(*wlr.Surface) =
        ffi.bind(Toplevel, "initial_commit", onInitialCommit),
    set_title: wl.Listener(void) = ffi.bind(Toplevel, "set_title", onChanged),
    set_app_id: wl.Listener(void) = ffi.bind(Toplevel, "set_app_id", onChanged),
    request_fullscreen: wl.Listener(void) =
        ffi.bind(Toplevel, "request_fullscreen", onFullscreen),
    request_maximize: wl.Listener(void) = ffi.bind(Toplevel, "request_maximize", onMaximize),

    pub fn geometry(toplevel: Toplevel) Box {
        return Box.from(toplevel.object.base.geometry);
    }

    fn onInitialCommit(toplevel: *Toplevel, _: *wlr.Surface) void {
        if (!toplevel.object.base.initial_commit) return;
        _ = toplevel.object.setSize(0, 0);
        _ = toplevel.object.setTiled(.{ .top = true, .bottom = true, .left = true, .right = true });
        _ = toplevel.object.setWmCapabilities(.{});
    }

    fn onChanged(toplevel: *Toplevel) void {
        toplevel.view.server.changed();
    }

    fn onMaximize(toplevel: *Toplevel) void {
        // xdg-shell requires a configure reply even when maximize is ignored.
        if (toplevel.object.base.initialized) _ = toplevel.object.base.scheduleConfigure();
    }

    fn onFullscreen(toplevel: *Toplevel) void {
        const view = toplevel.view;
        if (view.window == null or view.unmanaged) return;
        const place = view.server.policy.placement(view.ref) orelse return;
        const wants = toplevel.object.requested.fullscreen;
        if (wants and view.fullscreenDenied()) {
            _ = toplevel.object.base.scheduleConfigure();
            return;
        }
        if (wants != (place.mode == .fullscreen)) {
            view.server.dispatch(.{ .toggle_fullscreen = view.ref });
        } else {
            _ = toplevel.object.base.scheduleConfigure();
        }
    }

    fn onDestroy(toplevel: *Toplevel) void {
        toplevel.view.detach();
        toplevel.object.base.data = null;
        ffi.unlinkAll(toplevel);
        toplevel.view.retire();
    }
};

const Popup = struct {
    server: *Server,
    object: *wlr.XdgPopup,
    tree: ?*scene.Tree = null,
    destroy: wl.Listener(void) = ffi.bind(Popup, "destroy", onDestroy),
    tree_destroy: wl.Listener(void) = ffi.bind(Popup, "tree_destroy", onTreeDestroy),
    commit: wl.Listener(*wlr.Surface) = ffi.bind(Popup, "commit", onCommit),
    retired: lifetime.Item = .init(Popup, "retired"),

    fn onCommit(popup: *Popup, surface: *wlr.Surface) void {
        if (!popup.object.base.initial_commit) return;
        if (popup.tree == null) {
            if (parentTree(popup)) |host| {
                const tree = fx.popupTree(host, surface) catch {
                    surface.resource.postNoMemory();
                    return;
                };
                popup.tree = tree;
                fx.addSignal(&tree.node.events.destroy, &popup.tree_destroy);
            }
        }
        unconstrain(popup);
        _ = popup.object.base.scheduleConfigure();
    }

    fn unconstrain(popup: *Popup) void {
        var surface = popup.object.parent orelse return;
        for (0..64) |_| {
            const xdg = wlr.XdgSurface.tryFromWlrSurface(surface) orelse break;
            if (xdg.role != .popup) {
                if (xdg.role == .toplevel) {
                    const data = xdg.data orelse return;
                    const view: *View = @ptrCast(@alignCast(data));
                    unconstrainToplevelPopup(popup, view);
                }
                return;
            }
            const data = xdg.data orelse return;
            const parent_popup: *Popup = @ptrCast(@alignCast(data));
            surface = parent_popup.object.parent orelse return;
        }
        var box: wlr.Box = undefined;
        if (!popup.server.layer.popupConstraintBox(surface.getRootSurface(), &box)) return;
        wlr.XdgPopup.unconstrainFromBox(popup.object, &box);
    }

    fn unconstrainToplevelPopup(popup: *Popup, view: *View) void {
        const window = if (view.window) |*w| w else return;
        const place = popup.server.policy.placement(view.ref) orelse return;
        const output_id = place.output orelse return;
        const output = popup.server.outputs.objectOf(output_id) orelse return;
        var full: wlr.Box = undefined;
        popup.server.layout.getBox(output, &full);
        if (full.width <= 0 or full.height <= 0) return;
        var lx: c_int = 0;
        var ly: c_int = 0;
        _ = fx.c.wlr_scene_node_coords(&window.popups.node, &lx, &ly);
        var box: wlr.Box = .{
            .x = full.x - lx,
            .y = full.y - ly,
            .width = full.width,
            .height = full.height,
        };
        wlr.XdgPopup.unconstrainFromBox(popup.object, &box);
    }

    fn parentTree(popup: *Popup) ?*scene.Tree {
        const raw = popup.object.parent orelse return null;
        if (wlr.XdgSurface.tryFromWlrSurface(raw)) |parent| {
            const data = parent.data orelse return null;
            return switch (parent.role) {
                .toplevel => if (@as(*View, @ptrCast(@alignCast(data))).window) |window|
                    window.popups
                else
                    null,
                .popup => @as(*Popup, @ptrCast(@alignCast(data))).tree,
                .none => null,
            };
        }
        return popup.server.layer.treeForSurface(raw.getRootSurface());
    }

    fn onTreeDestroy(popup: *Popup) void {
        ffi.unlink(&popup.tree_destroy);
        popup.tree = null;
    }

    fn onDestroy(popup: *Popup) void {
        popup.object.base.data = null;
        ffi.unlinkAll(popup);
        if (popup.tree) |tree| scene.destroyTree(tree);
        popup.server.retired.retire(&popup.retired);
    }
};
