const std = @import("std");
const fx = @import("../ffi/scene_fx.zig");
const wlr = @import("../ffi/wlroots.zig").wlr;
const policy = @import("../wm/workspace.zig");
const types = @import("../wm/types.zig");
const Box = types.Box;
const ViewRef = types.ViewRef;
const boxes = @import("boxes.zig");
const decor = @import("decor.zig");
const c = fx.c;

pub const Tree = c.struct_wlr_scene_tree;
pub const SceneOutput = c.struct_wlr_scene_output;

pub const Layer = enum {
    backdrop,
    layer_background,
    layer_bottom,
    tiled,
    floating,
    workspace_transition,
    pinned_floating,
    layer_top,
    fullscreen,
    xwayland_override_redirect,
    lifted_view,
    layer_overlay,
    dnd_icons,
};

const OutputTrees = struct {
    backdrop: *c.struct_wlr_scene_rect,
    tiled: *Tree,
    floating: *Tree,
    pinned: *Tree,
    fullscreen: *Tree,
    workspaces: [policy.workspaces_max]struct { tiled: *Tree, floating: *Tree },
};

pub const Hit = struct { surface: *wlr.Surface, sx: f64, sy: f64, view: ViewRef };

pub const Scene = struct {
    root: *c.struct_wlr_scene,
    layers: std.enums.EnumArray(Layer, *Tree),
    outputs: [policy.outputs_max]?OutputTrees = @splat(null),

    pub fn init(scene: *Scene) !void {
        const root = c.wlr_scene_create() orelse return error.OutOfMemory;
        errdefer destroyTree(&root.*.tree);
        scene.* = .{ .root = root, .layers = .initUndefined() };
        for (&scene.layers.values) |*slot| slot.* = try createTree(&root.*.tree);
    }

    pub fn deinit(scene: *Scene) void {
        destroyTree(&scene.root.tree);
    }

    pub fn layer(scene: *const Scene, order: Layer) *Tree {
        return scene.layers.get(order);
    }

    pub fn addOutput(scene: *Scene, id: policy.OutputId, output: *wlr.Output) !*SceneOutput {
        const visual = try fx.createOutput(scene.root, output);
        errdefer c.wlr_scene_output_destroy(visual);
        if (scene.outputs[id] == null) {
            const tiled = try createTree(scene.layer(.tiled));
            errdefer destroyTree(tiled);
            const floating = try createTree(scene.layer(.floating));
            errdefer destroyTree(floating);
            const pinned = try createTree(scene.layer(.pinned_floating));
            errdefer destroyTree(pinned);
            const fullscreen = try createTree(scene.layer(.fullscreen));
            errdefer destroyTree(fullscreen);
            const backdrop = c.wlr_scene_rect_create(
                scene.layer(.backdrop),
                0,
                0,
                &[_]f32{ 0.08, 0.09, 0.11, 1 },
            ) orelse return error.OutOfMemory;
            errdefer c.wlr_scene_node_destroy(&backdrop.*.node);
            var branches: OutputTrees = .{
                .backdrop = backdrop,
                .tiled = tiled,
                .floating = floating,
                .pinned = pinned,
                .fullscreen = fullscreen,
                .workspaces = undefined,
            };
            for (&branches.workspaces) |*workspace| {
                workspace.* = .{
                    .tiled = try createTree(tiled),
                    .floating = try createTree(floating),
                };
            }
            scene.outputs[id] = branches;
        }
        return visual;
    }

    pub fn projectOutput(scene: *Scene, id: policy.OutputId, active: ?policy.WorkspaceId) void {
        if (scene.outputs[id]) |*output| {
            for (&output.workspaces, 0..) |*workspace, index| {
                const visible = if (active) |selected| selected == index else false;
                enable(workspace.tiled, visible);
                enable(workspace.floating, visible);
            }
            enable(output.pinned, active != null);
            enable(output.fullscreen, active != null);
        }
    }

    pub fn positionOutput(
        scene: *Scene,
        id: policy.OutputId,
        output: *SceneOutput,
        area: Box,
    ) void {
        const backdrop = scene.outputs[id].?.backdrop;
        c.wlr_scene_output_set_position(output, area.x, area.y);
        c.wlr_scene_node_set_position(&backdrop.node, area.x, area.y);
        c.wlr_scene_rect_set_size(backdrop, area.width, area.height);
        c.wlr_scene_node_set_enabled(&backdrop.node, true);
    }

    pub fn hideOutput(scene: *Scene, id: policy.OutputId) void {
        c.wlr_scene_node_set_enabled(&scene.outputs[id].?.backdrop.node, false);
        scene.projectOutput(id, null);
    }

    pub fn removeOutput(scene: *Scene, id: policy.OutputId, output: *SceneOutput) void {
        scene.hideOutput(id);
        c.wlr_scene_output_destroy(output);
    }

    pub fn viewTree(scene: *const Scene, place: policy.Placement) ?*Tree {
        const id = place.output orelse return null;
        const output = scene.outputs[id] orelse return null;
        return switch (place.mode) {
            .tiled => output.workspaces[place.workspace].tiled,
            .floating => if (place.pinned)
                output.pinned
            else
                output.workspaces[place.workspace].floating,
            .fullscreen => output.fullscreen,
        };
    }

    pub const SurfaceHit = struct {
        surface: *wlr.Surface,
        sx: f64,
        sy: f64,
        node: *c.struct_wlr_scene_node,
        view: ?ViewRef,
    };

    // Any surface at the point, including layer surfaces that carry no view.
    pub fn surfaceAt(scene: *const Scene, x: f64, y: f64) ?SurfaceHit {
        var sx: f64 = undefined;
        var sy: f64 = undefined;
        const node: *c.struct_wlr_scene_node = c.wlr_scene_node_at(
            &scene.root.tree.node,
            x,
            y,
            &sx,
            &sy,
        ) orelse return null;
        const surface = fx.hitSurface(node) orelse return null;
        var view: ?ViewRef = null;
        var parent = node.parent;
        // Popup and subsurface trees can nest beyond the WM's depth limit.
        for (0..256) |_| {
            const tree = parent orelse break;
            if (tree.*.node.data) |data| {
                const reference: *const ViewRef = @ptrCast(@alignCast(data));
                view = reference.*;
                break;
            }
            parent = tree.*.node.parent;
        }
        return .{ .surface = surface, .sx = sx, .sy = sy, .node = node, .view = view };
    }

    pub fn hit(scene: *const Scene, x: f64, y: f64) ?Hit {
        const found = scene.surfaceAt(x, y) orelse return null;
        return .{
            .surface = found.surface,
            .sx = found.sx,
            .sy = found.sy,
            .view = found.view orelse return null,
        };
    }
};

