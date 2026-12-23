const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const wl = ffi.wl;
const wlr = ffi.wlr;
const Pointer = @import("cursor.zig").Pointer;
const Tablet = @import("tablet.zig").Tablet;
const keyboard = @import("keyboard.zig");
const schema = @import("../config/schema.zig");
const lifetime = @import("../lifetime.zig");

const LibinputDevice = opaque {};

// libinput owns pointer accel; wlroots exposes the handle.
extern "c" fn wlr_input_device_is_libinput(device: *wlr.InputDevice) bool;
extern "c" fn wlr_libinput_get_device_handle(device: *wlr.InputDevice) ?*LibinputDevice;
extern "c" fn libinput_device_config_accel_set_speed(device: *LibinputDevice, speed: f64) c_int;
extern "c" fn libinput_device_config_accel_set_profile(device: *LibinputDevice, profile: u32) c_int;

const libinput_accel_profile_flat: u32 = 1 << 0;
const libinput_accel_profile_adaptive: u32 = 1 << 1;

pub const Input = struct {
    server: *Server,
    seat: *wlr.Seat,
    cursor: Pointer,
    tablet: Tablet,
    devices: std.AutoHashMapUnmanaged(*wlr.InputDevice, *Device) = .empty,
    next_device_id: u64 = 1,
    pointer_count: usize = 0,
    keyboard_count: usize = 0,
    // Layout strings behind the live keymaps. A reload that leaves them alone
    // keeps the active XKB group instead of resetting every keyboard to us.
    applied_layout: schema.FixedString = .{},
    applied_options: schema.FixedString = .{},
    new_virtual_pointer: wl.Listener(*wlr.VirtualPointerManagerV1.event.NewPointer) =
        ffi.bind(Input, "new_virtual_pointer", onNewVirtualPointer),
    new_virtual_keyboard: wl.Listener(*wlr.VirtualKeyboardV1) =
        ffi.bind(Input, "new_virtual_keyboard", onNewVirtualKeyboard),
    selection: wl.Listener(*wlr.Seat.event.RequestSetSelection) =
        ffi.bind(Input, "selection", onSelection),
    keyboard_grab_end: wl.Listener(*wlr.Seat.KeyboardGrab) =
        ffi.bind(Input, "keyboard_grab_end", onKeyboardGrabEnd),

    pub fn init(input: *Input, server: *Server) !void {
        const seat = try wlr.Seat.create(server.display, "seat0");
        errdefer seat.destroy();
        input.* = .{ .server = server, .seat = seat, .cursor = undefined, .tablet = undefined };
        try input.cursor.init(input, server.layout);
        errdefer input.cursor.deinit();
        try input.tablet.init(input);
        errdefer input.tablet.deinit();
        errdefer ffi.unlinkAll(input);
        seat.events.request_set_selection.add(&input.selection);
        seat.events.keyboard_grab_end.add(&input.keyboard_grab_end);
        const pointers = try wlr.VirtualPointerManagerV1.create(server.display);
        pointers.events.new_virtual_pointer.add(&input.new_virtual_pointer);
        const keyboards = try wlr.VirtualKeyboardManagerV1.create(server.display);
        keyboards.events.new_virtual_keyboard.add(&input.new_virtual_keyboard);
    }

    pub fn deinit(input: *Input) void {
        ffi.unlinkAll(input);
        while (input.devices.count() != 0) {
            var iterator = input.devices.valueIterator();
            iterator.next().?.*.detach();
        }
        input.devices.deinit(input.server.gpa);
        input.tablet.deinit();
        input.cursor.deinit();
        input.seat.destroy();
    }

    pub fn addDevice(input: *Input, object: *wlr.InputDevice) !void {
        switch (object.type) {
            .tablet => return input.tablet.attachDevice(object),
            .tablet_pad => return input.tablet.attachPad(object),
            .pointer, .keyboard => {},
            else => return,
        }
        const gpa = input.server.gpa;
        const device = try gpa.create(Device);
        errdefer gpa.destroy(device);
        device.* = .{ .input = input, .object = object, .id = input.next_device_id };
        input.next_device_id += 1;
        try input.devices.putNoClobber(gpa, object, device);
        errdefer _ = input.devices.remove(object);
        switch (object.type) {
            .keyboard => {
                const source = object.toKeyboard();
                try device.keys.attach(
                    source,
                    input.server.config.keyboard_layout,
                    input.server.config.keyboard_options,
                    input.server.config.repeat_rate,
                    input.server.config.repeat_delay,
                );
                input.keyboard_count += 1;
                input.seat.setKeyboard(source);
                input.applied_layout.set(input.server.config.keyboard_layout) catch {};
                input.applied_options.set(input.server.config.keyboard_options) catch {};
            },
            .pointer => {
                input.cursor.object.attachInputDevice(object);
                input.applyPointerSettings(object);
                input.pointer_count += 1;
            },
            else => unreachable,
        }
        object.events.destroy.add(&device.destroy);
        input.publishCapabilities();
        std.log.info("input {t} device added", .{object.type});
    }

    // Re-read every device-affecting setting after a config reload.
    pub fn reapplyConfig(input: *Input) void {
        const config = &input.server.config;
        const layout = config.keyboard_layout;
        const options = config.keyboard_options;
        const keymap_changed = !std.mem.eql(u8, input.applied_layout.slice(), layout) or
            !std.mem.eql(u8, input.applied_options.slice(), options);
        var iterator = input.devices.valueIterator();
        while (iterator.next()) |entry| {
            const device = entry.*;
            switch (device.object.type) {
                .keyboard => {
                    const source = device.object.toKeyboard();
                    if (keymap_changed) {
                        keyboard.Hooks.reload(
                            source,
                            config.keyboard_layout,
                            config.keyboard_options,
                            config.repeat_rate,
                            config.repeat_delay,
                        ) catch |err| {
                            std.log.warn("input: keymap reload failed: {t}", .{err});
                        };
                    } else {
                        source.setRepeatInfo(
                            @intCast(@max(config.repeat_rate, 1)),
                            @intCast(@max(config.repeat_delay, 1)),
                        );
                    }
                },
                .pointer => input.applyPointerSettings(device.object),
                else => {},
            }
        }
        if (keymap_changed) {
            input.applied_layout.set(layout) catch {};
            input.applied_options.set(options) catch {};
        }
        input.tablet.reapplyConfig();
    }

    fn applyPointerSettings(input: *Input, object: *wlr.InputDevice) void {
        if (!wlr_input_device_is_libinput(object)) return;
        const handle = wlr_libinput_get_device_handle(object) orelse return;
        const profile_name = input.server.config.accel_profile;
        if (std.mem.eql(u8, profile_name, "flat")) {
            _ = libinput_device_config_accel_set_profile(handle, libinput_accel_profile_flat);
        } else if (std.mem.eql(u8, profile_name, "adaptive")) {
            _ = libinput_device_config_accel_set_profile(handle, libinput_accel_profile_adaptive);
        }
        _ = libinput_device_config_accel_set_speed(handle, input.server.config.sensitivity);
    }

    pub fn focus(input: *Input, surface: ?*wlr.Surface) void {
        std.debug.assert(!input.seat.keyboardHasGrab());
        if (input.seat.keyboard_state.focused_surface == surface) return;
        const target = surface orelse {
            input.seat.keyboardNotifyClearFocus();
            return;
        };
        if (input.seat.getKeyboard()) |source| {
            const device = input.devices.get(&source.base).?;
            var keys: [32]u32 = undefined;
            var count: usize = 0;
            for (source.keycodes[0..source.num_keycodes]) |keycode| {
                if (keycode < device.keys.consumed.capacity()) {
                    if (device.keys.consumed.isSet(keycode)) continue;
                }
                keys[count] = keycode;
                count += 1;
            }
            input.seat.keyboardNotifyEnter(target, keys[0..count], &source.modifiers);
        } else {
            input.seat.keyboardNotifyEnter(target, &.{}, null);
        }
    }

    fn onKeyboardGrabEnd(input: *Input, _: *wlr.Seat.KeyboardGrab) void {
        input.server.changed();
    }

    fn publishCapabilities(input: *Input) void {
        input.seat.setCapabilities(.{
            .pointer = input.pointer_count != 0,
            .keyboard = input.keyboard_count != 0,
        });
    }

    fn onNewVirtualPointer(
        input: *Input,
        event: *wlr.VirtualPointerManagerV1.event.NewPointer,
    ) void {
        input.addDevice(&event.new_pointer.pointer.base) catch |err|
            std.log.err("cannot add virtual pointer: {t}", .{err});
    }

    fn onNewVirtualKeyboard(input: *Input, object: *wlr.VirtualKeyboardV1) void {
        input.addDevice(&object.keyboard.base) catch |err|
            std.log.err("cannot add virtual keyboard: {t}", .{err});
    }

    fn onSelection(input: *Input, event: *wlr.Seat.event.RequestSetSelection) void {
        input.seat.setSelection(event.source, event.serial);
    }
};

