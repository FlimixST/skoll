const std = @import("std");
const fx = @import("../ffi/scene_fx.zig");
const schema = @import("../config/schema.zig");
const Box = @import("../wm/types.zig").Box;
const c = fx.c;
const timing = @import("timing.zig");
pub const Curve = schema.Curve;
pub const Style = schema.Style;
pub const fromTimespec = timing.fromTimespec;
pub const monotonic = timing.monotonic;
pub const progress = timing.progress;
pub const ease = timing.ease;

const Rgba = packed struct(u32) { a: u8, b: u8, g: u8, r: u8 };

// Unpack 0xRRGGBBAA into the premultiplied float[4] the scene setters take.
pub fn color(rgba: u32) [4]f32 {
    const ch: Rgba = @fromBackingInt(rgba);
    const a: f32 = @as(f32, @floatFromInt(ch.a)) / 255.0;
    const rgb: @Vector(3, f32) = .{
        @floatFromInt(ch.r),
        @floatFromInt(ch.g),
        @floatFromInt(ch.b),
    };
    const premul = (rgb / @as(@Vector(3, f32), @splat(255.0))) * @as(@Vector(3, f32), @splat(a));
    return .{ premul[0], premul[1], premul[2], a };
}

pub fn fade(rgba: [4]f32, amount: f32) [4]f32 {
    const v: @Vector(4, f32) = rgba;
    return v * @as(@Vector(4, f32), @splat(amount));
}

pub fn corners(tl: i32, tr: i32, br: i32, bl: i32) c.struct_fx_corner_radii {
    return .{
        .top_left = clampRadius(tl),
        .top_right = clampRadius(tr),
        .bottom_right = clampRadius(br),
        .bottom_left = clampRadius(bl),
    };
}

pub fn cornersAll(radius: i32) c.struct_fx_corner_radii {
    return corners(radius, radius, radius, radius);
}

fn clampRadius(radius: i32) u16 {
    if (radius <= 0) return 0;
    return @intCast(@min(radius, std.math.maxInt(u16)));
}

pub fn scaledCorners(radii: c.struct_fx_corner_radii, scale: f64) c.struct_fx_corner_radii {
    const v: @Vector(4, f64) = .{
        @floatFromInt(radii.top_left),
        @floatFromInt(radii.top_right),
        @floatFromInt(radii.bottom_right),
        @floatFromInt(radii.bottom_left),
    };
    const s: @Vector(4, i32) = @intFromFloat(@round(v * @as(@Vector(4, f64), @splat(scale))));
    return corners(s[0], s[1], s[2], s[3]);
}

pub fn clippedRegion(area: Box, radii: c.struct_fx_corner_radii) c.struct_clipped_region {
    return .{
        .area = area.to(c.struct_wlr_box),
        .corners = radii,
    };
}

pub fn scaledClip(clip: c.struct_clipped_region, scale: f64) c.struct_clipped_region {
    return clippedRegion(Box.from(clip.area).scaled(scale, null), scaledCorners(clip.corners, scale));
}
