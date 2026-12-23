const std = @import("std");
const wl = @import("ffi/wlroots.zig").wl;

pub const Item = struct {
    next: ?*Item = null,
    destroy: *const fn (std.mem.Allocator, *Item) void,

    pub fn init(comptime Owner: type, comptime member: []const u8) Item {
        return .{ .destroy = struct {
            fn reclaim(gpa: std.mem.Allocator, item: *Item) void {
                const owner: *Owner = @fieldParentPtr(member, item);
                gpa.destroy(owner);
            }
        }.reclaim };
    }
};

pub const Queue = struct {
    gpa: std.mem.Allocator,
    loop: *wl.EventLoop,
    pending: ?*Item = null,
    idle: ?*wl.EventSource = null,

    pub fn retire(queue: *Queue, item: *Item) void {
        item.next = queue.pending;
        queue.pending = item;
        if (queue.idle != null) return;
        queue.idle = queue.loop.addIdle(*Queue, onIdle, queue) catch {
            std.log.err(
                "cannot schedule listener reclamation; retaining objects until teardown",
                .{},
            );
            return;
        };
    }

    pub fn deinit(queue: *Queue) void {
        if (queue.idle) |source| source.remove();
        onIdle(queue);
    }

    fn onIdle(queue: *Queue) void {
        queue.idle = null;
        while (queue.pending) |item| {
            queue.pending = item.next;
            item.destroy(queue.gpa, item);
        }
    }
};