pub const Look = struct {
    mode: boxes.Mode,
    focused: bool = false,
    alpha: f32 = 1,
    scale: f32 = 1,
};

pub const Window = struct {
    root: *Tree,
    content: *Tree,
    popups: *Tree,
    shadow: *c.struct_wlr_scene_shadow,
    border: *c.struct_wlr_scene_rect,
    visual_box: Box = .{},

    pub fn init(parent: *Tree, surface: *wlr.Surface, ref: *ViewRef, style: decor.Style) !Window {
        const root = try createTree(parent);
        errdefer destroyTree(root);
        enable(root, false);
        root.node.data = ref;
        const shadow: *c.struct_wlr_scene_shadow = @ptrCast(c.wlr_scene_shadow_create(
            root,
            0,
            0,
            style.rounding,
            @floatFromInt(style.shadow_blur),
            &decor.color(style.shadow_color),
        ) orelse return error.OutOfMemory);
        const border: *c.struct_wlr_scene_rect = @ptrCast(c.wlr_scene_rect_create(
            root,
            0,
            0,
            &decor.color(style.border_inactive),
        ) orelse return error.OutOfMemory);
        const content = try fx.surfaceTree(root, surface);
        const popups = try createTree(root);
        return .{
            .root = root,
            .content = content,
            .popups = popups,
            .shadow = shadow,
            .border = border,
        };
    }

    pub fn deinit(window: Window) void {
        window.root.node.data = null;
        destroyTree(window.root);
    }

    pub fn project(
        window: *Window,
        parent: *Tree,
        pose: boxes.Pose,
        look: Look,
        style: decor.Style,
    ) void {
        if (window.root.node.parent != parent) c.wlr_scene_node_reparent(&window.root.node, parent);
        const visual = pose.visual_box;
        var clip = pose.content_clip;
        window.visual_box = visual;
        c.wlr_scene_node_set_position(&window.root.node, visual.x, visual.y);
        const decorated = look.mode != .fullscreen and look.mode != .override_redirect;
        const base_bw: i32 = if (decorated) style.border_width else 0;
        const bw: i32 = if (base_bw > 0 and look.scale < 1)
            @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(base_bw)) * @as(f64, look.scale)))))
        else
            base_bw;
        const width = visual.width;
        const height = visual.height;
        const inner_width = @max(1, width - 2 * bw);
        const inner_height = @max(1, height - 2 * bw);
        // The client sits inside the border. The outer box never moves; only the
        // content clip tightens to the ring's hole.
        if (clip.hasArea()) {
            clip.width = @min(clip.width, inner_width);
            clip.height = @min(clip.height, inner_height);
        }
        const visible = visual.hasArea() and clip.hasArea();
        enable(window.root, visible);
        if (!visible) return;
        c.wlr_scene_node_set_position(&window.content.node, bw - clip.x, bw - clip.y);
        const rect = clip.to(c.struct_wlr_box);
        c.wlr_scene_subsurface_tree_set_clip(&window.content.node, &rect);

        const hole = decor.clippedRegion(
            .{
                .x = bw,
                .y = bw,
                .width = @max(0, width - 2 * bw),
                .height = @max(0, height - 2 * bw),
            },
            decor.cornersAll(@max(0, style.rounding - bw)),
        );

        const show_border = bw > 0;
        c.wlr_scene_node_set_enabled(&window.border.node, show_border);
        if (show_border) {
            c.wlr_scene_node_set_position(&window.border.node, 0, 0);
            c.wlr_scene_rect_set_size(window.border, width, height);
            c.wlr_scene_rect_set_corner_radii(window.border, decor.cornersAll(style.rounding));
            c.wlr_scene_rect_set_clipped_region(window.border, hole);
            const rgba = if (look.focused) style.border_active else style.border_inactive;
            c.wlr_scene_rect_set_color(window.border, &decor.fade(decor.color(rgba), look.alpha));
        }

        const glow = style.shadow and look.mode == .floating and look.focused;
        c.wlr_scene_node_set_enabled(&window.shadow.node, glow);
        if (glow) {
            var shadow_color = decor.color(style.border_active);
            shadow_color[3] = @as(f32, @floatFromInt(style.shadow_color & 0xff)) / 255.0;
            c.wlr_scene_shadow_set_color(window.shadow, &decor.fade(shadow_color, look.alpha));
            c.wlr_scene_shadow_set_blur_sigma(window.shadow, @floatFromInt(style.shadow_blur));
            c.wlr_scene_shadow_set_size(window.shadow, width, height);
            c.wlr_scene_shadow_set_corner_radius(window.shadow, style.rounding);
            c.wlr_scene_shadow_set_clipped_region(window.shadow, hole);
        }
    }

    pub fn hide(window: *Window) void {
        enable(window.root, false);
    }
};

