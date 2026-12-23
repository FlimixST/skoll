const std = @import("std");
const types = @import("../wm/types.zig");
const ViewRef = types.ViewRef;
const Box = types.Box;

pub const Point = struct { x: f64, y: f64 };
pub const Button = struct { pointer_id: u64, code: u32 };
pub const Action = enum { move, resize };
// The corner a float resize drags: the grabbed side on each axis.
pub const Edges = packed struct { left: bool = false, top: bool = false };
pub const Limits = struct {
    min_width: i32 = 1,
    min_height: i32 = 1,
    max_width: i32 = 0,
    max_height: i32 = 0,
};
pub const Drag = struct {
    generation: u64,
    view: ViewRef,
    offset: Point,
    action: Action = .move,
    // Non-null for a floating move/resize: the box as it was when the drag
    // began. Tiled drags leave it null and reflow through the policy instead.
    float_box: ?Box = null,
    edges: Edges = .{},
};

// A floating move tracks the pointer from the grab offset, so the sub-pixel
// motion between events accumulates instead of being truncated away.
pub fn moveBox(start: Box, cursor: Point, offset: Point) Box {
    return .{
        .x = types.clampCoord(cursor.x - offset.x),
        .y = types.clampCoord(cursor.y - offset.y),
        .width = start.width,
        .height = start.height,
    };
}

// A floating resize moves the grabbed corner by the pointer delta from the
// grab point and keeps the opposite corner fixed.
pub fn resizeBox(
    start: Box,
    cursor: Point,
    offset: Point,
    edges: Edges,
    limits: Limits,
) Box {
    const right = start.x + start.width;
    const bottom = start.y + start.height;
    const dx = types.clampCoord(cursor.x - (@as(f64, @floatFromInt(start.x)) + offset.x));
    const dy = types.clampCoord(cursor.y - (@as(f64, @floatFromInt(start.y)) + offset.y));
    var box = start;
    if (edges.left) {
        box.width = clampDimension(start.width - dx, limits.min_width, limits.max_width);
        box.x = right - box.width;
    } else {
        box.width = clampDimension(start.width + dx, limits.min_width, limits.max_width);
    }
    if (edges.top) {
        box.height = clampDimension(start.height - dy, limits.min_height, limits.max_height);
        box.y = bottom - box.height;
    } else {
        box.height = clampDimension(start.height + dy, limits.min_height, limits.max_height);
    }
    return box;
}

fn clampDimension(value: i32, min_size: i32, max_size: i32) i32 {
    const low = @max(1, min_size);
    var clamped = @max(low, value);
    if (max_size > 0) clamped = @min(clamped, @max(low, max_size));
    return clamped;
}

pub const Tracker = struct {
    generation: u64 = 1,
    active: ?Drag = null,
    pending: ?struct { button: Button, generation: u64 } = null,

    pub fn begin(tracker: *Tracker, button: Button, view: ViewRef, offset: Point) bool {
        return tracker.beginAction(button, view, offset, .move);
    }

    pub fn beginAction(
        tracker: *Tracker,
        button: Button,
        view: ViewRef,
        offset: Point,
        action: Action,
    ) bool {
        if (tracker.pending != null) return false;
        const generation = tracker.generation;
        tracker.active = .{
            .generation = generation,
            .view = view,
            .offset = offset,
            .action = action,
        };
        tracker.pending = .{ .button = button, .generation = generation };
        return true;
    }

    pub fn beginFloat(
        tracker: *Tracker,
        button: Button,
        view: ViewRef,
        offset: Point,
        action: Action,
        box: Box,
        edges: Edges,
    ) bool {
        if (!tracker.beginAction(button, view, offset, action)) return false;
        tracker.active.?.float_box = box;
        tracker.active.?.edges = edges;
        return true;
    }

    pub fn release(
        tracker: *Tracker,
        button: Button,
    ) union(enum) { forward, stale, drop: ViewRef } {
        const pending = tracker.pending orelse return .forward;
        if (!std.meta.eql(pending.button, button)) return .forward;
        tracker.pending = null;
        const drag = tracker.active orelse return .stale;
        if (drag.generation != pending.generation) return .stale;
        return .{ .drop = drag.view };
    }

    pub fn forgetPointer(tracker: *Tracker, pointer_id: u64) bool {
        const pending = tracker.pending orelse return false;
        if (pending.button.pointer_id != pointer_id) return false;
        tracker.pending = null;
        return tracker.active != null;
    }

    pub fn cancel(tracker: *Tracker) void {
        if (tracker.active == null) return;
        tracker.generation += 1;
        tracker.active = null;
    }
};

