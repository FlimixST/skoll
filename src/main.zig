const std = @import("std");
const Server = @import("server.zig").Server;

pub fn main(init: std.process.Init) !void {
    var server: Server = undefined;
    try server.init(init);
    defer server.deinit();
    try server.run();
}

test {
    _ = @import("input/tablet.zig");
    _ = @import("shell/toplevel_drag.zig");
    _ = @import("shell/view.zig");
}