pub const Closing = struct {
    pub const Buffer = struct {
        node: *c.struct_wlr_scene_buffer,
        box: Box,
        opacity: f32,
    };
    pub const Rect = struct {
        node: *c.struct_wlr_scene_rect,
        box: Box,
        color: [4]f32,
        corners: c.struct_fx_corner_radii,
        clip: c.struct_clipped_region,
    };
    pub const Shadow = struct {
        node: *c.struct_wlr_scene_shadow,
        box: Box,
        radius: i32,
        color: [4]f32,
        clip: c.struct_clipped_region,
    };

    tree: *Tree,
    start: i64,
    duration_ms: i32,
    tx: i32,
    ty: i32,
    cw: i32,
    ch: i32,
    buffers: std.ArrayList(Buffer) = .empty,
    rects: std.ArrayList(Rect) = .empty,
    shadow: ?Shadow = null,

    pub fn destroy(closing: *Closing, gpa: std.mem.Allocator) void {
        destroyTree(closing.tree);
        closing.buffers.deinit(gpa);
        closing.rects.deinit(gpa);
        gpa.destroy(closing);
    }
};

const Capture = struct {
    gpa: std.mem.Allocator,
    closing: *Closing,
    tx: i32,
    ty: i32,
    failed: bool = false,
};

