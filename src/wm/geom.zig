const std = @import("std");

pub const Point = struct {
    x: i32 = 0,
    y: i32 = 0,
};

pub fn clampCoord(value: f64) i32 {
    return @intFromFloat(std.math.clamp(value, -1_000_000, 1_000_000));
}

pub const Box = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,

    pub fn from(other: anytype) Box {
        return .{ .x = other.x, .y = other.y, .width = other.width, .height = other.height };
    }

    pub fn to(box: Box, comptime T: type) T {
        return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    }

    pub fn scaled(box: Box, scale: f64, min_size: ?i32) Box {
        const v: @Vector(4, f64) = .{
            @floatFromInt(box.x),
            @floatFromInt(box.y),
            @floatFromInt(box.width),
            @floatFromInt(box.height),
        };
        const r: @Vector(4, i32) = @intFromFloat(
            @round(v * @as(@Vector(4, f64), @splat(scale))),
        );
        return .{
            .x = r[0],
            .y = r[1],
            .width = if (min_size) |min| @max(min, r[2]) else r[2],
            .height = if (min_size) |min| @max(min, r[3]) else r[3],
        };
    }

    pub fn contains(box: Box, x: f64, y: f64) bool {
        const left: f64 = @floatFromInt(box.x);
        const top: f64 = @floatFromInt(box.y);
        const width: f64 = @floatFromInt(box.width);
        const height: f64 = @floatFromInt(box.height);
        return x >= left and x < left + width and y >= top and y < top + height;
    }

    pub fn hasArea(box: Box) bool {
        return box.width > 0 and box.height > 0;
    }
};

test "box helpers convert, scale and hit test" {
    const Foreign = struct { x: i32, y: i32, width: i32, height: i32 };
    const box = Box.from(Foreign{ .x = 8, .y = 4, .width = 40, .height = 60 });
    try std.testing.expectEqual(
        Foreign{ .x = 8, .y = 4, .width = 40, .height = 60 },
        box.to(Foreign),
    );
    try std.testing.expectEqual(
        Box{ .x = 4, .y = 2, .width = 20, .height = 30 },
        box.scaled(0.5, null),
    );
    try std.testing.expectEqual(
        Box{ .x = 0, .y = 0, .width = 1, .height = 1 },
        (Box{ .width = 1, .height = 1 }).scaled(0.1, 1),
    );
    try std.testing.expect(box.contains(8, 4));
    try std.testing.expect(!box.contains(48, 64));
}
