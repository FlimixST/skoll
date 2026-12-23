const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;
const lifetime = @import("../lifetime.zig");
const scene = @import("../render/scene.zig");
const decor = @import("../render/decor.zig");
const fx = @import("../ffi/scene_fx.zig");
const types = @import("../wm/types.zig");
const rules = @import("../wm/rules.zig");
const Box = types.Box;
const ViewRef = types.ViewRef;
const Xdg = @import("xdg.zig").Toplevel;
const X11 = @import("xwayland.zig").Toplevel;
const foreign_toplevel = @import("../protocols/foreign_toplevel.zig");

const float_types = [_]fx.c.enum_wlr_xwayland_net_wm_window_type{
    fx.c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_DIALOG,
    fx.c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_UTILITY,
    fx.c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_SPLASH,
    fx.c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_TOOLBAR,
    fx.c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_MENU,
    fx.c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_DROPDOWN_MENU,
    fx.c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_POPUP_MENU,
    fx.c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_TOOLTIP,
    fx.c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_NOTIFICATION,
};

// XCB_ICCCM_SIZE_HINT_P_MIN_SIZE / _P_MAX_SIZE; the binding's xcb stub does not
// export them.
const size_hint_p_min_size: u32 = 1 << 4;
const size_hint_p_max_size: u32 = 1 << 5;

