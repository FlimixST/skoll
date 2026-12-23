const std = @import("std");
const types = @import("types.zig");
const Box = types.Box;

pub const SizeLimits = struct {
    min_width: i32 = 0,
    min_height: i32 = 0,
    max_width: i32 = 0,
    max_height: i32 = 0,
};

pub fn defaultFloatBox(area: Box) Box {
    if (!area.hasArea()) return .{};
    return centered(area, @max(1, @divTrunc(area.width * 7, 10)), @max(1, @divTrunc(area.height * 7, 10)));
}

/// Float toplevels the client places itself: transients/dialogs, and anything
/// pinned to one size (it would only refuse its tile anyway).
pub fn autoFloat(min_w: i32, max_w: i32, min_h: i32, max_h: i32, has_parent: bool) bool {
    const fixed = max_w > 0 and max_w == min_w and max_h > 0 and max_h == min_h;
    return has_parent or fixed;
}

/// Window-rule placement: a rule size is clamped to the client's min/max and the
/// usable area; a rule position (x/y, -1 = unset) wins over centering.
pub fn box(area: Box, width: i32, height: i32, x: i32, y: i32, limits: SizeLimits) Box {
    if (!area.hasArea()) return .{};
    var placed_width: i32 = @max(1, @divTrunc(area.width * 7, 10));
    var placed_height: i32 = @max(1, @divTrunc(area.height * 7, 10));
    if (width > 0) {
        placed_width = clampSize(width, limits.min_width, limits.max_width, area.width);
        placed_height = clampSize(height, limits.min_height, limits.max_height, area.height);
    }
    if (x >= 0) {
        return .{
            .x = std.math.clamp(area.x + x, area.x, @max(area.x, area.x + area.width - placed_width)),
            .y = std.math.clamp(area.y + y, area.y, @max(area.y, area.y + area.height - placed_height)),
            .width = placed_width,
            .height = placed_height,
        };
    }
    return centered(area, placed_width, placed_height);
}

fn clampSize(value: i32, min: i32, max: i32, area: i32) i32 {
    const high = @max(if (max > 0) @min(max, area) else area, 1);
    const low = std.math.clamp(min, 1, high);
    return std.math.clamp(value, low, high);
}

fn centered(area: Box, width: i32, height: i32) Box {
    return .{
        .x = area.x + @divTrunc(area.width - width, 2),
        .y = area.y + @divTrunc(area.height - height, 2),
        .width = width,
        .height = height,
    };
}

test "a rule size is clamped to the client limits and the area, then centered" {
    const area: Box = .{ .width = 1000, .height = 800 };
    const limits: SizeLimits = .{ .min_width = 200, .min_height = 300, .max_width = 800 };
    const placed = box(area, 5000, 100, -1, -1, limits);
    try std.testing.expectEqual(@as(i32, 800), placed.width);
    try std.testing.expectEqual(@as(i32, 300), placed.height);
    try std.testing.expectEqual(@as(i32, 100), placed.x);
    try std.testing.expectEqual(@as(i32, 250), placed.y);
}

test "a rule position wins over centering and stays inside the area" {
    const area: Box = .{ .x = 10, .y = 20, .width = 1000, .height = 800 };
    const placed = box(area, 400, 300, 900, 5, .{});
    try std.testing.expectEqual(@as(i32, 610), placed.x);
    try std.testing.expectEqual(@as(i32, 25), placed.y);
}

test "auto float covers parents and fixed-size toplevels only" {
    try std.testing.expect(autoFloat(0, 0, 0, 0, true));
    try std.testing.expect(autoFloat(400, 400, 300, 300, false));
    try std.testing.expect(!autoFloat(400, 800, 300, 600, false));
    try std.testing.expect(!autoFloat(0, 0, 0, 0, false));
}