// Clone a window's scene nodes into a free-standing tree so it survives the client.
// Scene buffers keep their own reference to the displayed buffer.
pub fn captureWindow(
    window: *const Window,
    parent: *Tree,
    gpa: std.mem.Allocator,
    style: decor.Style,
) !*Closing {
    if (!window.root.node.enabled or window.root.node.parent == null) return error.NotVisible;
    const tree = try createTree(parent);
    errdefer destroyTree(tree);
    const closing = try gpa.create(Closing);
    errdefer gpa.destroy(closing);
    const tx = window.root.node.x;
    const ty = window.root.node.y;
    closing.* = .{
        .tree = tree,
        .start = decor.monotonic(),
        .duration_ms = style.close_animation_ms,
        .tx = tx,
        .ty = ty,
        .cw = @max(1, window.visual_box.width),
        .ch = @max(1, window.visual_box.height),
    };
    errdefer {
        closing.buffers.deinit(gpa);
        closing.rects.deinit(gpa);
    }
    c.wlr_scene_node_set_position(&tree.node, tx, ty);

    if (window.shadow.node.enabled) {
        const shadow: *c.struct_wlr_scene_shadow = @ptrCast(c.wlr_scene_shadow_create(
            tree,
            window.shadow.width,
            window.shadow.height,
            window.shadow.corner_radius,
            window.shadow.blur_sigma,
            &window.shadow.color,
        ) orelse return error.OutOfMemory);
        c.wlr_scene_node_set_position(&shadow.node, window.shadow.node.x, window.shadow.node.y);
        c.wlr_scene_shadow_set_clipped_region(shadow, window.shadow.clipped_region);
        closing.shadow = .{
            .node = shadow,
            .box = .{
                .x = window.shadow.node.x,
                .y = window.shadow.node.y,
                .width = window.shadow.width,
                .height = window.shadow.height,
            },
            .radius = window.shadow.corner_radius,
            .color = window.shadow.color,
            .clip = window.shadow.clipped_region,
        };
    }

    if (window.border.node.enabled) {
        const source = window.border;
        const rect: *c.struct_wlr_scene_rect = @ptrCast(c.wlr_scene_rect_create(
            tree,
            source.width,
            source.height,
            &source.color,
        ) orelse return error.OutOfMemory);
        c.wlr_scene_node_set_position(&rect.node, source.node.x, source.node.y);
        c.wlr_scene_rect_set_corner_radii(rect, source.corners);
        c.wlr_scene_rect_set_clipped_region(rect, source.clipped_region);
        try closing.rects.append(gpa, .{
            .node = rect,
            .box = .{
                .x = source.node.x,
                .y = source.node.y,
                .width = source.width,
                .height = source.height,
            },
            .color = source.color,
            .corners = source.corners,
            .clip = source.clipped_region,
        });
    }

    var capture = Capture{ .gpa = gpa, .closing = closing, .tx = tx, .ty = ty };
    fx.forEachBuffer(&window.root.node, &capture, captureBuffer);
    if (capture.failed) return error.OutOfMemory;
    return closing;
}