pub const View = struct {
    server: *Server,
    ref: ViewRef,
    role: union(enum) { xdg: Xdg, x11: X11 },
    surface: ?*wlr.Surface = null,
    window: ?scene.Window = null,
    committed_box: Box = .{},
    configured_box: ?Box = null,
    float_box: Box = .{},
    mode: ?types.Mode = null,
    // An X11 fullscreen request that arrived before the window was mapped.
    pending_fullscreen: bool = false,
    // A user-initiated exit suppresses the client's immediate re-request:
    // Wine/Proton games re-assert fullscreen on the resize that follows.
    fullscreen_denied_until: i64 = 0,
    unmanaged: bool = false,
    urgent: bool = false,
    acked: bool = false,
    foreign: ?*foreign_toplevel.Handle = null,
    ext_foreign: ?*wlr.ExtForeignToplevelHandleV1 = null,
    capture_scene: ?*fx.c.struct_wlr_scene = null,
    capture_tree: ?*fx.c.struct_wlr_scene_tree = null,
    capture_source: ?*wlr.ExtImageCaptureSourceV1 = null,
    capture_frame_until: i64 = 0,
    // Absolute-timeline window animations: start timestamps plus the eased values
    // they currently resolve to.
    anim_open_start: ?i64 = null,
    anim_alpha: f32 = 1,
    alpha_dirty: bool = false,
    anim_scale: f32 = 1,
    anim_geom_start: ?i64 = null,
    anim_from_x: f64 = 0,
    anim_from_y: f64 = 0,
    anim_from_w: f64 = 0,
    anim_from_h: f64 = 0,
    anim_slide_x: i32 = 0,
    anim_slide_y: i32 = 0,
    anim_slide_w: i32 = 0,
    anim_slide_h: i32 = 0,
    anim_prev_box: ?Box = null,
    pending_map: bool = false,
    scale_bufs: std.DoublyLinkedList = .{},
    tag: ?[:0]u8 = null,
    icon: ?[]u8 = null,
    map: wl.Listener(void) = ffi.bind(View, "map", onMap),
    unmap: wl.Listener(void) = ffi.bind(View, "unmap", onUnmap),
    commit: wl.Listener(*wlr.Surface) = ffi.bind(View, "commit", onCommit),
    retired: lifetime.Item = .init(View, "retired"),

    pub fn fromSurface(surface: *wlr.Surface) ?*View {
        const root = surface.getRootSurface();
        const data = root.data orelse return null;
        return @ptrCast(@alignCast(data));
    }

    pub fn attach(view: *View, surface: *wlr.Surface) void {
        std.debug.assert(view.surface == null);
        view.surface = surface;
        surface.data = view;
        surface.events.map.add(&view.map);
        if (surface.mapped) view.onMap();
    }

    pub fn detach(view: *View) void {
        const surface = view.surface orelse return;
        if (view.window != null) view.invalidate();
        ffi.unlink(&view.map);
        surface.data = null;
        view.surface = null;
        view.server.changed();
    }

    pub fn invalidate(view: *View) void {
        const old = view.ref;
        view.server.protocols.foreign.destroyView(view);
        view.pending_map = false;
        view.ref.generation += 1;
        view.server.forgetView(old);
        ffi.unlink(&view.unmap);
        ffi.unlink(&view.commit);
        view.dropCapture();
        if (view.window) |*window| {
            if (!view.unmanaged) view.server.animator.startClose(view.server, window, view.server.config.style);
            window.deinit();
        }
        view.window = null;
        std.debug.assert(view.scale_bufs.first == null);
        view.committed_box = .{};
        view.configured_box = null;
        view.mode = null;
        view.pending_fullscreen = false;
        view.fullscreen_denied_until = 0;
        view.acked = false;
        view.anim_open_start = null;
        view.anim_geom_start = null;
        view.anim_alpha = 1;
        view.alpha_dirty = false;
        view.anim_scale = 1;
        view.anim_slide_x = 0;
        view.anim_slide_y = 0;
        view.anim_slide_w = 0;
        view.anim_slide_h = 0;
        view.anim_prev_box = null;
        view.capture_frame_until = 0;
        view.server.changed();
    }

    pub fn retire(view: *View) void {
        const registered = view.server.views.remove(view.ref.id);
        std.debug.assert(registered);
        std.debug.assert(view.scale_bufs.first == null);
        if (view.tag) |tag| view.server.gpa.free(tag);
        if (view.icon) |icon| view.server.gpa.free(icon);
        view.tag = null;
        view.icon = null;
        view.server.retired.retire(&view.retired);
    }

    pub fn measure(view: *View) void {
        const surface = view.surface orelse return;
        if (view.window == null or !surface.mapped) return;
        const geometry: Box = switch (view.role) {
            .xdg => |xdg| xdg.geometry(),
            .x11 => |x11| x11.geometry(surface),
        };
        if (std.meta.eql(geometry, view.committed_box)) return;
        view.committed_box = geometry;
        view.syncCaptureClip();
        view.server.changed();
    }

    // The client has acked the last configure, so its committed size is the
    // size it will keep. XDG carries the serial; X11 has no ack event, so any
    // commit after the configure counts.
    pub fn settled(view: *const View) bool {
        return switch (view.role) {
            .xdg => |xdg| xdg.object.base.current.configure_serial ==
                xdg.object.base.scheduled_serial,
            .x11 => view.acked,
        };
    }

    // A user pressed the fullscreen bind to leave fullscreen. Ignore the
    // client's re-request for a moment so the window does not snap back.
    pub fn denyFullscreen(view: *View) void {
        view.fullscreen_denied_until = decor.monotonic() + 1_000_000_000;
    }

    pub fn fullscreenDenied(view: *const View) bool {
        return decor.monotonic() < view.fullscreen_denied_until;
    }

    pub fn allowFullscreen(view: *View) void {
        view.fullscreen_denied_until = 0;
    }

    pub fn configure(view: *View, assigned: Box, mode: types.Mode) void {
        if (view.unmanaged or !assigned.hasArea()) return;
        view.syncMode(mode);
        // Server-side border: the outer box is the tile, the client gets the inner area.
        const border = if (mode == .fullscreen) 0 else view.server.config.style.border_width;
        var inner = Box{
            .x = assigned.x + border,
            .y = assigned.y + border,
            .width = @max(1, assigned.width - 2 * border),
            .height = @max(1, assigned.height - 2 * border),
        };
        // Only floating windows honor client size limits; tiled and fullscreen slots
        // take the exact layout box, and X11 configure loops are bounded in xwayland.zig.
        if (mode == .floating) {
            const size_limits = view.limits();
            inner.width = clampSize(inner.width, size_limits.min_width, size_limits.max_width);
            inner.height = clampSize(inner.height, size_limits.min_height, size_limits.max_height);
        }
        const target = switch (view.role) {
            .xdg => Box{ .width = inner.width, .height = inner.height },
            .x11 => X11.limitBox(inner),
        };
        if (view.configured_box) |last| if (std.meta.eql(last, target)) return;
        view.configured_box = target;
        view.acked = false;
        view.pumpCaptureFrames();
        switch (view.role) {
            .xdg => |xdg| _ = xdg.object.setSize(target.width, target.height),
            .x11 => |*x11| {
                x11.configure_replies = 0;
                x11.sendConfigure(target);
            },
        }
    }

    fn syncMode(view: *View, mode: types.Mode) void {
        if (view.mode == mode) return;
        view.mode = mode;
        const fullscreen = mode == .fullscreen;
        switch (view.role) {
            .xdg => |xdg| {
                _ = xdg.object.setFullscreen(fullscreen);
                const edges: wlr.Edges = if (mode == .tiled)
                    .{ .top = true, .bottom = true, .left = true, .right = true }
                else
                    .{};
                _ = xdg.object.setTiled(edges);
            },
            .x11 => |x11| x11.object.setFullscreen(fullscreen),
        }
    }

    pub fn activate(view: *View, active: bool) void {
        switch (view.role) {
            .xdg => |xdg| {
                if (xdg.object.base.initialized) _ = xdg.object.setActivated(active);
            },
            .x11 => |x11| x11.object.activate(active),
        }
    }

    pub fn close(view: *View) void {
        switch (view.role) {
            .xdg => |xdg| xdg.object.sendClose(),
            .x11 => |x11| x11.object.close(),
        }
    }

    pub fn pid(view: *const View) i32 {
        return switch (view.role) {
            .xdg => |xdg| @intCast(
                xdg.object.base.surface.resource.getClient().getCredentials().pid,
            ),
            .x11 => |x11| @intCast(x11.object.pid),
        };
    }

    pub fn title(view: *const View) ?[*:0]const u8 {
        return switch (view.role) {
            .xdg => |xdg| xdg.object.title,
            .x11 => |x11| x11.object.title,
        };
    }

    pub fn appId(view: *const View) ?[*:0]const u8 {
        return switch (view.role) {
            .xdg => |xdg| xdg.object.app_id,
            .x11 => |x11| x11.object.class,
        };
    }

    /// The client's own name for this window (xdg-toplevel-tag-v1); stable across
    /// renames, unlike the title.
    pub fn tagZ(view: *const View) ?[*:0]const u8 {
        return if (view.tag) |tag| tag.ptr else null;
    }

    /// The client's content size limits: 0 means unset / unlimited.
    pub fn limits(view: *const View) rules.SizeLimits {
        return switch (view.role) {
            .xdg => |xdg| .{
                .min_width = @max(0, xdg.object.current.min_width),
                .min_height = @max(0, xdg.object.current.min_height),
                .max_width = @max(0, xdg.object.current.max_width),
                .max_height = @max(0, xdg.object.current.max_height),
            },
            .x11 => |x11| x11Limits(x11.object),
        };
    }

    /// Should this toplevel float regardless of any rule: it is transient or
    /// parented, pinned to one size, or an X11 helper window type.
    pub fn autoFloat(view: *const View) bool {
        return switch (view.role) {
            .xdg => |xdg| rules.autoFloat(
                xdg.object.current.min_width,
                xdg.object.current.max_width,
                xdg.object.current.min_height,
                xdg.object.current.max_height,
                xdg.object.parent != null,
            ),
            .x11 => |x11| x11AutoFloat(x11.object),
        };
    }

    /// True when the client asked this window to block its parent: xdg-dialog-v1
    /// modal or X11 _NET_WM_STATE_MODAL.
    pub fn modal(view: *const View) bool {
        return switch (view.role) {
            .xdg => |xdg| blk: {
                const dialog = fx.c.wlr_xdg_dialog_v1_try_from_wlr_xdg_toplevel(@ptrCast(xdg.object)) orelse
                    break :blk false;
                break :blk dialog.*.modal;
            },
            .x11 => |x11| x11.object.modal,
        };
    }

    pub fn ipcId(view: *const View) ?[]const u8 {
        const handle = view.ext_foreign orelse return null;
        return std.mem.span(handle.identifier);
    }

    pub fn setTag(view: *View, value: ?[]const u8) void {
        if (view.tag) |tag| view.server.gpa.free(tag);
        view.tag = if (value) |text| view.server.gpa.dupeSentinel(u8, text, 0) catch null else null;
        view.server.changed();
    }

    pub fn setIcon(view: *View, value: ?[]const u8) void {
        if (view.icon) |icon| view.server.gpa.free(icon);
        view.icon = if (value) |text| view.server.gpa.dupe(u8, text) catch null else null;
        view.server.changed();
    }

    pub fn remap(view: *View) void {
        view.invalidate();
        if (view.surface) |surface| if (surface.mapped) view.onMap();
    }

    // SceneFX re-syncs surface buffers after our commit handler, so per-window
    // effects must be re-applied right before rendering, not at commit time.
    pub fn applyEffects(view: *View) void {
        const window = if (view.window) |*node| node else return;
        const style = view.server.config.style;
        const fullscreen = view.mode == .fullscreen;
        const bw = if (fullscreen) 0 else style.border_width;
        const radius = if (fullscreen) 0 else @max(0, style.rounding - bw);
        const corners = decor.cornersAll(radius);
        fx.forEachBuffer(&window.content.node, &corners, setCorners);

        if (view.anim_alpha < 1) {
            const opacity = view.anim_alpha;
            fx.forEachBuffer(&window.root.node, &opacity, setOpacity);
            view.alpha_dirty = true;
        } else if (view.alpha_dirty) {
            const opacity: f32 = 1;
            fx.forEachBuffer(&window.root.node, &opacity, setOpacity);
            view.alpha_dirty = false;
        }
        if (view.anim_scale < 1 and window.visual_box.hasArea()) {
            fx.forEachBuffer(&window.content.node, view, scaleBuffer);
        } else {
            while (view.scale_bufs.first) |link| {
                const item: *ScaleBuf = @fieldParentPtr("link", link);
                if (std.meta.eql(bufferBox(item.buffer), item.scaled)) {
                    setBufferBox(item.buffer, item.base);
                }
                item.deinit();
            }
        }
    }

    fn trackScaleBuffer(view: *View, buffer: *fx.c.struct_wlr_scene_buffer, box: Box) ?*ScaleBuf {
        var next = view.scale_bufs.first;
        while (next) |link| : (next = link.next) {
            const item: *ScaleBuf = @fieldParentPtr("link", link);
            if (item.buffer == buffer) return item;
        }
        const item = view.server.gpa.create(ScaleBuf) catch return null;
        item.* = .{ .view = view, .buffer = buffer, .base = box, .scaled = box };
        view.scale_bufs.append(&item.link);
        const destroy: *wl.Signal(void) = @ptrCast(&buffer.node.events.destroy);
        destroy.add(&item.destroy);
        return item;
    }

    pub fn pumpCaptureFrames(view: *View) void {
        view.capture_frame_until = decor.monotonic() + 2_000_000_000;
    }

    // ext-image-copy-capture: a portal asks to capture this window; render its
    // surface into a standalone scene wlroots copies from.
    pub fn captureSource(view: *View, surface: *wlr.Surface) ?*wlr.ExtImageCaptureSourceV1 {
        view.pumpCaptureFrames();
        if (view.capture_source) |source| return source;
        const server = view.server;
        const capture = fx.captureScene() catch return null;
        const tree = fx.sceneRoot(capture);
        const content = fx.surfaceTree(tree, surface) catch {
            fx.destroyCaptureScene(capture);
            return null;
        };
        view.capture_tree = content;
        view.syncCaptureClip();
        const source = wlr.ExtImageCaptureSourceV1.createWithSceneNode(
            fx.nodeOf(tree),
            server.display.getEventLoop(),
            server.allocator,
            server.renderer,
        ) catch {
            view.capture_tree = null;
            fx.destroyCaptureScene(capture);
            return null;
        };
        view.capture_scene = capture;
        view.capture_source = source;
        return source;
    }

    fn syncCaptureClip(view: *View) void {
        const content = view.capture_tree orelse return;
        if (!view.committed_box.hasArea()) return;
        const rect = view.committed_box.to(fx.c.struct_wlr_box);
        fx.c.wlr_scene_node_set_position(&content.node, -rect.x, -rect.y);
        fx.c.wlr_scene_subsurface_tree_set_clip(&content.node, &rect);
    }

    fn dropCapture(view: *View) void {
        if (view.capture_scene) |capture| {
            fx.destroyCaptureScene(capture);
            view.capture_scene = null;
            view.capture_tree = null;
            view.capture_source = null;
        }
    }

    fn onMap(view: *View) void {
        const surface = view.surface.?;
        if (view.window != null) return;
        view.unmanaged = switch (view.role) {
            .xdg => false,
            .x11 => |x11| x11.object.override_redirect,
        };
        const parent = view.server.scene.layer(
            if (view.unmanaged) .xwayland_override_redirect else .tiled,
        );
        // Register unmap before Window.init so captureWindow runs before
        // wlr_scene_subsurface_tree disables window.content.
        surface.events.unmap.add(&view.unmap);
        view.window = scene.Window.init(parent, surface, &view.ref, view.server.config.style) catch {
            ffi.unlink(&view.unmap);
            surface.resource.postNoMemory();
            return;
        };
        if (view.server.config.style.animation_ms > 0) {
            view.anim_open_start = decor.monotonic();
            view.anim_alpha = 0;
            view.anim_scale = view.server.config.style.open_scale;
        }
        surface.events.commit.add(&view.commit);
        view.measure();
        view.server.mapView(view);
        // Menus, tooltips and other override-redirect surfaces ask for the keyboard
        // when they need it; they are never in the tiling policy.
        if (view.unmanaged) switch (view.role) {
            .x11 => |x11| if (x11.object.overrideRedirectWantsFocus()) {
                view.server.focus.focusOverride(view.server, view);
            },
            .xdg => {},
        };
        std.log.info("mapped {t} view {d}:{d}", .{ view.role, view.ref.id, view.ref.generation });
    }

    fn onUnmap(view: *View) void {
        view.invalidate();
    }

    fn onCommit(view: *View, _: *wlr.Surface) void {
        view.acked = true;
        view.measure();
    }
};

