const geom = @import("geom.zig");

pub const ViewRef = struct {
    id: u64,
    generation: u64 = 1,

    pub fn eql(self: ViewRef, other: ViewRef) bool {
        return self.id == other.id and self.generation == other.generation;
    }
};

pub const Mode = enum { tiled, floating, fullscreen };

pub const Box = geom.Box;
pub const clampCoord = geom.clampCoord;
