const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const wl = ffi.wl;
const wlr = ffi.wlr;
const zwlr = @import("wayland").server.zwlr;
const scene = @import("../render/scene.zig");
const fx = @import("../ffi/scene_fx.zig");
const wm = @import("../wm/workspace.zig");
const types = @import("../wm/types.zig");
const exclusive = @import("../wm/exclusive.zig");
const Box = types.Box;

extern "c" fn wlr_layer_surface_v1_get_exclusive_edge(surface: *wlr.LayerSurfaceV1) c_int;

pub const Shell = struct {
    server: *Server,
    surfaces: std.ArrayList(*Surface) = .empty,
    usable: [wm.outputs_max]?Box = @splat(null),
    new_surface: wl.Listener(*wlr.LayerSurfaceV1) =
        ffi.bind(Shell, "new_surface", onNewSurface),

    pub fn init(shell: *Shell, server: *Server) !void {
        shell.* = .{ .server = server };
        const object = try wlr.LayerShellV1.create(server.display, 4);
        object.events.new_surface.add(&shell.new_surface);
    }

    pub fn deinit(shell: *Shell) void {
        ffi.unlink(&shell.new_surface);
        while (shell.surfaces.last()) |surface| wlr.LayerSurfaceV1.destroy(surface.handle);
        shell.surfaces.deinit(shell.server.gpa);
    }

    // The keyboard-interactive layer surface a scene node belongs to, popups
    // included. Clicking it takes the keyboard, like a launcher or a bar menu.
    pub fn interactiveFromNode(
        shell: *Shell,
        node: ?*fx.c.struct_wlr_scene_node,
    ) ?*wlr.LayerSurfaceV1 {
        var current = node;
        while (current) |item_node| {
            for (shell.surfaces.items) |surface| {
                if (!surface.mapped) continue;
                if (surface.handle.current.keyboard_interactive == .none) continue;
                if (@intFromPtr(item_node) == @intFromPtr(&surface.scene.tree.node)) return surface.handle;
            }
            const parent = item_node.parent;
            current = if (parent == null) null else &parent[0].node;
        }
        return null;
    }

    fn visible(surface: *const Surface) bool {
        const output = surface.handle.output orelse return false;
        return surface.mapped and output.enabled and surface.shell.server.layout.get(output) != null;
    }

    pub fn keyboardTarget(shell: *const Shell, target: *wlr.Surface) bool {
        for (shell.surfaces.items) |surface| {
            if (surface.handle.surface != target) continue;
            return visible(surface) and surface.handle.current.keyboard_interactive != .none;
        }
        return false;
    }

    pub fn exclusiveTarget(shell: *const Shell, focused: ?*wlr.Surface) ?*wlr.Surface {
        for ([_]zwlr.LayerShellV1.Layer{ .overlay, .top }) |layer| {
            var candidate: ?*wlr.Surface = null;
            for (shell.surfaces.items) |surface| {
                const handle = surface.handle;
                if (!visible(surface) or handle.current.layer != layer) continue;
                if (handle.current.keyboard_interactive != .exclusive) continue;
                if (handle.surface == focused) return focused;
                candidate = handle.surface;
            }
            if (candidate != null) return candidate;
        }
        return null;
    }

    // The scene tree that hosts a layer surface's popups.
    pub fn treeForSurface(shell: *Shell, surface: *wlr.Surface) ?*scene.Tree {
        for (shell.surfaces.items) |item| {
            if (item.handle.surface == surface) return @ptrCast(item.scene.tree);
        }
        return null;
    }

    // Constraint box for a popup rooted at `surface`, in the layer surface's own
    // coordinate space. False when `surface` is not one of ours.
    pub fn popupConstraintBox(shell: *Shell, surface: *wlr.Surface, out: *wlr.Box) bool {
        for (shell.surfaces.items) |item| {
            if (item.handle.surface != surface) continue;
            const output = item.handle.output orelse return false;
            var full: wlr.Box = undefined;
            shell.server.layout.getBox(output, &full);
            if (full.width <= 0 or full.height <= 0) return false;
            var lx: c_int = 0;
            var ly: c_int = 0;
            _ = item.scene.tree.node.coords(&lx, &ly);
            out.* = .{
                .x = full.x - lx,
                .y = full.y - ly,
                .width = full.width,
                .height = full.height,
            };
            return true;
        }
        return false;
    }

    pub fn removeOutput(shell: *Shell, output: *wlr.Output) void {
        while (true) {
            var victim: ?*Surface = null;
            for (shell.surfaces.items) |surface| {
                const target = surface.handle.output orelse continue;
                if (target != output) continue;
                victim = surface;
                break;
            }
            const surface = victim orelse return;
            wlr.LayerSurfaceV1.destroy(surface.handle);
        }
    }

    fn onNewSurface(shell: *Shell, layer: *wlr.LayerSurfaceV1) void {
        const server = shell.server;
        if (layer.output == null) {
            const id = server.policy.active_output orelse {
                wlr.LayerSurfaceV1.destroy(layer);
                return;
            };
            layer.output = server.outputs.objectOf(id) orelse {
                wlr.LayerSurfaceV1.destroy(layer);
                return;
            };
        }
        const surface = server.gpa.create(Surface) catch {
            layer.resource.postNoMemory();
            return;
        };
        const tree = treeForLayer(server, layer.current.layer);
        const scene_layer = wlr.SceneTree.createSceneLayerSurfaceV1(
            @ptrCast(tree),
            layer,
        ) catch {
            server.gpa.destroy(surface);
            layer.resource.postNoMemory();
            return;
        };
        surface.* = .{ .shell = shell, .handle = layer, .scene = scene_layer };
        shell.surfaces.append(server.gpa, surface) catch {
            scene.destroyTree(@ptrCast(scene_layer.tree));
            server.gpa.destroy(surface);
            layer.resource.postNoMemory();
            return;
        };
        layer.surface.events.map.add(&surface.map);
        layer.surface.events.unmap.add(&surface.unmap);
        layer.surface.events.commit.add(&surface.commit);
        layer.events.destroy.add(&surface.destroy);
    }

    // Configures every initialized surface in a fixed order so exclusive zones
    // resolve the same way on every commit.
    pub fn arrange(shell: *Shell) void {
        const server = shell.server;
        for (server.outputs.slots, 0..) |slot, index| {
            const output = slot.live orelse {
                shell.usable[index] = null;
                continue;
            };
            const enabled = output.object.enabled and server.layout.get(output.object) != null;
            for (shell.surfaces.items) |surface| {
                if (surface.handle.output == output.object) {
                    scene.enable(@ptrCast(surface.scene.tree), enabled and surface.mapped);
                    if (!enabled) surface.announced_output = null;
                }
            }
            if (!enabled) {
                shell.usable[index] = null;
                continue;
            }
            var full: wlr.Box = undefined;
            server.layout.getBox(output.object, &full);
            var scene_usable = full;
            var usable = Box.from(full);
            const order = [_]zwlr.LayerShellV1.Layer{ .background, .bottom, .top, .overlay };
            for ([_]bool{ true, false }) |exclusive_pass| {
                for (order) |layer| {
                    for (shell.surfaces.items) |surface| {
                        if (!surface.handle.initialized) continue;
                        const target = surface.handle.output orelse continue;
                        if (target != output.object) continue;
                        const state = &surface.handle.current;
                        if (state.layer != layer) continue;
                        if ((state.exclusive_zone > 0) != exclusive_pass) continue;
                        wlr.SceneLayerSurfaceV1.configure(surface.scene, &full, &scene_usable);
                        if (surface.mapped) announce(surface);
                        if (exclusive_pass and surface.mapped) {
                            usable = exclusive.shrink(
                                usable,
                                edgeOf(surface.handle),
                                state.exclusive_zone,
                                .{
                                    .top = state.margin.top,
                                    .right = state.margin.right,
                                    .bottom = state.margin.bottom,
                                    .left = state.margin.left,
                                },
                            );
                        }
                    }
                }
            }
            shell.usable[index] = usable;
        }
    }
};