const ScaleBuf = struct {
    view: *View,
    buffer: *fx.c.struct_wlr_scene_buffer,
    base: Box,
    scaled: Box,
    link: std.DoublyLinkedList.Node = .{},
    destroy: wl.Listener(void) = ffi.bind(ScaleBuf, "destroy", onDestroy),

    fn deinit(item: *ScaleBuf) void {
        ffi.unlink(&item.destroy);
        item.view.scale_bufs.remove(&item.link);
        item.view.server.gpa.destroy(item);
    }

    fn onDestroy(item: *ScaleBuf) void {
        item.deinit();
    }
};

fn setCorners(
    buffer: *fx.c.struct_wlr_scene_buffer,
    _: c_int,
    _: c_int,
    corners: *const fx.c.struct_fx_corner_radii,
) void {
    fx.c.wlr_scene_buffer_set_corner_radii(buffer, corners.*);
}

fn setOpacity(
    buffer: *fx.c.struct_wlr_scene_buffer,
    _: c_int,
    _: c_int,
    opacity: *const f32,
) void {
    fx.c.wlr_scene_buffer_set_opacity(buffer, opacity.*);
}

fn scaleBuffer(buffer: *fx.c.struct_wlr_scene_buffer, _: c_int, _: c_int, view: *View) void {
    const box = bufferBox(buffer);
    if (!box.hasArea()) return;
    const item = view.trackScaleBuffer(buffer, box) orelse return;
    // SceneFX may have reset the geometry since the last frame.
    if (!std.meta.eql(box, item.scaled)) item.base = box;
    item.scaled = item.base.scaled(view.anim_scale, 1);
    setBufferBox(buffer, item.scaled);
}