pub const Device = struct {
    input: *Input,
    object: *wlr.InputDevice,
    id: u64,
    keys: keyboard.Hooks = .{},
    destroy: wl.Listener(*wlr.InputDevice) = ffi.bind(Device, "destroy", onDestroy),
    retired: lifetime.Item = .init(Device, "retired"),

    fn detach(device: *Device) void {
        const input = device.input;
        ffi.unlink(&device.destroy);
        const removed = input.devices.remove(device.object);
        std.debug.assert(removed);
        if (device.object.type == .keyboard) {
            device.keys.detach();
            input.server.keybinds.onKeyboardDetached();
            input.keyboard_count -= 1;
            if (input.seat.getKeyboard() == device.object.toKeyboard()) {
                input.seat.setKeyboard(null);
                var iterator = input.devices.keyIterator();
                while (iterator.next()) |candidate| {
                    if (candidate.*.type != .keyboard) continue;
                    input.seat.setKeyboard(candidate.*.toKeyboard());
                    break;
                }
            }
        } else {
            input.cursor.object.detachInputDevice(device.object);
            input.pointer_count -= 1;
            input.server.forgetDragPointer(device.id);
        }
        input.publishCapabilities();
        input.server.retired.retire(&device.retired);
    }

    fn onDestroy(device: *Device, _: *wlr.InputDevice) void {
        device.detach();
    }
};