const Surface = struct {
    shell: *Shell,
    handle: *wlr.LayerSurfaceV1,
    scene: *wlr.SceneLayerSurfaceV1,
    mapped: bool = false,
    announced_output: ?*wlr.Output = null,
    announced_scale: f64 = 0,
    map: wl.Listener(void) = ffi.bind(Surface, "map", onMap),
    unmap: wl.Listener(void) = ffi.bind(Surface, "unmap", onUnmap),
    commit: wl.Listener(*wlr.Surface) = ffi.bind(Surface, "commit", onCommit),
    destroy: wl.Listener(*wlr.LayerSurfaceV1) = ffi.bind(Surface, "destroy", onDestroy),
};

// The scene's own surface bookkeeping only fires once a buffer lands on an
// output. Send the enter and scale up front so a bar looks right on map.
fn announce(surface: *Surface) void {
    const output = surface.handle.output orelse return;
    const scale: f64 = if (output.scale > 0) output.scale else 1.0;
    if (surface.announced_output == output and surface.announced_scale == scale) return;
    wlr.Surface.sendEnter(surface.handle.surface, output);
    wlr.FractionalScaleManagerV1.notifyScale(surface.handle.surface, scale);
    surface.announced_output = output;
    surface.announced_scale = scale;
}

fn treeForLayer(server: *Server, layer: zwlr.LayerShellV1.Layer) *scene.Tree {
    return server.scene.layer(switch (layer) {
        .overlay => .layer_overlay,
        .top => .layer_top,
        .bottom => .layer_bottom,
        .background, _ => .layer_background,
    });
}

fn edgeOf(surface: *wlr.LayerSurfaceV1) exclusive.Edge {
    return switch (wlr_layer_surface_v1_get_exclusive_edge(surface)) {
        1 => .top,
        2 => .bottom,
        4 => .left,
        8 => .right,
        else => .none,
    };
}

fn onMap(surface: *Surface) void {
    surface.mapped = true;
    surface.shell.arrange();
    surface.shell.server.changed();
}

fn onUnmap(surface: *Surface) void {
    surface.mapped = false;
    surface.shell.arrange();
    surface.shell.server.changed();
}

fn onCommit(surface: *Surface, _: *wlr.Surface) void {
    const shell = surface.shell;
    const state = &surface.handle.current;
    if (state.committed.layer) {
        wlr.SceneNode.reparent(
            &surface.scene.tree.node,
            @ptrCast(treeForLayer(shell.server, state.layer)),
        );
    }
    if (surface.handle.initial_commit or @backingInt(state.committed) != 0) {
        shell.arrange();
        shell.server.changed();
    }
}

fn onDestroy(surface: *Surface, _: *wlr.LayerSurfaceV1) void {
    const shell = surface.shell;
    ffi.unlinkAll(surface);
    if (std.mem.findScalar(*Surface, shell.surfaces.items, surface)) |index| {
        _ = shell.surfaces.orderedRemove(index);
    }
    shell.server.focus.forgetLayer(surface.handle.surface);
    shell.server.gpa.destroy(surface);
    shell.arrange();
    shell.server.changed();
}