fn bufferBox(buffer: *const fx.c.struct_wlr_scene_buffer) Box {
    return .{
        .x = buffer.node.x,
        .y = buffer.node.y,
        .width = buffer.dst_width,
        .height = buffer.dst_height,
    };
}

fn setBufferBox(buffer: *fx.c.struct_wlr_scene_buffer, box: Box) void {
    fx.c.wlr_scene_node_set_position(&buffer.node, box.x, box.y);
    fx.c.wlr_scene_buffer_set_dest_size(buffer, box.width, box.height);
}

fn clampSize(want: i32, min: i32, max: i32) i32 {
    var value = want;
    if (max > 0) value = @min(value, max);
    if (min > 0) value = @max(value, min);
    return @max(1, value);
}

fn x11Limits(object: *wlr.XwaylandSurface) rules.SizeLimits {
    const hints = object.size_hints orelse return .{};
    var out: rules.SizeLimits = .{};
    if (hints.flags & size_hint_p_min_size != 0) {
        out.min_width = @max(0, hints.min_width);
        out.min_height = @max(0, hints.min_height);
    }
    if (hints.flags & size_hint_p_max_size != 0) {
        out.max_width = @max(0, hints.max_width);
        out.max_height = @max(0, hints.max_height);
    }
    return out;
}

