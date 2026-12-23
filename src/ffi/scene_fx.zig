const std = @import("std");
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;

pub const c = @import("scene_fx");

pub fn createRenderer(fd: std.Io.File.Handle) !*wlr.Renderer {
    const renderer = c.fx_renderer_create_with_drm_fd(fd);
    return @ptrCast(renderer orelse return error.FXRendererCreateFailed);
}

pub fn createForBackend(backend: *wlr.Backend) !*wlr.Renderer {
    const renderer = c.fx_renderer_create(@ptrCast(backend));
    return @ptrCast(renderer orelse return error.FXRendererCreateFailed);
}

pub fn createOutput(scene: *c.struct_wlr_scene, output: *wlr.Output) !*c.struct_wlr_scene_output {
    return c.wlr_scene_output_create(scene, @ptrCast(output)) orelse error.SceneOutputCreateFailed;
}

pub fn surfaceTree(
    parent: *c.struct_wlr_scene_tree,
    surface: *wlr.Surface,
) !*c.struct_wlr_scene_tree {
    return c.wlr_scene_subsurface_tree_create(parent, @ptrCast(surface)) orelse error.OutOfMemory;
}

pub fn popupTree(
    parent: *c.struct_wlr_scene_tree,
    surface: *wlr.Surface,
) !*c.struct_wlr_scene_tree {
    const xdg = c.wlr_xdg_surface_try_from_wlr_surface(@ptrCast(surface));
    return c.wlr_scene_xdg_surface_create(parent, xdg) orelse error.OutOfMemory;
}

pub fn addSignal(signal: *c.struct_wl_signal, hook: anytype) void {
    comptime std.debug.assert(@offsetOf(@typeInfo(@TypeOf(hook)).pointer.child, "link") == 0);
    c.wl_list_insert(signal.listener_list.prev, @ptrCast(&hook.link));
}

pub fn forEachBuffer(
    node: *c.struct_wlr_scene_node,
    ctx: anytype,
    comptime cb: fn (*c.struct_wlr_scene_buffer, c_int, c_int, @TypeOf(ctx)) void,
) void {
    const Ctx = @TypeOf(ctx);
    comptime std.debug.assert(@typeInfo(Ctx) == .pointer);
    const Wrap = struct {
        fn call(
            buffer: [*c]c.struct_wlr_scene_buffer,
            sx: c_int,
            sy: c_int,
            raw: ?*anyopaque,
        ) callconv(.c) void {
            cb(@ptrCast(buffer), sx, sy, @ptrCast(@alignCast(raw.?)));
        }
    };
    const raw_ptr: *const anyopaque = @ptrCast(ctx);
    c.wlr_scene_node_for_each_buffer(node, Wrap.call, @constCast(raw_ptr));
}

pub fn hitSurface(node: *c.struct_wlr_scene_node) ?*wlr.Surface {
    if (node.type != c.WLR_SCENE_NODE_BUFFER) return null;
    const buffer = c.wlr_scene_buffer_from_node(node);
    const surface = c.wlr_scene_surface_try_from_buffer(buffer) orelse return null;
    return @ptrCast(surface.*.surface);
}

// A standalone scene holding one surface, captured offscreen by wlroots.
pub fn captureScene() !*c.struct_wlr_scene {
    return c.wlr_scene_create() orelse error.OutOfMemory;
}

pub fn sceneRoot(scene: *c.struct_wlr_scene) *c.struct_wlr_scene_tree {
    return &scene.tree;
}

pub fn nodeOf(tree: *c.struct_wlr_scene_tree) *wlr.SceneNode {
    return @ptrCast(&tree.node);
}

pub fn destroyCaptureScene(scene: *c.struct_wlr_scene) void {
    c.wlr_scene_node_destroy(&scene.tree.node);
}

pub fn renderFrame(
    output: *c.struct_wlr_scene_output,
    now: *const std.c.timespec,
    gamma: ?*wlr.GammaControlV1,
) bool {
    comptime {
        std.debug.assert(@sizeOf(std.c.timespec) == @sizeOf(c.struct_timespec));
        std.debug.assert(@alignOf(std.c.timespec) == @alignOf(c.struct_timespec));
    }
    if (gamma) |control| {
        // A client LUT must ride the same commit as the frame; build the state
        // here so it can be applied before the buffer is committed.
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        if (!c.wlr_scene_output_build_state(output, &state, null)) return false;
        _ = wlr.GammaControlV1.apply(control, @ptrCast(&state));
        if (!c.wlr_output_commit_state(output.output, &state)) return false;
    } else if (!c.wlr_scene_output_commit(output, null)) {
        return false;
    }
    var time = now.*;
    c.wlr_scene_output_send_frame_done(output, @ptrCast(&time));
    return true;
}

comptime {
    std.debug.assert(@offsetOf(wlr.Output, "events") == @offsetOf(c.struct_wlr_output, "events"));
    std.debug.assert(@sizeOf(wlr.Output.State) == @sizeOf(c.struct_wlr_output_state));
}
