const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const wl = ffi.wl;
const schema = @import("../config/schema.zig");
const actions = @import("../wm/actions.zig");

pub const Keybinds = struct {
    server: *Server = undefined,
    repeat_timer: ?*wl.EventSource = null,
    repeat_bind: schema.Bind = .{},
    repeat_keycode: u32 = 0,
    tap_pending: bool = false,
    tap_keycode: u32 = 0,
    tap_bind: schema.Bind = .{},
    tap_dirty: bool = false,
    held_keys: std.bit_set.Static(768) = .empty,

    pub fn init(self: *Keybinds, server: *Server) void {
        self.* = .{ .server = server };
    }

    pub fn deinit(self: *Keybinds) void {
        if (self.repeat_timer) |timer| timer.remove();
        self.repeat_timer = null;
        self.repeat_keycode = 0;
        self.tap_pending = false;
        self.tap_dirty = false;
    }

    pub fn cancelPending(self: *Keybinds) void {
        self.stopRepeat();
        self.tap_pending = false;
        self.tap_dirty = false;
    }

    pub fn onKeyboardDetached(self: *Keybinds) void {
        self.cancelPending();
        self.server.protocols.hotkeys.onKeyboardDetached();
        self.held_keys = .empty;
    }

    pub fn startRepeat(self: *Keybinds, bind: *const schema.Bind, keycode: u32) void {
        if (self.repeat_timer == null) {
            self.repeat_timer = self.server.display.getEventLoop().addTimer(
                *Keybinds,
                onRepeat,
                self,
            ) catch return;
        }
        self.repeat_bind = bind.*;
        self.repeat_keycode = keycode;
        const delay = @max(self.server.config.repeat_delay, 1);
        self.repeat_timer.?.timerUpdate(@intCast(delay)) catch {};
    }

    pub fn stopRepeat(self: *Keybinds) void {
        if (self.repeat_timer) |timer| timer.timerUpdate(0) catch {};
        self.repeat_keycode = 0;
    }

    fn onRepeat(self: *Keybinds) c_int {
        if (self.repeat_keycode == 0) return 0;
        actions.execute(self.server, self.repeat_bind.action, self.repeat_bind.arg);
        const rate = @max(self.server.config.repeat_rate, 1);
        if (self.repeat_timer) |timer| {
            timer.timerUpdate(@intCast(@divTrunc(1000, rate))) catch {};
        }
        return 0;
    }
};
