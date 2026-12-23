const std = @import("std");
const ffi = @import("../ffi/wlroots.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;
const Input = @import("seat.zig").Input;
const drag = @import("drag.zig");

const btn_left = 0x110;
const btn_right = 0x111;
const btn_middle = 0x112;
const btn_side = 0x113;
const btn_stylus = 0x14a;
const btn_stylus2 = 0x14b;

// tablet-v2: drawing tablets. The tool must be attached to the cursor or
// warpAbsolute is a no-op (the "pen never moves" bug). Events go to a client
// that accepts tablet-v2 when the surface under the pen does, else they are
// emulated as a plain pointer so the pen still clicks ordinary apps.
pub const Tablet = struct {
    input: *Input,
    manager: *wlr.TabletManagerV2,
    devices: std.ArrayList(*Device) = .empty,
    tools: std.ArrayList(*Tool) = .empty,
    pads: std.ArrayList(*Pad) = .empty,
    axis: wl.Listener(*wlr.Tablet.event.Axis) =
        ffi.bind(Tablet, "axis", onAxis),
    proximity: wl.Listener(*wlr.Tablet.event.Proximity) =
        ffi.bind(Tablet, "proximity", onProximity),
    tip: wl.Listener(*wlr.Tablet.event.Tip) =
        ffi.bind(Tablet, "tip", onTip),
    tool_button: wl.Listener(*wlr.Tablet.event.Button) =
        ffi.bind(Tablet, "tool_button", onToolButton),

    pub fn init(tablet: *Tablet, input: *Input) !void {
        const manager = try wlr.TabletManagerV2.create(input.server.display);
        tablet.* = .{ .input = input, .manager = manager };
        const cursor = input.cursor.object;
        cursor.events.tablet_tool_axis.add(&tablet.axis);
        cursor.events.tablet_tool_proximity.add(&tablet.proximity);
        cursor.events.tablet_tool_tip.add(&tablet.tip);
        cursor.events.tablet_tool_button.add(&tablet.tool_button);
    }

    pub fn deinit(tablet: *Tablet) void {
        ffi.unlinkAll(tablet);
        const gpa = tablet.input.server.gpa;
        while (tablet.devices.pop()) |device| {
            ffi.unlink(&device.destroy);
            tablet.input.cursor.object.detachInputDevice(device.object);
            gpa.destroy(device);
        }
        while (tablet.tools.pop()) |tool| {
            ffi.unlinkAll(tool);
            tool.object.data = null;
            gpa.destroy(tool);
        }
        while (tablet.pads.pop()) |pad| pad.deinit();
        tablet.devices.deinit(gpa);
        tablet.tools.deinit(gpa);
        tablet.pads.deinit(gpa);
    }

    pub fn attachDevice(tablet: *Tablet, object: *wlr.InputDevice) !void {
        const gpa = tablet.input.server.gpa;
        try tablet.devices.ensureUnusedCapacity(gpa, 1);
        const device = try gpa.create(Device);
        errdefer gpa.destroy(device);
        const v2 = try wlr.TabletManagerV2.createTabletV2Tablet(
            tablet.manager,
            tablet.input.seat,
            object,
        );
        device.* = .{ .tablet = tablet, .object = object, .v2 = v2 };
        tablet.input.cursor.object.attachInputDevice(object);
        tablet.mapOutput(object);
        object.events.destroy.add(&device.destroy);
        tablet.devices.appendAssumeCapacity(device);
        std.log.info("input tablet device added", .{});
    }

    pub fn reapplyConfig(tablet: *Tablet) void {
        for (tablet.devices.items) |device| tablet.mapOutput(device.object);
    }

    fn mapOutput(tablet: *Tablet, object: *wlr.InputDevice) void {
        const server = tablet.input.server;
        const name = server.config.tablet_output;
        const target = if (name.len != 0) blk: {
            const id = server.outputs.idByName(name) orelse break :blk null;
            break :blk server.outputs.objectOf(id);
        } else null;
        tablet.input.cursor.object.mapInputToOutput(object, target);
    }

    pub fn attachPad(tablet: *Tablet, object: *wlr.InputDevice) !void {
        const gpa = tablet.input.server.gpa;
        try tablet.pads.ensureUnusedCapacity(gpa, 1);
        const pad = try gpa.create(Pad);
        errdefer gpa.destroy(pad);
        const v2 = try wlr.TabletManagerV2.createTabletV2TabletPad(
            tablet.manager,
            tablet.input.seat,
            object,
        );
        const source = object.toTabletPad();
        pad.* = .{ .tablet = tablet, .v2 = v2 };
        source.events.button.add(&pad.button);
        source.events.ring.add(&pad.ring);
        source.events.strip.add(&pad.strip);
        object.events.destroy.add(&pad.destroy);
        tablet.pads.appendAssumeCapacity(pad);
        std.log.info("input tablet pad added", .{});
    }

    fn deviceFor(tablet: *Tablet, object: *wlr.InputDevice) ?*Device {
        for (tablet.devices.items) |device| {
            if (device.object == object) return device;
        }
        return null;
    }

    // There is no per-device tool list; a tool is only known once it comes
    // into proximity, so create the v2 tool on first sight.
    fn toolFor(tablet: *Tablet, object: *wlr.TabletTool) ?*Tool {
        if (object.data) |data| {
            const existing: *Tool = @ptrCast(@alignCast(data));
            return existing;
        }
        const gpa = tablet.input.server.gpa;
        tablet.tools.ensureUnusedCapacity(gpa, 1) catch return null;
        const tool = gpa.create(Tool) catch return null;
        const v2 = wlr.TabletManagerV2.createTabletV2TabletTool(
            tablet.manager,
            tablet.input.seat,
            object,
        ) catch {
            gpa.destroy(tool);
            return null;
        };
        tool.* = .{ .tablet = tablet, .object = object, .v2 = v2 };
        object.data = @ptrCast(tool);
        object.events.destroy.add(&tool.destroy);
        v2.events.set_cursor.add(&tool.set_cursor);
        tablet.tools.appendAssumeCapacity(tool);
        return tool;
    }

    fn clickToFocus(tablet: *Tablet) void {
        const input = tablet.input;
        const hit = input.server.scene.hit(input.cursor.object.x, input.cursor.object.y);
        if (hit) |target| {
            if (input.server.resolve(target.view) != null) {
                input.server.dispatch(.{ .focus = target.view });
            }
        }
    }

    // A pen on a surface that does not speak tablet-v2 still clicks ordinary
    // apps: focus the view under the pen, then forward a pointer button.
    fn pointerButton(tablet: *Tablet, time_msec: u32, button: u32, pressed: bool) void {
        const input = tablet.input;
        if (pressed) tablet.clickToFocus();
        _ = input.seat.pointerNotifyButton(
            time_msec,
            button,
            if (pressed) .pressed else .released,
        );
        input.seat.pointerNotifyFrame();
    }

    fn syncPointerEnter(tablet: *Tablet, surface: *wlr.Surface, sx: f64, sy: f64) void {
        // XWayland does not expose Wacom proximity properties, so SDL3 checks
        // wl_pointer enter before skipping per-frame XQueryPointer polling.
        const seat = tablet.input.seat;
        if (seat.pointer_state.focused_surface == surface) return;
        seat.pointerNotifyEnter(surface, sx, sy);
        seat.pointerNotifyFrame();
    }

    fn syncPointerMotion(tablet: *Tablet, surface: *wlr.Surface, sx: f64, sy: f64, time_msec: u32) void {
        // Keep wl_pointer at the pen position so XWayland clients that warp the
        // pointer on pen feedback do not fight stale pointer coordinates.
        const seat = tablet.input.seat;
        if (seat.pointer_state.focused_surface != surface) {
            seat.pointerNotifyEnter(surface, sx, sy);
        }
        seat.pointerNotifyMotion(time_msec, sx, sy);
        seat.pointerNotifyFrame();
    }

    fn toolMotion(tablet: *Tablet, tool: *Tool, device: *Device, time_msec: u32, previous: drag.Point) bool {
        const cursor = tablet.input.cursor.object;
        const target = tablet.input.server.scene.surfaceAt(cursor.x, cursor.y);
        const native = !tool.emulating and
            ((target != null and target.?.surface.acceptsTabletV2(device.v2)) or
                tool.v2.hasImplicitGrab());
        if (native) {
            if (target) |hit| {
                tablet.syncPointerMotion(hit.surface, hit.sx, hit.sy, time_msec);
                tool.v2.notifyProximityIn(device.v2, hit.surface);
                tool.v2.notifyMotion(hit.sx, hit.sy);
                return true;
            } else {
                tool.v2.notifyProximityOut();
                return false;
            }
        }
        tool.v2.notifyProximityOut();
        tablet.input.cursor.processMotion(time_msec, previous);
        tablet.input.seat.pointerNotifyFrame();
        return false;
    }

    fn toolSurface(tablet: *Tablet, tool: *Tool, device: *Device) bool {
        if (tool.emulating) return false;
        if (tool.v2.focused_surface != null) return true;
        const cursor = tablet.input.cursor.object;
        const hit = tablet.input.server.scene.surfaceAt(cursor.x, cursor.y) orelse return false;
        if (!hit.surface.acceptsTabletV2(device.v2)) return false;
        tablet.syncPointerEnter(hit.surface, hit.sx, hit.sy);
        tool.v2.notifyProximityIn(device.v2, hit.surface);
        return true;
    }

    fn onAxis(tablet: *Tablet, event: *wlr.Tablet.event.Axis) void {
        const tool = tablet.toolFor(event.tool) orelse return;
        const device = tablet.deviceFor(event.device) orelse return;
        const cursor = tablet.input.cursor.object;
        const transform = tablet.input.server.config.tablet_transform;
        const moved = event.updated_axes.x or event.updated_axes.y;

        if (moved) {
            const previous: drag.Point = .{ .x = cursor.x, .y = cursor.y };
            const relative = event.tool.type == .mouse or event.tool.type == .lens;
            if (relative) {
                const delta = transformVector(transform, event.dx, event.dy);
                cursor.move(event.device, delta[0], delta[1]);
            } else {
                if (event.updated_axes.x) tool.x = event.x;
                if (event.updated_axes.y) tool.y = event.y;
                const pos = transformPoint(transform, tool.x, tool.y);
                const swapped = (@as(u32, @intCast(std.math.clamp(transform, 0, 7))) & 1) != 0;
                const x_changed = if (swapped) event.updated_axes.y else event.updated_axes.x;
                const y_changed = if (swapped) event.updated_axes.x else event.updated_axes.y;
                // NAN leaves the untouched coordinate unchanged: axis events may
                // carry only one of the pair.
                cursor.warpAbsolute(
                    event.device,
                    if (x_changed) pos[0] else std.math.nan(f64),
                    if (y_changed) pos[1] else std.math.nan(f64),
                );
            }
            if (!tablet.toolMotion(tool, device, event.time_msec, previous)) return;
        } else {
            if (!tablet.toolSurface(tool, device)) return;
        }

        if (event.updated_axes.pressure) tool.v2.notifyPressure(event.pressure);
        if (event.updated_axes.distance) tool.v2.notifyDistance(event.distance);
        if (event.updated_axes.tilt_x) tool.tilt_x = event.tilt_x;
        if (event.updated_axes.tilt_y) tool.tilt_y = event.tilt_y;
        if (event.updated_axes.tilt_x or event.updated_axes.tilt_y) {
            const tilt = transformVector(transform, tool.tilt_x, tool.tilt_y);
            tool.v2.notifyTilt(tilt[0], tilt[1]);
        }
        if (event.updated_axes.rotation) tool.v2.notifyRotation(event.rotation);
        if (event.updated_axes.slider) tool.v2.notifySlider(event.slider);
        if (event.updated_axes.wheel) tool.v2.notifyWheel(event.wheel_delta, 0);
    }

    fn onProximity(tablet: *Tablet, event: *wlr.Tablet.event.Proximity) void {
        const tool = tablet.toolFor(event.tool) orelse return;
        if (event.state == .out) {
            tool.v2.notifyProximityOut();
            tool.emulating = false;
            return;
        }
        const device = tablet.deviceFor(event.device) orelse return;
        tool.x = event.x;
        tool.y = event.y;
        const cursor = tablet.input.cursor.object;
        const previous: drag.Point = .{ .x = cursor.x, .y = cursor.y };
        if (event.tool.type != .mouse and event.tool.type != .lens) {
            const pos = transformPoint(tablet.input.server.config.tablet_transform, event.x, event.y);
            cursor.warpAbsolute(event.device, pos[0], pos[1]);
        }
        _ = tablet.toolMotion(tool, device, event.time_msec, previous);
    }

    fn onTip(tablet: *Tablet, event: *wlr.Tablet.event.Tip) void {
        const tool = tablet.toolFor(event.tool) orelse return;
        const device = tablet.deviceFor(event.device);
        const down = event.state == .down;

        // A stroke that began as pointer emulation keeps emulating until it
        // ends, so dragging onto a tablet surface cannot split the stroke.
        if (tool.emulating) {
            if (!down) tool.emulating = false;
            tablet.pointerButton(event.time_msec, btn_left, down);
            return;
        }

        const cursor = tablet.input.cursor.object;
        const target = tablet.input.server.scene.surfaceAt(cursor.x, cursor.y);
        const native = target != null and device != null and
            target.?.surface.acceptsTabletV2(device.?.v2);
        if (!native) {
            if (down) {
                tool.emulating = true;
                tablet.pointerButton(event.time_msec, btn_left, true);
            } else {
                tool.v2.notifyUp();
            }
            return;
        }

        if (down) {
            tablet.clickToFocus();
            tool.v2.notifyDown();
            tool.v2.startImplicitGrab();
        } else {
            tool.v2.notifyUp();
        }
    }

    fn onToolButton(tablet: *Tablet, event: *wlr.Tablet.event.Button) void {
        const tool = tablet.toolFor(event.tool) orelse return;
        const cursor = tablet.input.cursor.object;
        const target = tablet.input.server.scene.surfaceAt(cursor.x, cursor.y);
        const device = tablet.deviceFor(event.device);
        if (!tool.emulating and target != null and device != null and
            target.?.surface.acceptsTabletV2(device.?.v2))
        {
            tool.v2.notifyButton(event.button, event.state);
            return;
        }
        // A stylus side button becomes a right/middle click, so it works
        // anywhere; anything else maps to a plain side button.
        const button: u32 = switch (event.button) {
            btn_stylus => btn_right,
            btn_stylus2 => btn_middle,
            else => btn_side,
        };
        tablet.pointerButton(event.time_msec, button, event.state == .pressed);
    }

    // Pads (ExpressKeys, rings, strips) are forwarded to the surface under the
    // cursor. shortcut: pads need *a* tablet for the enter pair and there is no
    // libinput device-group matching here, so with several tablets the pad is
    // announced against the first; revisit if a multi-tablet rig shows it.
    fn padFocus(tablet: *Tablet, pad: *Pad) void {
        const cursor = tablet.input.cursor.object;
        var surface: ?*wlr.Surface = null;
        if (tablet.devices.items.len > 0) {
            if (tablet.input.server.scene.surfaceAt(cursor.x, cursor.y)) |hit| {
                surface = hit.surface;
            }
            if (surface) |s| {
                if (!s.acceptsTabletV2(tablet.devices.items[0].v2)) surface = null;
            }
        }
        if (surface == pad.surface) return;
        if (pad.surface) |old| _ = pad.v2.notifyLeave(old);
        pad.setSurface(surface);
        if (surface) |s| _ = pad.v2.notifyEnter(tablet.devices.items[0].v2, s);
    }

    fn onPadButton(pad: *Pad, event: *wlr.TabletPad.event.Button) void {
        pad.tablet.padFocus(pad);
        if (pad.surface == null) return;
        _ = pad.v2.notifyMode(@intCast(event.group), event.mode, event.time_msec);
        pad.v2.notifyButton(@intCast(event.button), event.time_msec, event.state);
    }

    fn onPadRing(pad: *Pad, event: *wlr.TabletPad.event.Ring) void {
        pad.tablet.padFocus(pad);
        if (pad.surface == null) return;
        pad.v2.notifyRing(event.ring, event.position, event.source == .finger, event.time_msec);
    }

    fn onPadStrip(pad: *Pad, event: *wlr.TabletPad.event.Strip) void {
        pad.tablet.padFocus(pad);
        if (pad.surface == null) return;
        pad.v2.notifyStrip(event.strip, event.position, event.source == .finger, event.time_msec);
    }

    fn onDeviceDestroy(device: *Device, _: *wlr.InputDevice) void {
        const tablet = device.tablet;
        ffi.unlink(&device.destroy);
        removeFrom(Device, &tablet.devices, device);
        tablet.input.server.gpa.destroy(device);
    }

    fn onToolDestroy(tool: *Tool, _: *wlr.TabletTool) void {
        const tablet = tool.tablet;
        ffi.unlinkAll(tool);
        tool.object.data = null;
        removeFrom(Tool, &tablet.tools, tool);
        tablet.input.server.gpa.destroy(tool);
    }

    fn onToolSetCursor(tool: *Tool, event: *wlr.TabletV2TabletTool.event.SetCursor) void {
        const focused = tool.v2.focused_surface orelse return;
        // Same trust rule as the mouse path: only the focused surface's client
        // may set the cursor.
        if (focused.resource.getClient() != event.seat_client.client) return;
        tool.tablet.input.cursor.object.setSurface(event.surface, event.hotspot_x, event.hotspot_y);
    }

    fn onPadDestroy(pad: *Pad, _: *wlr.InputDevice) void {
        removeFrom(Pad, &pad.tablet.pads, pad);
        pad.deinit();
    }
};

fn removeFrom(comptime T: type, list: *std.ArrayList(*T), item: *T) void {
    if (std.mem.findScalar(*T, list.items, item)) |index| {
        _ = list.swapRemove(index);
    }
}

// Match wl_output_transform numbering (0..7): normal, 90, 180, 270, flipped + rotations.
fn transformPoint(transform: i32, x: f64, y: f64) [2]f64 {
    return switch (transform) {
        1 => .{ 1.0 - y, x },
        2 => .{ 1.0 - x, 1.0 - y },
        3 => .{ y, 1.0 - x },
        4 => .{ 1.0 - x, y },
        5 => .{ y, x },
        6 => .{ x, 1.0 - y },
        7 => .{ 1.0 - y, 1.0 - x },
        else => .{ x, y },
    };
}

fn transformVector(transform: i32, x: f64, y: f64) [2]f64 {
    return switch (transform) {
        1 => .{ -y, x },
        2 => .{ -x, -y },
        3 => .{ y, -x },
        4 => .{ -x, y },
        5 => .{ y, x },
        6 => .{ x, -y },
        7 => .{ -y, -x },
        else => .{ x, y },
    };
}

const Device = struct {
    tablet: *Tablet,
    object: *wlr.InputDevice,
    v2: *wlr.TabletV2Tablet,
    destroy: wl.Listener(*wlr.InputDevice) = ffi.bind(Device, "destroy", Tablet.onDeviceDestroy),
};

const Tool = struct {
    tablet: *Tablet,
    object: *wlr.TabletTool,
    v2: *wlr.TabletV2TabletTool,
    x: f64 = 0,
    y: f64 = 0,
    tilt_x: f64 = 0,
    tilt_y: f64 = 0,
    emulating: bool = false,
    destroy: wl.Listener(*wlr.TabletTool) = ffi.bind(Tool, "destroy", Tablet.onToolDestroy),
    set_cursor: wl.Listener(*wlr.TabletV2TabletTool.event.SetCursor) =
        ffi.bind(Tool, "set_cursor", Tablet.onToolSetCursor),
};

const Pad = struct {
    tablet: *Tablet,
    v2: *wlr.TabletV2TabletPad,
    surface: ?*wlr.Surface = null,
    surface_destroy: wl.Listener(*wlr.Surface) =
        ffi.bind(Pad, "surface_destroy", onSurfaceDestroy),
    button: wl.Listener(*wlr.TabletPad.event.Button) =
        ffi.bind(Pad, "button", Tablet.onPadButton),
    ring: wl.Listener(*wlr.TabletPad.event.Ring) =
        ffi.bind(Pad, "ring", Tablet.onPadRing),
    strip: wl.Listener(*wlr.TabletPad.event.Strip) =
        ffi.bind(Pad, "strip", Tablet.onPadStrip),
    destroy: wl.Listener(*wlr.InputDevice) = ffi.bind(Pad, "destroy", Tablet.onPadDestroy),

    fn setSurface(pad: *Pad, surface: ?*wlr.Surface) void {
        ffi.unlink(&pad.surface_destroy);
        pad.surface = surface;
        if (surface) |target| target.events.destroy.add(&pad.surface_destroy);
    }

    fn onSurfaceDestroy(pad: *Pad, _: *wlr.Surface) void {
        pad.setSurface(null);
    }

    fn deinit(pad: *Pad) void {
        pad.surface = null;
        ffi.unlinkAll(pad);
        pad.tablet.input.server.gpa.destroy(pad);
    }
};

test "lifetime: tablet pad drops surface watches on refocus, destroy and shutdown" {
    const gpa = std.testing.allocator;
    var server: @import("../server.zig").Server = undefined;
    server.gpa = gpa;
    var input: Input = undefined;
    input.server = &server;
    var first: wlr.Surface = undefined;
    var second: wlr.Surface = undefined;
    first.events.destroy.init();
    second.events.destroy.init();
    var tablet: Tablet = .{ .input = &input, .manager = undefined };
    {
        defer tablet.deinit();
        try tablet.devices.ensureUnusedCapacity(gpa, 1);
        try tablet.tools.ensureUnusedCapacity(gpa, 1);
        try tablet.pads.ensureUnusedCapacity(gpa, 1);
        const pad = try gpa.create(Pad);
        pad.* = .{ .tablet = &tablet, .v2 = undefined };
        tablet.pads.appendAssumeCapacity(pad);

        pad.setSurface(&first);
        pad.setSurface(&second);
        try std.testing.expect(first.events.destroy.listener_list.empty());
        second.events.destroy.emit(&second);
        try std.testing.expect(pad.surface == null);
        try std.testing.expect(second.events.destroy.listener_list.empty());
        pad.setSurface(&first);
    }
    try std.testing.expect(first.events.destroy.listener_list.empty());
}

test "lifetime: tablet transforms match wl_output_transform numbering" {
    const x: f64 = 0.25;
    const y: f64 = 0.75;
    const expected_points = [8][2]f64{
        .{ 0.25, 0.75 },
        .{ 0.25, 0.25 },
        .{ 0.75, 0.25 },
        .{ 0.75, 0.75 },
        .{ 0.75, 0.75 },
        .{ 0.75, 0.25 },
        .{ 0.25, 0.25 },
        .{ 0.25, 0.75 },
    };
    const expected_vectors = [8][2]f64{
        .{ 0.25, 0.75 },
        .{ -0.75, 0.25 },
        .{ -0.25, -0.75 },
        .{ 0.75, -0.25 },
        .{ -0.25, 0.75 },
        .{ 0.75, 0.25 },
        .{ 0.25, -0.75 },
        .{ -0.75, -0.25 },
    };
    for (0..8) |t| {
        const code: i32 = @intCast(t);
        try std.testing.expectEqual(expected_points[t], transformPoint(code, x, y));
        try std.testing.expectEqual(expected_vectors[t], transformVector(code, x, y));
    }
}
