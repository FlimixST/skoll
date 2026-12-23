const std = @import("std");
const Box = @import("types.zig").Box;

pub const Edge = enum {
    none,
    top,
    bottom,
    left,
    right,
};

pub const Margins = struct {
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,
    left: i32 = 0,
};

pub fn shrink(usable: Box, edge: Edge, zone: i32, margins: Margins) Box {
    var result = usable;
    switch (edge) {
        .none => return result,
        .top => {
            const reserved = zone + margins.top;
            result.y += reserved;
            result.height -= reserved;
        },
        .bottom => result.height -= zone + margins.bottom,
        .left => {
            const reserved = zone + margins.left;
            result.x += reserved;
            result.width -= reserved;
        },
        .right => result.width -= zone + margins.right,
    }
    if (result.width < 0) result.width = 0;
    if (result.height < 0) result.height = 0;
    return result;
}

test "exclusive zones reserve each edge and clamp at zero" {
    const full: Box = .{ .width = 1920, .height = 1080 };
    const top = shrink(full, .top, 30, .{ .top = 5 });
    try std.testing.expectEqual(@as(i32, 0), top.x);
    try std.testing.expectEqual(@as(i32, 35), top.y);
    try std.testing.expectEqual(@as(i32, 1920), top.width);
    try std.testing.expectEqual(@as(i32, 1045), top.height);

    const bottom = shrink(full, .bottom, 40, .{ .bottom = 2 });
    try std.testing.expectEqual(@as(i32, 0), bottom.y);
    try std.testing.expectEqual(@as(i32, 1038), bottom.height);

    const left = shrink(full, .left, 60, .{ .left = 4 });
    try std.testing.expectEqual(@as(i32, 64), left.x);
    try std.testing.expectEqual(@as(i32, 1856), left.width);
    try std.testing.expectEqual(@as(i32, 1080), left.height);

    const right = shrink(full, .right, 20, .{ .right = 3 });
    try std.testing.expectEqual(@as(i32, 0), right.x);
    try std.testing.expectEqual(@as(i32, 1897), right.width);

    const clamped = shrink(.{ .width = 10, .height = 10 }, .top, 50, .{});
    try std.testing.expectEqual(@as(i32, 50), clamped.y);
    try std.testing.expectEqual(@as(i32, 0), clamped.height);
    try std.testing.expectEqual(@as(i32, 0), shrink(.{ .width = 4 }, .left, 9, .{}).width);
}