test "release after unmap cannot drop a remapped view or finish another grab" {
    const view: ViewRef = .{ .id = 3 };
    const remapped: ViewRef = .{ .id = view.id, .generation = 2 };
    const left: Button = .{ .pointer_id = 7, .code = 0x110 };
    var tracker: Tracker = .{};
    try std.testing.expect(tracker.begin(left, view, .{ .x = 0, .y = 0 }));
    const old = tracker.active.?.generation;
    tracker.cancel();
    try std.testing.expect(!tracker.begin(left, remapped, .{ .x = 0, .y = 0 }));
    try std.testing.expect(tracker.release(left) == .stale);
    try std.testing.expect(tracker.begin(left, remapped, .{ .x = 0, .y = 0 }));
    try std.testing.expect(old != tracker.active.?.generation);
    try std.testing.expect(tracker.release(.{ .pointer_id = 9, .code = left.code }) == .forward);
    try std.testing.expectEqual(remapped, tracker.release(left).drop);
    tracker.cancel();
}

test "a float move follows the pointer from the grab offset" {
    const start: Box = .{ .x = 100, .y = 50, .width = 400, .height = 300 };
    const moved = moveBox(start, .{ .x = 150, .y = 80 }, .{ .x = 20, .y = 10 });
    try std.testing.expectEqual(@as(i32, 130), moved.x);
    try std.testing.expectEqual(@as(i32, 70), moved.y);
    try std.testing.expectEqual(@as(i32, 400), moved.width);
    try std.testing.expectEqual(@as(i32, 300), moved.height);
}

test "a float resize drags from the grab point and clamps to limits" {
    const start: Box = .{ .x = 100, .y = 50, .width = 400, .height = 300 };
    const limits: Limits = .{
        .min_width = 100,
        .min_height = 80,
        .max_width = 450,
        .max_height = 340,
    };

    // Grabbing inside the window without moving must not snap the corner to the cursor.
    const tl_offset: Point = .{ .x = 80, .y = 60 };
    const unchanged = resizeBox(
        start,
        .{ .x = 180, .y = 110 },
        tl_offset,
        .{ .left = true, .top = true },
        limits,
    );
    try std.testing.expectEqual(start, unchanged);

    // Top-left dragged inward from the grab point: the bottom-right corner stays put.
    const tl = resizeBox(
        start,
        .{ .x = 230, .y = 150 },
        tl_offset,
        .{ .left = true, .top = true },
        limits,
    );
    try std.testing.expectEqual(@as(i32, 150), tl.x);
    try std.testing.expectEqual(@as(i32, 90), tl.y);
    try std.testing.expectEqual(@as(i32, 350), tl.width);
    try std.testing.expectEqual(@as(i32, 260), tl.height);

    // Bottom-right dragged back past the minimums: the size clamps, the origin does not.
    const br = resizeBox(
        start,
        .{ .x = 100, .y = 50 },
        .{ .x = 350, .y = 260 },
        .{ .left = false, .top = false },
        limits,
    );
    try std.testing.expectEqual(@as(i32, 100), br.x);
    try std.testing.expectEqual(@as(i32, 50), br.y);
    try std.testing.expectEqual(@as(i32, 100), br.width);
    try std.testing.expectEqual(@as(i32, 80), br.height);

    // Top-left dragged outward past the maximums: the size clamps, bottom-right stays put.
    const max_tl = resizeBox(
        start,
        .{ .x = 0, .y = 0 },
        .{ .x = 50, .y = 40 },
        .{ .left = true, .top = true },
        limits,
    );
    try std.testing.expectEqual(@as(i32, 50), max_tl.x);
    try std.testing.expectEqual(@as(i32, 10), max_tl.y);
    try std.testing.expectEqual(@as(i32, 450), max_tl.width);
    try std.testing.expectEqual(@as(i32, 340), max_tl.height);
}
