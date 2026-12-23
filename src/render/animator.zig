const std = @import("std");
const Server = @import("../server.zig").Server;
const View = @import("../shell/view.zig").View;
const Output = @import("../output.zig").Output;
const fx = @import("../ffi/scene_fx.zig");
const wlr = @import("../ffi/wlroots.zig").wlr;
const wm = @import("../wm/workspace.zig");
const Box = @import("../wm/types.zig").Box;
const boxes = @import("boxes.zig");
const scene = @import("scene.zig");
const decor = @import("decor.zig");

pub const Animator = struct {
    closing: std.ArrayList(*scene.Closing) = .empty,
    last_tick_ns: i64 = 0,
    last_active: bool = false,

    pub fn deinit(self: *Animator, gpa: std.mem.Allocator) void {
        for (self.closing.items) |closing| closing.destroy(gpa);
        self.closing.deinit(gpa);
    }

    pub fn trackGeometry(
        server: *Server,
        view: *View,
        place: wm.Placement,
        lift: ?boxes.Position,
    ) void {
        if (place.mode == .fullscreen) {
            view.anim_prev_box = null;
            return;
        }
        var box = place.assigned_box;
        if (lift) |position| {
            box.x = position.x;
            box.y = position.y;
        }
        const dragged = if (server.input.cursor.tracker.active) |active|
            active.view.eql(view.ref) or (active.action == .resize and active.float_box == null)
        else
            false;
        if (dragged) {
            view.anim_geom_start = null;
            view.anim_slide_x = 0;
            view.anim_slide_y = 0;
            view.anim_slide_w = 0;
            view.anim_slide_h = 0;
            view.anim_prev_box = box;
            return;
        }
        if (view.anim_prev_box) |previous| {
            if (!std.meta.eql(previous, box) and previous.hasArea() and box.hasArea() and
                view.anim_geom_start == null and server.config.style.geometry_animation_ms > 0)
            {
                view.anim_geom_start = decor.monotonic();
                view.anim_from_x = @floatFromInt(previous.x - box.x);
                view.anim_from_y = @floatFromInt(previous.y - box.y);
                view.anim_from_w = @floatFromInt(previous.width - box.width);
                view.anim_from_h = @floatFromInt(previous.height - box.height);
                view.anim_slide_x = previous.x - box.x;
                view.anim_slide_y = previous.y - box.y;
                view.anim_slide_w = previous.width - box.width;
                view.anim_slide_h = previous.height - box.height;
            }
        }
        view.anim_prev_box = box;
    }

    pub fn startClose(self: *Animator, server: *Server, window: *const scene.Window, style: decor.Style) void {
        if (style.close_animation_ms <= 0) return;
        const closing = scene.captureWindow(
            window,
            server.scene.layer(.lifted_view),
            server.gpa,
            style,
        ) catch return;
        self.closing.append(server.gpa, closing) catch {
            closing.destroy(server.gpa);
            return;
        };
        server.outputs.wakeAll();
    }

    pub fn tick(self: *Animator, server: *Server, now: i64) bool {
        // Avoid double-stepping global timelines when two monitors hit onFrame back-to-back.
        if (self.last_active and self.last_tick_ns != 0 and now - self.last_tick_ns < 1_000_000) {
            return true;
        }
        self.last_tick_ns = now;
        const style = server.config.style;
        var active = false;
        var iterator = server.views.valueIterator();
        while (iterator.next()) |entry| {
            const view = entry.*;
            if (view.window == null) continue;
            var changed = false;
            if (view.anim_open_start) |start| {
                const p = decor.progress(start, style.animation_ms, now);
                const e = decor.ease(style.window_curve, p);
                view.anim_alpha = @floatCast(e);
                view.anim_scale = style.open_scale + @as(f32, @floatCast(e)) * (1 - style.open_scale);
                if (p >= 1) {
                    view.anim_open_start = null;
                    view.anim_alpha = 1;
                    view.anim_scale = 1;
                } else {
                    active = true;
                }
                changed = true;
            }
            if (view.anim_geom_start) |start| {
                const p = decor.progress(start, style.geometry_animation_ms, now);
                const e = decor.ease(style.geometry_curve, p);
                const left = 1.0 - e;
                view.anim_slide_x = @intFromFloat(@round(view.anim_from_x * left));
                view.anim_slide_y = @intFromFloat(@round(view.anim_from_y * left));
                view.anim_slide_w = @intFromFloat(@round(view.anim_from_w * left));
                view.anim_slide_h = @intFromFloat(@round(view.anim_from_h * left));
                if (p >= 1) {
                    view.anim_geom_start = null;
                    view.anim_slide_x = 0;
                    view.anim_slide_y = 0;
                    view.anim_slide_w = 0;
                    view.anim_slide_h = 0;
                } else {
                    active = true;
                }
                changed = true;
            }
            if (changed) server.projectView(view);
        }
        var index: usize = 0;
        while (index < self.closing.items.len) {
            const closing = self.closing.items[index];
            if (scene.animateClosing(closing, now, style)) {
                active = true;
                index += 1;
            } else {
                closing.destroy(server.gpa);
                _ = self.closing.swapRemove(index);
            }
        }
        for (server.outputs.slots) |slot| {
            const output = slot.live orelse continue;
            if (animateWorkspace(output, now)) active = true;
        }
        self.last_active = active;
        return active;
    }

    pub fn clearWorkspace(output: *Output) void {
        if (output.ws_snapshot) |snapshot| {
            fx.c.wlr_scene_node_destroy(&snapshot.node);
            output.ws_snapshot = null;
        }
        if (output.ws_next_snapshot) |snapshot| {
            fx.c.wlr_scene_node_destroy(&snapshot.node);
            output.ws_next_snapshot = null;
        }
        output.ws_pending_next = false;
    }

    fn captureOutputSnapshot(
        server: *Server,
        output: *Output,
        bounds: Box,
    ) ?*fx.c.struct_wlr_scene_buffer {
        const RawSwapchain = @FieldType(fx.c.struct_wlr_scene_output_state_options, "swapchain");
        var raw_swapchain: RawSwapchain = @ptrCast(@alignCast(output.ws_swapchain));
        if (!fx.c.wlr_output_configure_primary_swapchain(
            @ptrCast(output.object),
            null,
            &raw_swapchain,
        )) return null;
        output.ws_swapchain = @ptrCast(@alignCast(raw_swapchain));
        server.applyEffects(output.id);

        // Hide shell/overlay layers and software cursors while capturing so bars,
        // overview, popups, and cursors are not baked into the workspace snapshot.
        const excluded_layers = [_]scene.Layer{
            .pinned_floating,
            .layer_top,
            .xwayland_override_redirect,
            .lifted_view,
            .layer_overlay,
            .dnd_icons,
        };
        var prev_layer_enabled: [excluded_layers.len]bool = undefined;
        for (excluded_layers, 0..) |layer_id, i| {
            const node = &server.scene.layer(layer_id).node;
            prev_layer_enabled[i] = node.enabled;
            fx.c.wlr_scene_node_set_enabled(node, false);
        }
        defer {
            for (excluded_layers, 0..) |layer_id, i| {
                const node = &server.scene.layer(layer_id).node;
                fx.c.wlr_scene_node_set_enabled(node, prev_layer_enabled[i]);
            }
        }

        const SavedCursor = struct { cursor: *wlr.OutputCursor, visible: bool };
        var saved_cursors: [8]SavedCursor = undefined;
        var saved_cursor_count: usize = 0;
        var cursor_it = output.object.cursors.iterator(.forward);
        while (cursor_it.next()) |cursor| {
            if (saved_cursor_count < saved_cursors.len) {
                saved_cursors[saved_cursor_count] = .{ .cursor = cursor, .visible = cursor.visible };
                saved_cursor_count += 1;
            }
            cursor.visible = false;
        }
        defer {
            for (saved_cursors[0..saved_cursor_count]) |entry| {
                entry.cursor.visible = entry.visible;
            }
        }

        var state: fx.c.struct_wlr_output_state = undefined;
        fx.c.wlr_output_state_init(&state);
        defer fx.c.wlr_output_state_finish(&state);
        const options = fx.c.struct_wlr_scene_output_state_options{
            .timer = null,
            .color_transform = null,
            .swapchain = raw_swapchain,
        };
        fx.c.wlr_damage_ring_add_whole(&output.scene_output.damage_ring);
        if (!fx.c.wlr_scene_output_build_state(output.scene_output, &state, &options) or
            state.buffer == null) return null;
        const snapshot: *fx.c.struct_wlr_scene_buffer = @ptrCast(fx.c.wlr_scene_buffer_create(
            server.scene.layer(.workspace_transition),
            state.buffer,
        ) orelse return null);
        fx.c.wlr_scene_buffer_set_transform(snapshot, @intCast(@backingInt(output.object.transform)));
        fx.c.wlr_scene_buffer_set_dest_size(snapshot, bounds.width, bounds.height);
        fx.c.wlr_scene_node_set_position(&snapshot.node, bounds.x, bounds.y);
        return snapshot;
    }

    pub fn beginWorkspaceTransition(
        server: *Server,
        output: *Output,
        from: wm.WorkspaceId,
        to: wm.WorkspaceId,
    ) void {
        if (server.config.style.workspace_animation_ms <= 0) return;
        if (!output.object.enabled) return;
        var raw_bounds: wlr.Box = undefined;
        server.layout.getBox(output.object, &raw_bounds);
        const bounds = Box.from(raw_bounds);
        if (!bounds.hasArea()) return;
        const snapshot = captureOutputSnapshot(server, output, bounds) orelse return;
        clearWorkspace(output);
        output.ws_snapshot = snapshot;
        output.ws_start = decor.monotonic();
        output.ws_bounds = bounds;
        output.ws_dir = if (to > from) 1 else -1;
        output.ws_pending_next = server.config.style.workspace_style == .slide;
        fx.c.wlr_damage_ring_add_whole(&output.scene_output.damage_ring);
        output.object.scheduleFrame();
    }

    pub fn finishWorkspaceCapture(server: *Server, output: *Output) void {
        if (!output.ws_pending_next) return;
        output.ws_pending_next = false;
        const old = output.ws_snapshot orelse return;
        fx.c.wlr_scene_node_set_enabled(&old.node, false);
        const next = captureOutputSnapshot(server, output, output.ws_bounds);
        fx.c.wlr_scene_node_set_enabled(&old.node, true);
        if (next) |snapshot| {
            fx.c.wlr_scene_node_set_enabled(&snapshot.node, false);
            output.ws_next_snapshot = snapshot;
        }
        fx.c.wlr_damage_ring_add_whole(&output.scene_output.damage_ring);
        output.object.scheduleFrame();
    }

    fn animateWorkspace(output: *Output, now: i64) bool {
        const snapshot = output.ws_snapshot orelse return false;
        const style = output.server.config.style;
        const p = decor.progress(output.ws_start, style.workspace_animation_ms, now);
        if (p >= 1) {
            clearWorkspace(output);
            return false;
        }
        const e = decor.ease(style.workspace_curve, p);
        switch (style.workspace_style) {
            .fade => fx.c.wlr_scene_buffer_set_opacity(snapshot, @floatCast(1.0 - e)),
            .slide => {
                const bounds = output.ws_bounds;
                const dir: i32 = output.ws_dir;
                var dx_old: i32 = 0;
                var dy_old: i32 = 0;
                var dx_new: i32 = 0;
                var dy_new: i32 = 0;
                switch (style.workspace_direction) {
                    .horizontal => {
                        const shift: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(bounds.width)) * e));
                        dx_old = -dir * shift;
                        dx_new = dir * (bounds.width - shift);
                    },
                    .vertical => {
                        const shift: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(bounds.height)) * e));
                        dy_old = -dir * shift;
                        dy_new = dir * (bounds.height - shift);
                    },
                }
                placeSlideSnapshot(snapshot, bounds, dx_old, dy_old);
                if (output.ws_next_snapshot) |next| {
                    placeSlideSnapshot(next, bounds, dx_new, dy_new);
                }
            },
        }
        return true;
    }

    fn placeSlideSnapshot(
        node: *fx.c.struct_wlr_scene_buffer,
        bounds: Box,
        dx: i32,
        dy: i32,
    ) void {
        const clip_l = @max(0, dx);
        const clip_t = @max(0, dy);
        const clip_r = @min(bounds.width, dx + bounds.width);
        const clip_b = @min(bounds.height, dy + bounds.height);
        const vis_w = clip_r - clip_l;
        const vis_h = clip_b - clip_t;
        if (vis_w <= 0 or vis_h <= 0) {
            fx.c.wlr_scene_node_set_enabled(&node.node, false);
            return;
        }
        if (node.buffer == null) return;
        const buf = node.buffer[0];
        const src_l = clip_l - dx;
        const src_t = clip_t - dy;
        const rotated = (node.transform & 1) != 0;
        const phys_w: i32 = if (rotated) buf.height else buf.width;
        const phys_h: i32 = if (rotated) buf.width else buf.height;
        const out_w: f64 = @floatFromInt(bounds.width);
        const out_h: f64 = @floatFromInt(bounds.height);
        var src_box = fx.c.struct_wlr_fbox{
            .x = @as(f64, @floatFromInt(src_l)) / out_w * @as(f64, @floatFromInt(phys_w)),
            .y = @as(f64, @floatFromInt(src_t)) / out_h * @as(f64, @floatFromInt(phys_h)),
            .width = @as(f64, @floatFromInt(vis_w)) / out_w * @as(f64, @floatFromInt(phys_w)),
            .height = @as(f64, @floatFromInt(vis_h)) / out_h * @as(f64, @floatFromInt(phys_h)),
        };
        if (node.transform != fx.c.WL_OUTPUT_TRANSFORM_NORMAL) {
            const inv: fx.c.enum_wl_output_transform = switch (node.transform) {
                fx.c.WL_OUTPUT_TRANSFORM_90 => fx.c.WL_OUTPUT_TRANSFORM_270,
                fx.c.WL_OUTPUT_TRANSFORM_270 => fx.c.WL_OUTPUT_TRANSFORM_90,
                else => node.transform,
            };
            fx.c.wlr_fbox_transform(&src_box, &src_box, inv, phys_w, phys_h);
        }
        fx.c.wlr_scene_node_set_enabled(&node.node, true);
        fx.c.wlr_scene_node_set_position(&node.node, bounds.x + clip_l, bounds.y + clip_t);
        fx.c.wlr_scene_buffer_set_dest_size(node, vis_w, vis_h);
        fx.c.wlr_scene_buffer_set_source_box(node, &src_box);
    }
};

pub fn scaleBox(box: Box, scale: f32) Box {
    const s: f64 = @floatCast(scale);
    const pos: @Vector(2, f64) = .{ @floatFromInt(box.x), @floatFromInt(box.y) };
    const size: @Vector(2, f64) = .{ @floatFromInt(box.width), @floatFromInt(box.height) };
    const half: @Vector(2, f64) = @splat(0.5);
    const scale_v: @Vector(2, f64) = @splat(s);
    const center = pos + size * half;
    const next_pos: @Vector(2, i32) = @intFromFloat(@round(center + (pos - center) * scale_v));
    const next_size: @Vector(2, i32) = @intFromFloat(@round(size * scale_v));
    return .{
        .x = next_pos[0],
        .y = next_pos[1],
        .width = @max(1, next_size[0]),
        .height = @max(1, next_size[1]),
    };
}
