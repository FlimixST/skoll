const std = @import("std");
pub const wlr = @import("wlroots");
pub const wl = @import("wayland").server.wl;
pub const xkb = @import("xkbcommon");

pub extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

fn ListenerEvent(comptime handler: anytype) type {
    const info = @typeInfo(@TypeOf(handler)).@"fn";
    return switch (info.param_types.len) {
        1 => void,
        2 => info.param_types[1].?,
        else => @compileError("listener handler must take (*Owner) or (*Owner, Event)"),
    };
}

pub fn bind(
    comptime Owner: type,
    comptime field: []const u8,
    comptime handler: anytype,
) wl.Listener(ListenerEvent(handler)) {
    const info = @typeInfo(@TypeOf(handler)).@"fn";
    comptime std.debug.assert(info.param_types[0] == *Owner);
    const Event = ListenerEvent(handler);
    const L = wl.Listener(Event);
    const notify = if (Event == void)
        struct {
            fn call(hook: *L) void {
                const owner: *Owner = @fieldParentPtr(field, hook);
                handler(owner);
            }
        }.call
    else
        struct {
            fn call(hook: *L, data: Event) void {
                const owner: *Owner = @fieldParentPtr(field, hook);
                handler(owner, data);
            }
        }.call;
    var result = L.init(notify);
    result.link = .{ .prev = null, .next = null };
    return result;
}

fn isListener(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and
        @hasField(T, "link") and @FieldType(T, "link") == wl.list.Link and
        @hasField(T, "notify");
}

pub fn unlinkAll(self: anytype) void {
    const ptr_info = @typeInfo(@TypeOf(self)).pointer;
    const struct_info = @typeInfo(ptr_info.child).@"struct";
    comptime var count: usize = 0;
    inline for (struct_info.field_names, struct_info.field_types) |name, T| {
        if (comptime isListener(T)) {
            unlink(&@field(self, name));
            count += 1;
        }
    }
    comptime std.debug.assert(count > 0);
}

pub fn unlink(hook: anytype) void {
    if (hook.link.next == null) return;
    hook.link.remove();
    hook.link = .{ .prev = null, .next = null };
}

comptime {
    const c = @import("scene_fx");
    for (.{
        .{ wlr.Backend, c.struct_wlr_backend, .{"events"} },
        .{ wlr.Output, c.struct_wlr_output, .{ "enabled", "events" } },
        .{ wlr.OutputLayout, c.struct_wlr_output_layout, .{"events"} },
        .{ wlr.Cursor, c.struct_wlr_cursor, .{ "x", "events" } },
        .{ wlr.InputDevice, c.struct_wlr_input_device, .{ "type", "events" } },
        .{ wlr.Keyboard, c.struct_wlr_keyboard, .{ "num_keycodes", "events" } },
        .{ wlr.Seat.PointerState, c.struct_wlr_seat_pointer_state, .{
            "button_count",
            "focused_client",
        } },
        .{ wlr.Seat, c.struct_wlr_seat, .{ "pointer_state", "events" } },
        .{ wlr.Surface, c.struct_wlr_surface, .{ "current", "mapped", "events" } },
        .{ wlr.XdgShell, c.struct_wlr_xdg_shell, .{"events"} },
        .{ wlr.XdgSurface, c.struct_wlr_xdg_surface, .{ "initial_commit", "geometry" } },
        .{ wlr.XdgToplevel, c.struct_wlr_xdg_toplevel, .{ "base", "events" } },
        .{ wlr.XdgPopup, c.struct_wlr_xdg_popup, .{ "current", "events" } },
        .{ wlr.Xwayland, c.struct_wlr_xwayland, .{ "display_name", "events" } },
        .{ wlr.XwaylandSurface, c.struct_wlr_xwayland_surface, .{ "surface", "events" } },
    }) |entry| {
        for (entry[2]) |field| {
            if (@offsetOf(entry[0], field) != @offsetOf(entry[1], field)) {
                @compileError(@typeName(entry[0]) ++ "." ++ field ++ " does not match wlroots");
            }
        }
    }
    std.debug.assert(@offsetOf(c.struct_wlr_pointer, "base") == 0);
    std.debug.assert(@sizeOf(wl.Listener(void)) == @sizeOf(c.struct_wl_listener));
    const schema = @import("../config/schema.zig");
    std.debug.assert(@sizeOf(schema.Modifiers) == @sizeOf(wlr.Keyboard.ModifierMask));
    for (.{ "shift", "caps", "ctrl", "alt", "mod2", "mod3", "logo", "mod5" }) |bit| {
        std.debug.assert(@bitOffsetOf(schema.Modifiers, bit) ==
            @bitOffsetOf(wlr.Keyboard.ModifierMask, bit));
    }
}
