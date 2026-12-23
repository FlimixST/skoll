const std = @import("std");

// Default easing: the Material emphasized decelerate curve.
pub const Curve = struct {
    x1: f64 = 0.05,
    y1: f64 = 0.7,
    x2: f64 = 0.1,
    y2: f64 = 1.0,
};

pub fn fromTimespec(now: std.c.timespec) i64 {
    return @as(i64, @intCast(now.sec)) * 1_000_000_000 + @as(i64, @intCast(now.nsec));
}

pub fn monotonic() i64 {
    var now: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &now) != 0) return 0;
    return fromTimespec(now);
}

// Absolute timeline: start and duration are stored, each frame derives progress.
pub fn progress(start: i64, duration_ms: i32, now: i64) f64 {
    if (duration_ms <= 0) return 1;
    const elapsed = @max(0, now - start);
    const total = @as(i64, duration_ms) * 1_000_000;
    return @min(1.0, @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(total)));
}

fn bezier(t: f64, p1: f64, p2: f64) f64 {
    const u = 1.0 - t;
    return 3.0 * u * u * t * p1 + 3.0 * u * t * t * p2 + t * t * t;
}

// Bisection solves x(t) = x to 1e-5 in 24 steps, plenty for frame-rate animation values.
pub fn ease(curve: anytype, x: f64) f64 {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    var lo: f64 = 0;
    var hi: f64 = 1;
    var t = x;
    for (0..24) |_| {
        const v = bezier(t, curve.x1, curve.x2);
        if (@abs(v - x) < 1e-5) break;
        if (v < x) lo = t else hi = t;
        t = 0.5 * (lo + hi);
    }
    return bezier(t, curve.y1, curve.y2);
}

test "absolute timeline clamps around its endpoints" {
    try std.testing.expectEqual(@as(f64, 0), progress(1_000, 200, 1_000));
    try std.testing.expectEqual(@as(f64, 0.5), progress(0, 200, 100_000_000));
    try std.testing.expectEqual(@as(f64, 1), progress(1_000, 200, 999_000_000));
    try std.testing.expectEqual(@as(f64, 1), progress(1_000, 0, 1_000));
}

test "ease keeps its endpoints and leans forward" {
    const curve: Curve = .{};
    try std.testing.expectEqual(@as(f64, 0), ease(curve, 0));
    try std.testing.expectEqual(@as(f64, 1), ease(curve, 1));
    const mid = ease(curve, 0.5);
    try std.testing.expect(mid > 0.5 and mid < 1);
}
