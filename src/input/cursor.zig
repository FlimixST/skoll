const std = @import("std");
const ffi = @import("../ffi/wlroots.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;
const types = @import("../wm/types.zig");
const ViewRef = types.ViewRef;
const boxes = @import("../render/boxes.zig");
const scene = @import("../render/scene.zig");
const focus = @import("../wm/focus.zig");
const drag = @import("drag.zig");
const schema = @import("../config/schema.zig");
const actions = @import("../wm/actions.zig");
const Input = @import("seat.zig").Input;
const View = @import("../shell/view.zig").View;

pub const Pointer = struct {
    input: *Input,
    object: *wlr.Cursor,
    theme: *wlr.XcursorManager,
    tracker: drag.Tracker = .{},
    focused: ?ViewRef = null,
    constraint: ?*wlr.PointerConstraintV1 = null,
    constraint_destroy: wl.Listener(*wlr.PointerConstraintV1) =
        ffi.bind(Pointer, "constraint_destroy", onConstraintDestroy),
    motion: wl.Listener(*wlr.Pointer.event.Motion) =
        ffi.bind(Pointer, "motion", onMotion),
    absolute: wl.Listener(*wlr.Pointer.event.MotionAbsolute) =
        ffi.bind(Pointer, "absolute", onAbsolute),
    button: wl.Listener(*wlr.Pointer.event.Button) =
        ffi.bind(Pointer, "button", onButton),
    axis: wl.Listener(*wlr.Pointer.event.Axis) =
        ffi.bind(Pointer, "axis", onAxis),
    frame: wl.Listener(*wlr.Cursor) = ffi.bind(Pointer, "frame", onFrame),
    request: wl.Listener(*wlr.Seat.event.RequestSetCursor) =
        ffi.bind(Pointer, "request", onRequest),

    pub fn init(pointer: *Pointer, input: *Input, layout: *wlr.OutputLayout) !void {
        const object = try wlr.Cursor.create();
        errdefer object.destroy();
        const theme = try loadTheme(&input.server.config);
        errdefer theme.destroy();
        pointer.* = .{ .input = input, .object = object, .theme = theme };
        object.attachOutputLayout(layout);
        pointer.defaultImage();
        object.events.motion.add(&pointer.motion);
        object.events.motion_absolute.add(&pointer.absolute);
        object.events.button.add(&pointer.button);
        object.events.axis.add(&pointer.axis);
        object.events.frame.add(&pointer.frame);
        input.seat.events.request_set_cursor.add(&pointer.request);
    }

    pub fn deinit(pointer: *Pointer) void {
        ffi.unlinkAll(pointer);
        pointer.object.destroy();
        pointer.theme.destroy();
    }

    // A reload rebuilds the xcursor manager only when theme or size changed.
    pub fn reloadTheme(pointer: *Pointer) !void {
        const config = &pointer.input.server.config;
        const theme_name = themeName(config);
        const theme_size = themeSize(config);
        if (sameTheme(pointer.theme.name, theme_name) and pointer.theme.size == theme_size) return;
        const theme = try loadTheme(config);
        const previous = pointer.theme;
        pointer.theme = theme;
        previous.destroy();
        pointer.defaultImage();
        pointer.input.server.xwayland.setDefaultCursor();
    }

    fn themeName(config: *const schema.Config) ?[*:0]const u8 {
        return if (config.cursor_theme.len != 0) config.cursor_theme.ptr else null;
    }

    fn themeSize(config: *const schema.Config) u32 {
        return if (config.cursor_size > 0) @intCast(config.cursor_size) else 24;
    }

    fn loadTheme(config: *const schema.Config) !*wlr.XcursorManager {
        const theme = try wlr.XcursorManager.create(themeName(config), themeSize(config));
        errdefer theme.destroy();
        try theme.load(1);
        return theme;
    }

    fn sameTheme(current: ?[*:0]u8, next: ?[*:0]const u8) bool {
        if (current == null and next == null) return true;
        if (current == null or next == null) return false;
        return std.mem.eql(u8, std.mem.span(current.?), std.mem.span(next.?));
    }

    pub fn forgetView(pointer: *Pointer, old: ViewRef) void {
        if (pointer.focused) |focused| {
            if (focused.eql(old)) pointer.clearFocus();
        }
    }

    pub fn refresh(pointer: *Pointer) void {
        pointer.updateFocus(null, .{ .x = 0, .y = 0 });
    }

    pub fn refreshAfterTransition(pointer: *Pointer) void {
        if (pointer.tracker.active != null) return;
        pointer.defaultImage();
        pointer.updateFocus(null, .{ .x = 0, .y = 0 });
    }

    pub fn lift(pointer: *const Pointer, view: ViewRef) ?boxes.Position {
        const active = pointer.tracker.active orelse return null;
        // Only a move lifts the window; a split resize leaves it in place.
        if (!active.view.eql(view) or active.action != .move) return null;
        return .{
            .x = types.clampCoord(pointer.object.x - active.offset.x),
            .y = types.clampCoord(pointer.object.y - active.offset.y),
        };
    }

    fn defaultImage(pointer: *Pointer) void {
        pointer.object.setXcursor(pointer.theme, "default");
    }

    // The cursor a compositor drag shows while the button is held.
    fn setGrabCursor(pointer: *Pointer, mode: drag.Action, edges: drag.Edges) void {
        if (mode == .move) {
            pointer.object.setXcursor(pointer.theme, "grabbing");
            return;
        }
        const name = if (edges.top)
            (if (edges.left) "nw-resize" else "ne-resize")
        else
            (if (edges.left) "sw-resize" else "se-resize");
        pointer.object.setXcursor(pointer.theme, name);
    }

    // cursor-shape-v1: the client asked for a named shape instead of a buffer.
    pub fn setShapeName(pointer: *Pointer, name: [*:0]const u8) void {
        pointer.object.setXcursor(pointer.theme, name);
    }

    // pointer-constraints-v1: activate a constraint whose surface already holds
    // pointer focus (a game typically maps, focuses, then locks).
    pub fn onNewConstraint(pointer: *Pointer, constraint: *wlr.PointerConstraintV1) void {
        if (pointer.input.seat.pointer_state.focused_surface == constraint.surface) {
            pointer.setConstraint(constraint);
        }
    }

    fn constraintFor(pointer: *Pointer, surface: *wlr.Surface) ?*wlr.PointerConstraintV1 {
        const manager = pointer.input.server.protocols.pointer_constraints orelse return null;
        return manager.constraintForSurface(surface, pointer.input.seat);
    }

    pub fn setConstraint(pointer: *Pointer, constraint: ?*wlr.PointerConstraintV1) void {
        if (pointer.constraint == constraint) return;
        if (pointer.constraint) |old| {
            ffi.unlink(&pointer.constraint_destroy);
            pointer.constraint = null;
            wlr.PointerConstraintV1.sendDeactivated(old);
        }
        pointer.constraint = constraint;
        if (constraint) |con| {
            con.events.destroy.add(&pointer.constraint_destroy);
            wlr.PointerConstraintV1.sendActivated(con);
        }
    }

    fn onConstraintDestroy(pointer: *Pointer, _: *wlr.PointerConstraintV1) void {
        ffi.unlink(&pointer.constraint_destroy);
        pointer.constraint = null;
    }

    // Clip a motion delta to the active constraint. True swallows the motion.
    fn constrain(pointer: *Pointer, dx: *f64, dy: *f64) bool {
        const constraint = pointer.constraint orelse return false;
        if (pointer.tracker.active != null) {
            pointer.setConstraint(null);
            return false;
        }
        const hit = pointer.input.server.scene.hit(
            pointer.object.x,
            pointer.object.y,
        ) orelse return false;
        if (hit.surface != constraint.surface) return false;
        if (constraint.type == .locked) return true;
        // wlroots folds an empty confine region into the surface's input region
        // in `constraint.region`; `current.region` stays empty, and confining
        // against it refuses every delta and freezes the cursor.
        var cx: f64 = undefined;
        var cy: f64 = undefined;
        if (!wlr.region.confine(
            &constraint.region,
            hit.sx,
            hit.sy,
            hit.sx + dx.*,
            hit.sy + dy.*,
            &cx,
            &cy,
        )) return true;
        dx.* = cx - hit.sx;
        dy.* = cy - hit.sy;
        return false;
    }

    // relative-pointer-v1: report the raw motion a pointer-locked client needs.
    fn sendRelative(
        pointer: *Pointer,
        time_msec: u32,
        dx: f64,
        dy: f64,
        unaccel_dx: f64,
        unaccel_dy: f64,
    ) void {
        const manager = pointer.input.server.protocols.relative_pointer orelse return;
        manager.sendRelativeMotion(
            pointer.input.seat,
            @as(u64, time_msec) * 1000,
            dx,
            dy,
            unaccel_dx,
            unaccel_dy,
        );
    }

    fn clearFocus(pointer: *Pointer) void {
        pointer.input.seat.pointerNotifyClearFocus();
        pointer.focused = null;
        pointer.defaultImage();
    }

    fn updateFocus(pointer: *Pointer, time_msec: ?u32, delta: drag.Point) void {
        if (pointer.tracker.active != null or pointer.input.pointer_count == 0) return;
        const seat = pointer.input.seat;
        const server = pointer.input.server;
        const idle = time_msec != null and seat.pointer_state.button_count == 0;
        if (idle and server.config.focus_follows_pointer) {
            if (server.layout.outputAt(pointer.object.x, pointer.object.y)) |output| {
                if (server.outputs.idOf(output)) |id| server.dispatch(.{ .activate_output = id });
            }
        }
        // The attached window sits under the cursor; hide it so the drag can
        // still pick the window behind it as the drop target.
        const dragged = server.toplevel_drag.attached();
        var hidden: ?*scene.Tree = null;
        if (dragged) |view| {
            if (view.window) |*window| {
                if (window.root.node.enabled) {
                    scene.enable(window.root, false);
                    hidden = window.root;
                }
            }
        }
        defer if (hidden) |tree| scene.enable(tree, true);
        // Layer surfaces carry no view but still take pointer focus: without
        // this a click on a bar or launcher never reaches it.
        const target = server.scene.surfaceAt(pointer.object.x, pointer.object.y);
        if (seat.pointer_state.button_count != 0 and !seat.pointerHasGrab()) {
            if (seat.pointer_state.focused_surface) |focused_surface| {
                if (time_msec) |time| {
                    if (target != null and target.?.surface == focused_surface) {
                        seat.pointerNotifyMotion(time, target.?.sx, target.?.sy);
                    } else {
                        const state = seat.pointer_state;
                        seat.pointerNotifyMotion(time, state.sx + delta.x, state.sy + delta.y);
                    }
                }
                return;
            }
        }
        var surface: ?*wlr.Surface = null;
        var sx: f64 = 0;
        var sy: f64 = 0;
        var view_ref: ?ViewRef = null;
        if (target) |hit| {
            surface = hit.surface;
            sx = hit.sx;
            sy = hit.sy;
            if (hit.view) |reference| {
                if (server.resolve(reference) != null) view_ref = reference;
            }
        } else if (server.policy.hitTest(pointer.object.x, pointer.object.y)) |tile| {
            // A tile's client buffer does not cover the whole tile until it acks the
            // resize, so fall back to the tile box: frames and gaps still focus the view.
            if (server.resolve(tile.view)) |view| {
                if (view.surface) |tile_surface| {
                    surface = tile_surface;
                    sx = pointer.object.x - @as(f64, @floatFromInt(tile.box.x));
                    sy = pointer.object.y - @as(f64, @floatFromInt(tile.box.y));
                    view_ref = tile.view;
                }
            }
        }
        pointer.setConstraint(if (surface) |s| pointer.constraintFor(s) else null);
        if (surface) |s| {
            if (seat.pointer_state.focused_surface != s) pointer.defaultImage();
            seat.pointerNotifyEnter(s, sx, sy);
            pointer.focused = if (seat.pointer_state.focused_surface == s) view_ref else null;
            if (idle and server.config.focus_follows_pointer) {
                if (view_ref) |reference| {
                    if (!focus.eql(server.policy.focus.current, reference)) {
                        server.dispatch(.{ .focus = reference });
                    }
                }
            }
            if (time_msec) |time| seat.pointerNotifyMotion(time, sx, sy);
            return;
        }
        if (pointer.focused != null or seat.pointer_state.focused_surface != null) {
            pointer.clearFocus();
        }
    }

    pub fn processMotion(pointer: *Pointer, time_msec: u32, previous: drag.Point) void {
        pointer.input.server.toplevel_drag.trackIcon();
        if (pointer.tracker.active) |*active| {
            if (active.float_box) |start| {
                pointer.dragFloat(active, start);
            } else if (active.action == .resize) {
                pointer.input.server.resizeDrag(
                    active.view,
                    pointer.object.x - previous.x,
                    pointer.object.y - previous.y,
                );
            } else {
                pointer.input.server.changed();
            }
        } else {
            pointer.input.server.toplevel_drag.track();
            pointer.confineCursor();
            pointer.updateFocus(time_msec, .{
                .x = pointer.object.x - previous.x,
                .y = pointer.object.y - previous.y,
            });
        }
    }

    // Drive a floating move/resize from the pointer's absolute position against
    // the box captured at grab start, so no per-event delta is lost to rounding.
    fn dragFloat(pointer: *Pointer, active: *drag.Drag, start: types.Box) void {
        const server = pointer.input.server;
        const cursor: drag.Point = .{ .x = pointer.object.x, .y = pointer.object.y };
        if (active.action == .move) {
            server.floatDrag(active.view, drag.moveBox(start, cursor, active.offset));
            return;
        }
        var limits: drag.Limits = .{};
        if (server.resolve(active.view)) |view| {
            const client_limits = view.limits();
            const border = 2 * @max(0, server.config.style.border_width);
            limits.min_width = @max(1, client_limits.min_width + border);
            limits.min_height = @max(1, client_limits.min_height + border);
            if (client_limits.max_width > 0) {
                limits.max_width = @max(limits.min_width, client_limits.max_width + border);
            }
            if (client_limits.max_height > 0) {
                limits.max_height = @max(limits.min_height, client_limits.max_height + border);
            }
        }
        server.floatDrag(
            active.view,
            drag.resizeBox(start, cursor, active.offset, active.edges, limits),
        );
    }

    // exclusive-input confine-cursor: cage the pointer to the focused window.
    fn confineCursor(pointer: *Pointer) void {
        const server = pointer.input.server;
        const app = server.focus.exclusiveApp(server) orelse return;
        if (!app.confine_cursor) return;
        const focused = server.focus.keyboard_view orelse return;
        const place = server.policy.placement(focused) orelse return;
        const box = place.assigned_box;
        if (box.width <= 0 or box.height <= 0) return;
        const x = std.math.clamp(
            pointer.object.x,
            @as(f64, @floatFromInt(box.x)),
            @as(f64, @floatFromInt(box.x + box.width - 1)),
        );
        const y = std.math.clamp(
            pointer.object.y,
            @as(f64, @floatFromInt(box.y)),
            @as(f64, @floatFromInt(box.y + box.height - 1)),
        );
        if (x != pointer.object.x or y != pointer.object.y) {
            wlr.Cursor.warpClosest(pointer.object, null, x, y);
        }
    }

    fn onMotion(pointer: *Pointer, event: *wlr.Pointer.event.Motion) void {
        const object = pointer.object;
        pointer.sendRelative(
            event.time_msec,
            event.delta_x,
            event.delta_y,
            event.unaccel_dx,
            event.unaccel_dy,
        );
        var dx = event.delta_x;
        var dy = event.delta_y;
        if (pointer.constrain(&dx, &dy)) return;
        const previous: drag.Point = .{ .x = object.x, .y = object.y };
        object.move(event.device, dx, dy);
        pointer.processMotion(event.time_msec, previous);
    }

    fn onAbsolute(pointer: *Pointer, event: *wlr.Pointer.event.MotionAbsolute) void {
        const object = pointer.object;
        const previous: drag.Point = .{ .x = object.x, .y = object.y };
        if (pointer.constraint != null) {
            var lx: f64 = undefined;
            var ly: f64 = undefined;
            object.absoluteToLayoutCoords(event.device, event.x, event.y, &lx, &ly);
            var dx = lx - previous.x;
            var dy = ly - previous.y;
            pointer.sendRelative(event.time_msec, dx, dy, dx, dy);
            if (pointer.constrain(&dx, &dy)) return;
            object.warpClosest(event.device, previous.x + dx, previous.y + dy);
        } else {
            object.warpAbsolute(event.device, event.x, event.y);
            pointer.sendRelative(
                event.time_msec,
                object.x - previous.x,
                object.y - previous.y,
                object.x - previous.x,
                object.y - previous.y,
            );
        }
        pointer.processMotion(event.time_msec, previous);
    }

    fn onButton(pointer: *Pointer, event: *wlr.Pointer.event.Button) void {
        const device = pointer.input.devices.get(event.device) orelse return;
        const button: drag.Button = .{ .pointer_id = device.id, .code = event.button };
        const server = pointer.input.server;
        const seat = pointer.input.seat;
        if (event.state == .pressed and server.keybinds.tap_pending) {
            server.keybinds.tap_dirty = true;
        }
        server.project();
        if (event.state == .released and server.releaseDragButton(button)) return;
        if (pointer.tracker.active != null) return;
        if (!seat.pointerHasGrab()) {
            // Focus is otherwise only refreshed on motion; a click right after a
            // workspace switch or a popup closing must still reach the right surface.
            pointer.processMotion(event.time_msec, .{ .x = pointer.object.x, .y = pointer.object.y });
            // hyprland-focus-grab-v1: a click outside the grabbed whitelist clears
            // the grab and is swallowed.
            const hit: ?*wlr.Surface = if (server.scene.surfaceAt(
                pointer.object.x,
                pointer.object.y,
            )) |target| target.surface else null;
            if (server.protocols.focus_grab.handleButton(event.state == .pressed, hit)) return;
            const inhibited = server.protocols.shortcutsInhibited() or server.focus.exclusiveApp(server) != null;
            if (server.protocols.hotkeys.handleButton(
                event.button,
                event.state == .pressed,
                pointer.keyboardModifiers(),
                event.time_msec,
                inhibited,
            )) return;
            if (event.state == .pressed and seat.pointer_state.button_count == 0) {
                if (pointer.beginPress(button)) return;
            }
        }
        _ = seat.pointerNotifyButton(event.time_msec, event.button, event.state);
    }

    fn keyboardModifiers(pointer: *const Pointer) schema.Modifiers {
        const keyboard = pointer.input.seat.getKeyboard() orelse return .{};
        return @fromBackingInt(@backingInt(keyboard.getModifiers()));
    }

    fn viewAt(pointer: *const Pointer, surface: ?scene.Scene.SurfaceHit, x: f64, y: f64) ?*View {
        const server = pointer.input.server;
        if (surface) |hit| {
            return if (hit.view) |reference| server.resolve(reference) else null;
        }
        const tile = server.policy.hitTest(x, y) orelse return null;
        return server.resolve(tile.view);
    }

    fn beginPress(pointer: *Pointer, button: drag.Button) bool {
        const server = pointer.input.server;
        const x = pointer.object.x;
        const y = pointer.object.y;
        const modifiers = pointer.keyboardModifiers();
        const surface = server.scene.surfaceAt(x, y);
        const target = pointer.viewAt(surface, x, y);
        if (server.focus.exclusiveApp(server) == null) {
            if (server.config.mouseAction(modifiers, .{ .button = button.code })) |action| {
                if (action == .swap_tile or action == .resize_tile) {
                    return beginTileGrab(pointer, button, action, target, x, y);
                }
                actions.executeMouse(server, action);
                return true;
            }
        }
        if (target == null) {
            if (surface) |hit| {
                // A launcher or bar menu gets the keyboard on click.
                if (server.layer.interactiveFromNode(hit.node)) |layer| {
                    server.focus.focusLayer(server, layer.surface);
                    return false;
                }
            }
        }
        const view = target orelse {
            if (server.layout.outputAt(x, y)) |output| {
                if (server.outputs.idOf(output)) |id| server.dispatch(.{ .activate_output = id });
            }
            return false;
        };
        if (view.unmanaged) return false;
        server.dispatch(.{ .focus = view.ref });
        return false;
    }

    fn beginTileGrab(
        pointer: *Pointer,
        button: drag.Button,
        action: schema.MouseAction,
        target: ?*View,
        x: f64,
        y: f64,
    ) bool {
        const server = pointer.input.server;
        const view = target orelse return false;
        if (view.unmanaged) return false;
        server.dispatch(.{ .focus = view.ref });
        const place = server.policy.placement(view.ref) orelse return false;
        if (!place.visible or place.mode == .fullscreen) return false;
        const box = if (place.mode == .floating)
            server.floatStartBox(view, place.assigned_box)
        else
            place.assigned_box;
        const mode: drag.Action = if (action == .swap_tile) .move else .resize;
        const offset: drag.Point = .{
            .x = x - @as(f64, @floatFromInt(box.x)),
            .y = y - @as(f64, @floatFromInt(box.y)),
        };
        const edges: drag.Edges = if (mode == .resize) .{
            .left = x < @as(f64, @floatFromInt(box.x)) +
                @as(f64, @floatFromInt(box.width)) / 2,
            .top = y < @as(f64, @floatFromInt(box.y)) +
                @as(f64, @floatFromInt(box.height)) / 2,
        } else .{};
        if (!server.beginDrag(button, view.ref, place, .{
            .start = box,
            .offset = offset,
            .action = mode,
            .edges = edges,
        })) return false;
        pointer.clearFocus();
        pointer.setGrabCursor(mode, edges);
        return true;
    }

    fn onAxis(pointer: *Pointer, event: *wlr.Pointer.event.Axis) void {
        if (pointer.tracker.active != null) return;
        const server = pointer.input.server;
        const modifiers = pointer.keyboardModifiers();
        const delta = event.delta;
        if (delta != 0 and server.keybinds.tap_pending) {
            server.keybinds.tap_dirty = true;
        }
        if (delta != 0 and server.focus.exclusiveApp(server) == null) {
            const wheel: schema.Wheel = if (event.orientation == .horizontal_scroll)
                (if (delta < 0) .left else .right)
            else
                (if (delta < 0) .up else .down);
            if (server.config.mouseAction(modifiers, .{ .wheel = wheel })) |action| {
                actions.executeMouse(server, action);
                return;
            }
        }
        pointer.input.seat.pointerNotifyAxis(
            event.time_msec,
            event.orientation,
            event.delta,
            event.delta_discrete,
            event.source,
            event.relative_direction,
        );
    }

    fn onFrame(pointer: *Pointer, _: *wlr.Cursor) void {
        pointer.input.seat.pointerNotifyFrame();
    }

    fn onRequest(pointer: *Pointer, event: *wlr.Seat.event.RequestSetCursor) void {
        if (pointer.input.seat.pointer_state.focused_client != event.seat_client) return;
        pointer.object.setSurface(event.surface, event.hotspot_x, event.hotspot_y);
    }
};
