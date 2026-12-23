const std = @import("std");
const Box = @import("../wm/types.zig").Box;

pub const Position = struct { x: i32, y: i32 };
pub const Mode = enum { tiled, floating, fullscreen, override_redirect };

pub const Pose = struct {
    visual_box: Box,
    content_clip: Box,
};

pub fn derive(assigned_box: Box, committed_box: Box, mode: Mode, border: i32, lift: ?Position) Pose {
    var visual_box = assigned_box;
    var content_clip: Box = undefined;
    switch (mode) {
        .tiled => content_clip = clipOnto(visual_box, committed_box),
        .floating => {
            if (committed_box.hasArea()) {
                const pad = 2 * @max(0, border);
                visual_box.width = committed_box.width + pad;
                visual_box.height = committed_box.height + pad;
                content_clip = .{
                    .x = committed_box.x,
                    .y = committed_box.y,
                    .width = committed_box.width,
                    .height = committed_box.height,
                };
            } else {
                content_clip = .{ .width = visual_box.width, .height = visual_box.height };
            }
        },
        .fullscreen => content_clip = .{ .width = visual_box.width, .height = visual_box.height },
        .override_redirect => {
            // The committed box carries the absolute X11 position; the clip is
            // relative to the window's own tree.
            visual_box = committed_box;
            content_clip = .{ .width = committed_box.width, .height = committed_box.height };
        },
    }
    if (lift) |position| {
        visual_box.x = position.x;
        visual_box.y = position.y;
    }
    return .{ .visual_box = visual_box, .content_clip = content_clip };
}

fn clipOnto(visual_box: Box, committed_box: Box) Box {
    return .{
        .x = committed_box.x,
        .y = committed_box.y,
        .width = @min(visual_box.width, committed_box.width),
        .height = @min(visual_box.height, committed_box.height),
    };
}

// Shrink a tile onto the content the client actually committed, keeping the
// border, and center the shortfall. A client that fills the tile is unchanged.
pub fn fitContent(tile: Box, content_w: i32, content_h: i32, bw: i32) Box {
    var box = tile;
    if (content_w > 0) box.width = std.math.clamp(content_w + 2 * bw, 0, tile.width);
    if (content_h > 0) box.height = std.math.clamp(content_h + 2 * bw, 0, tile.height);
    box.x += @divTrunc(tile.width - box.width, 2);
    box.y += @divTrunc(tile.height - box.height, 2);
    return box;
}

test "a dragged target, client geometry and pixel clip do not overwrite each other" {
    const assigned: Box = .{ .x = 644, .width = 636, .height = 720 };
    const committed: Box = .{ .x = 12, .y = 7, .width = 720, .height = 480 };
    const pose = derive(assigned, committed, .tiled, 0, .{ .x = 24, .y = 32 });
    try std.testing.expectEqual(
        Box{ .x = 24, .y = 32, .width = 636, .height = 720 },
        pose.visual_box,
    );
    try std.testing.expectEqual(
        Box{ .x = 12, .y = 7, .width = 636, .height = 480 },
        pose.content_clip,
    );
    try std.testing.expectEqual(assigned, derive(assigned, committed, .tiled, 0, null).visual_box);
}

test "floating keeps the client size plus border and falls back before a commit" {
    const assigned: Box = .{ .x = 100, .y = 80, .width = 500, .height = 400 };
    const committed: Box = .{ .x = 4, .y = 6, .width = 480, .height = 360 };
    const pose = derive(assigned, committed, .floating, 2, null);
    try std.testing.expectEqual(
        Box{ .x = 100, .y = 80, .width = 484, .height = 364 },
        pose.visual_box,
    );
    try std.testing.expectEqual(
        Box{ .x = 4, .y = 6, .width = 480, .height = 360 },
        pose.content_clip,
    );
    const early = derive(assigned, .{}, .floating, 2, null);
    try std.testing.expectEqual(assigned, early.visual_box);
    try std.testing.expectEqual(Box{ .width = 500, .height = 400 }, early.content_clip);
}

test "fullscreen uses the whole output box without a border inset" {
    const assigned: Box = .{ .x = 1280, .width = 1920, .height = 1080 };
    const committed: Box = .{ .width = 800, .height = 600 };
    const pose = derive(assigned, committed, .fullscreen, 0, null);
    try std.testing.expectEqual(assigned, pose.visual_box);
    try std.testing.expectEqual(
        Box{ .width = 1920, .height = 1080 },
        pose.content_clip,
    );
}

test "override-redirect content stays at the window origin while it moves" {
    const committed: Box = .{ .x = 500, .y = 300, .width = 200, .height = 100 };
    const pose = derive(.{}, committed, .override_redirect, 0, null);
    try std.testing.expectEqual(committed, pose.visual_box);
    try std.testing.expectEqual(Box{ .width = 200, .height = 100 }, pose.content_clip);
}

test "fit_content shrinks and centers an under-filled tile" {
    const tile: Box = .{ .width = 1000, .height = 800 };
    try std.testing.expectEqual(
        Box{ .x = 298, .y = 248, .width = 404, .height = 304 },
        fitContent(tile, 400, 300, 2),
    );
    try std.testing.expectEqual(tile, fitContent(tile, 996, 796, 2));
    try std.testing.expectEqual(tile, fitContent(tile, 5000, 5000, 2));
    try std.testing.expectEqual(tile, fitContent(tile, 0, 0, 2));
    try std.testing.expectEqual(
        Box{ .x = 2120, .y = 250, .width = 200, .height = 100 },
        fitContent(.{ .x = 1920, .y = 100, .width = 600, .height = 400 }, 200, 100, 0),
    );
}