fn x11AutoFloat(object: *wlr.XwaylandSurface) bool {
    if (object.modal or object.parent != null) return true;
    for (float_types) |kind| {
        if (fx.c.wlr_xwayland_surface_has_window_type(@ptrCast(object), kind)) return true;
    }
    const size = x11Limits(object);
    return rules.autoFloat(size.min_width, size.max_width, size.min_height, size.max_height, false);
}

test "lifetime: open animation drops destroyed scene buffers before restoring geometry" {
    const scene_root = try fx.captureScene();
    const root = fx.sceneRoot(scene_root);
    var server: Server = undefined;
    server.gpa = std.testing.allocator;
    server.config = .{};
    var view: View = .{
        .server = &server,
        .ref = .{ .id = 1 },
        .role = undefined,
        .window = .{
            .root = root,
            .content = root,
            .popups = undefined,
            .shadow = undefined,
            .border = undefined,
            .visual_box = .{ .width = 100, .height = 100 },
        },
        .anim_alpha = 0.5,
        .anim_scale = 0.5,
    };
    defer fx.destroyCaptureScene(scene_root);
    const kept = fx.c.wlr_scene_buffer_create(root, null) orelse return error.OutOfMemory;
    const gone = fx.c.wlr_scene_buffer_create(root, null) orelse return error.OutOfMemory;
    const base: Box = .{ .x = 8, .y = 4, .width = 40, .height = 60 };
    setBufferBox(kept, base);
    setBufferBox(gone, base);
    view.applyEffects();
    try std.testing.expectEqual(@as(f32, 0.5), kept.*.opacity);
    try std.testing.expectEqual(Box{ .x = 4, .y = 2, .width = 20, .height = 30 }, bufferBox(kept));
    try std.testing.expectEqual(@as(usize, 2), view.scale_bufs.len());
    view.anim_scale = 0.75;
    view.applyEffects();
    try std.testing.expectEqual(Box{ .x = 6, .y = 3, .width = 30, .height = 45 }, bufferBox(kept));

    fx.c.wlr_scene_node_destroy(&gone.*.node);
    try std.testing.expectEqual(@as(usize, 1), view.scale_bufs.len());
    const replacement = fx.c.wlr_scene_buffer_create(root, null) orelse return error.OutOfMemory;
    const replacement_box: Box = .{ .x = 6, .y = 3, .width = 30, .height = 45 };
    setBufferBox(replacement, replacement_box);

    view.anim_alpha = 1;
    view.anim_scale = 1;
    view.applyEffects();
    try std.testing.expectEqual(@as(f32, 1), kept.*.opacity);
    try std.testing.expectEqual(base, bufferBox(kept));
    try std.testing.expectEqual(replacement_box, bufferBox(replacement));
    try std.testing.expectEqual(@as(usize, 0), view.scale_bufs.len());
}