fn captureBuffer(
    buffer: *c.struct_wlr_scene_buffer,
    sx: c_int,
    sy: c_int,
    capture: *Capture,
) void {
    if (buffer.buffer == null) return;
    const copy: *c.struct_wlr_scene_buffer = @ptrCast(c.wlr_scene_buffer_create(
        capture.closing.tree,
        buffer.buffer,
    ) orelse {
        capture.failed = true;
        return;
    });
    const x = sx - capture.tx;
    const y = sy - capture.ty;
    const width = if (buffer.dst_width > 0) buffer.dst_width else buffer.buffer.*.width;
    const height = if (buffer.dst_height > 0) buffer.dst_height else buffer.buffer.*.height;
    c.wlr_scene_node_set_position(&copy.node, x, y);
    if (buffer.dst_width > 0 and buffer.dst_height > 0)
        c.wlr_scene_buffer_set_dest_size(copy, buffer.dst_width, buffer.dst_height);
    c.wlr_scene_buffer_set_transform(copy, buffer.transform);
    c.wlr_scene_buffer_set_corner_radii(copy, buffer.corners);
    c.wlr_scene_buffer_set_opacity(copy, buffer.opacity);
    c.wlr_scene_buffer_set_filter_mode(copy, buffer.filter_mode);
    if (buffer.src_box.width > 0 and buffer.src_box.height > 0)
        c.wlr_scene_buffer_set_source_box(copy, &buffer.src_box);
    capture.closing.buffers.append(capture.gpa, .{
        .node = copy,
        .box = .{ .x = x, .y = y, .width = @max(1, width), .height = @max(1, height) },
        .opacity = buffer.opacity,
    }) catch {
        capture.failed = true;
    };
}

pub fn animateClosing(closing: *Closing, now: i64, style: decor.Style) bool {
    const p = decor.progress(closing.start, closing.duration_ms, now);
    if (p >= 1) return false;
    const e = decor.ease(style.window_curve, p);
    const alpha: f32 = @floatCast(1.0 - e);
    const scale = @as(f64, style.close_scale) + (1.0 - e) * (1.0 - @as(f64, style.close_scale));
    c.wlr_scene_node_set_position(
        &closing.tree.node,
        closing.tx + @as(i32, @intFromFloat(@round((1.0 - scale) * @as(f64, @floatFromInt(closing.cw)) / 2.0))),
        closing.ty + @as(i32, @intFromFloat(@round((1.0 - scale) * @as(f64, @floatFromInt(closing.ch)) / 2.0))),
    );
    for (closing.buffers.items) |item| {
        const b = item.box.scaled(scale, 1);
        c.wlr_scene_node_set_position(&item.node.node, b.x, b.y);
        c.wlr_scene_buffer_set_dest_size(item.node, b.width, b.height);
        c.wlr_scene_buffer_set_opacity(item.node, item.opacity * alpha);
    }
    for (closing.rects.items) |item| {
        const b = item.box.scaled(scale, 1);
        c.wlr_scene_node_set_position(&item.node.node, b.x, b.y);
        c.wlr_scene_rect_set_size(item.node, b.width, b.height);
        c.wlr_scene_rect_set_corner_radii(item.node, decor.scaledCorners(item.corners, scale));
        c.wlr_scene_rect_set_clipped_region(item.node, decor.scaledClip(item.clip, scale));
        c.wlr_scene_rect_set_color(item.node, &decor.fade(item.color, alpha));
    }
    if (closing.shadow) |item| {
        const b = item.box.scaled(scale, 1);
        c.wlr_scene_node_set_position(&item.node.node, b.x, b.y);
        c.wlr_scene_shadow_set_size(item.node, b.width, b.height);
        c.wlr_scene_shadow_set_corner_radius(
            item.node,
            @intFromFloat(@round(@as(f64, @floatFromInt(item.radius)) * scale)),
        );
        c.wlr_scene_shadow_set_clipped_region(item.node, decor.scaledClip(item.clip, scale));
        c.wlr_scene_shadow_set_color(item.node, &decor.fade(item.color, alpha));
    }
    return true;
}

pub fn enable(tree: *Tree, enabled: bool) void {
    c.wlr_scene_node_set_enabled(&tree.node, enabled);
}

pub fn createTree(parent: *Tree) !*Tree {
    return c.wlr_scene_tree_create(parent) orelse error.OutOfMemory;
}

pub fn destroyTree(tree: *Tree) void {
    c.wlr_scene_node_destroy(&tree.node);
}
