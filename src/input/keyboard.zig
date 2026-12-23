const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;
const xkb = ffi.xkb;
const schema = @import("../config/schema.zig");
const actions = @import("../wm/actions.zig");
const Device = @import("seat.zig").Device;

pub const Hooks = struct {
    consumed: std.bit_set.Static(768) = .empty,
    // Last XKB group seen here, so a layout switch reaches the state feed.
    last_group: u32 = 0,
    key: wl.Listener(*wlr.Keyboard.event.Key) = ffi.bind(Hooks, "key", onKey),
    modifiers: wl.Listener(*wlr.Keyboard) = ffi.bind(Hooks, "modifiers", onModifiers),

    pub fn attach(
        hooks: *Hooks,
        keyboard: *wlr.Keyboard,
        layout: [:0]const u8,
        options: [:0]const u8,
        repeat_rate: i32,
        repeat_delay: i32,
    ) !void {
        if (keyboard.keymap == null) try installKeymap(keyboard, layout, options);
        keyboard.setRepeatInfo(@intCast(@max(repeat_rate, 1)), @intCast(@max(repeat_delay, 1)));
        keyboard.events.key.add(&hooks.key);
        keyboard.events.modifiers.add(&hooks.modifiers);
    }

    // A config reload recompiles the keymap with the new layout/options.
    pub fn reload(
        keyboard: *wlr.Keyboard,
        layout: [:0]const u8,
        options: [:0]const u8,
        repeat_rate: i32,
        repeat_delay: i32,
    ) !void {
        try installKeymap(keyboard, layout, options);
        keyboard.setRepeatInfo(@intCast(@max(repeat_rate, 1)), @intCast(@max(repeat_delay, 1)));
    }

    fn installKeymap(
        keyboard: *wlr.Keyboard,
        layout: [:0]const u8,
        options: [:0]const u8,
    ) !void {
        const context = xkb.Context.new(.no_flags) orelse return error.KeymapContextFailed;
        defer context.unref();
        const names: xkb.RuleNames = .{
            .rules = null,
            .model = null,
            .layout = if (layout.len == 0) null else layout.ptr,
            .variant = null,
            .options = if (options.len == 0) null else options.ptr,
        };
        const keymap = xkb.Keymap.newFromNames(context, &names, .no_flags) orelse
            xkb.Keymap.newFromNames(context, null, .no_flags) orelse
            return error.KeymapCompileFailed;
        defer keymap.unref();
        if (!keyboard.setKeymap(keymap)) return error.KeymapInstallFailed;
    }

    pub fn detach(hooks: *Hooks) void {
        ffi.unlinkAll(hooks);
    }

    fn onKey(hooks: *Hooks, event: *wlr.Keyboard.event.Key) void {
        const device: *Device = @fieldParentPtr("keys", hooks);
        const seat = device.input.seat;
        const server = device.input.server;
        server.project();
        const source = device.object.toKeyboard();
        seat.setKeyboard(source);
        const keycode = event.keycode;
        if (keycode >= hooks.consumed.capacity()) return;
        const pressed = event.state == .pressed;

        const kb = &server.keybinds;
        if (pressed) {
            kb.held_keys.set(keycode);
            // Another key while a tap waits spoils it.
            if (kb.tap_pending and kb.tap_keycode != keycode) kb.tap_dirty = true;
            server.protocols.hotkeys.spoilTaps(keycode);
        } else {
            kb.held_keys.unset(keycode);
            if (keycode == kb.repeat_keycode) kb.stopRepeat();
            if (kb.tap_pending and keycode == kb.tap_keycode) {
                finishTap(server, hooks, keycode);
                return;
            }
            if (server.protocols.hotkeys.handleKeyRelease(keycode, event.time_msec)) {
                hooks.consumed.unset(keycode);
                return;
            }
        }

        if (hooks.consumed.isSet(keycode)) {
            if (!pressed) hooks.consumed.unset(keycode);
            return;
        }
        if (pressed) {
            if (shortcut(device, source, keycode, event.time_msec)) return;
        }
        seat.keyboardNotifyKey(event.time_msec, keycode, event.state);
    }

    fn finishTap(server: *Server, hooks: *Hooks, keycode: u32) void {
        const kb = &server.keybinds;
        const bind = kb.tap_bind;
        const dirty = kb.tap_dirty;
        kb.tap_pending = false;
        kb.tap_dirty = false;
        if (!dirty) {
            actions.execute(server, bind.action, bind.arg);
        }
        hooks.consumed.unset(keycode);
    }

    fn onModifiers(hooks: *Hooks, keyboard: *wlr.Keyboard) void {
        const device: *Device = @fieldParentPtr("keys", hooks);
        device.input.seat.setKeyboard(keyboard);
        device.input.seat.keyboardNotifyModifiers(&keyboard.modifiers);
        // A grp:* layout bind changes the group without touching a view; the bar
        // still has to redraw its layout indicator.
        if (keyboard.modifiers.group != hooks.last_group) {
            hooks.last_group = keyboard.modifiers.group;
            device.input.server.changed();
        }
    }

    fn shortcut(device: *Device, keyboard: *wlr.Keyboard, keycode: u32, time_msec: u32) bool {
        const state = keyboard.xkb_state orelse return false;
        const modifiers: schema.Modifiers = @fromBackingInt(@backingInt(keyboard.getModifiers()));
        const server = device.input.server;
        const grabbed = device.input.seat.keyboardHasGrab();
        if (switchVt(device, state, keycode, modifiers)) return true;
        if (isPanicQuit(state, keycode, modifiers)) {
            device.keys.consumed.set(keycode);
            server.display.terminate();
            return true;
        }
        if (grabbed) return false;
        const exclusive_app = server.focus.exclusiveApp(server);
        const inhibited = server.protocols.shortcutsInhibited() or exclusive_app != null;
        if (findBind(
            server.config.binds.items,
            state,
            keycode,
            modifiers,
        )) |bind| {
            // Under a keyboard-shortcuts inhibitor or configured exclusive-input app,
            // only the effective keep set reaches the compositor; everything else goes to the app.
            if (inhibited and !schema.exclusiveKeeps(
                &server.config,
                exclusive_app,
                bind.modifiers,
                bind.keysym,
            )) return false;
            device.keys.consumed.set(keycode);
            const kb = &server.keybinds;
            if (bind.tap) {
                kb.tap_pending = true;
                kb.tap_keycode = keycode;
                kb.tap_bind = bind.*;
                kb.tap_dirty = bind.modifiers.empty() and kb.held_keys.count() > 1;
                return true;
            }
            // Snapshot bind fields before executing: reload_config frees server.config.binds.
            const bind_copy = bind.*;
            const repeat = bind_copy.repeat and bind_copy.action != .reload_config;
            actions.execute(server, bind_copy.action, bind_copy.arg);
            if (repeat) {
                kb.startRepeat(&bind_copy, keycode);
            } else {
                kb.stopRepeat();
            }
            return true;
        }
        if (server.protocols.hotkeys.handleKeyPress(state, keycode, modifiers, time_msec, inhibited)) {
            device.keys.consumed.set(keycode);
            return true;
        }
        if (!inhibited and fallback(server, state, keycode, modifiers)) {
            device.keys.consumed.set(keycode);
            return true;
        }
        return false;
    }

    fn fallback(
        server: *Server,
        state: *xkb.State,
        keycode: u32,
        modifiers: schema.Modifiers,
    ) bool {
        const relevant = modifiers.relevant();
        if (!relevant.logo or relevant.ctrl or relevant.alt) return false;
        const keysym = firstKeysym(state, keycode) orelse return false;
        if (keysym != xkb.Keysym.f and keysym != xkb.Keysym.F) return false;
        if (relevant.shift) {
            server.toggleFullscreenFocused();
        } else {
            server.toggleFloatingFocused();
        }
        return true;
    }

    fn firstKeysym(state: *xkb.State, keycode: u32) ?xkb.Keysym {
        const keymap = state.getKeymap();
        const xkb_keycode = keycode + 8;
        const active = state.keyGetLayout(xkb_keycode);
        for ([_]xkb.LayoutIndex{ active, 0 }) |layout| {
            for (keymap.keyGetSymsByLevel(xkb_keycode, layout, 0)) |keysym| return keysym;
            if (active == 0) break;
        }
        return null;
    }

    fn switchVt(
        device: *Device,
        state: *xkb.State,
        keycode: u32,
        modifiers: schema.Modifiers,
    ) bool {
        const xkb_keycode = keycode + 8;
        // Ctrl+Alt+F<n> sits on level 5 of the CTRL+ALT key type, so read the
        // syms for the current modifiers instead of level 0.
        for (state.keyGetSyms(xkb_keycode)) |keysym| {
            if (vtInRange(keysym, .XF86Switch_VT_1, .XF86Switch_VT_12)) |vt| {
                return applyVt(device, keycode, vt);
            }
        }
        // A keymap built without srvr_ctrl(fkey2vt) still means VT n here.
        const combo: schema.Modifiers = .{ .ctrl = true, .alt = true };
        if (modifiers.relevant().eql(combo)) {
            if (vtInRange(state.keyGetOneSym(xkb_keycode), .F1, .F12)) |vt| {
                return applyVt(device, keycode, vt);
            }
        }
        return false;
    }

    fn applyVt(device: *Device, keycode: u32, vt: u8) bool {
        device.keys.consumed.set(keycode);
        device.input.server.keybinds.stopRepeat();
        if (device.input.server.session) |session| {
            session.changeVt(@intCast(vt)) catch |err| {
                std.log.err("cannot switch to VT {d}: {t}", .{ vt, err });
            };
        }
        return true;
    }

    fn vtInRange(
        keysym: xkb.Keysym,
        comptime first: xkb.Keysym,
        comptime last: xkb.Keysym,
    ) ?u8 {
        comptime std.debug.assert(@backingInt(last) - @backingInt(first) == 11);
        const raw = @backingInt(keysym);
        if (raw < @backingInt(first) or raw > @backingInt(last)) return null;
        return @intCast(raw - @backingInt(first) + 1);
    }

    fn findBind(
        binds: []const schema.Bind,
        state: *xkb.State,
        keycode: u32,
        modifiers: schema.Modifiers,
    ) ?*const schema.Bind {
        const keymap = state.getKeymap();
        const xkb_keycode = keycode + 8;
        const active = state.keyGetLayout(xkb_keycode);
        for ([_]xkb.LayoutIndex{ active, 0 }) |layout| {
            for (keymap.keyGetSymsByLevel(xkb_keycode, layout, 0)) |keysym| {
                for (binds) |*bind| {
                    if (bind.matches(modifiers, keysym)) return bind;
                }
            }
            if (active == 0) break;
        }
        return null;
    }

    fn isPanicQuit(state: *xkb.State, keycode: u32, modifiers: schema.Modifiers) bool {
        const required: schema.Modifiers = .{ .logo = true, .shift = true, .ctrl = true };
        if (!modifiers.relevant().eql(required)) return false;
        const keymap = state.getKeymap();
        const xkb_keycode = keycode + 8;
        const active = state.keyGetLayout(xkb_keycode);
        for ([_]xkb.LayoutIndex{ active, 0 }) |layout| {
            for (keymap.keyGetSymsByLevel(xkb_keycode, layout, 0)) |keysym| {
                if (keysym == xkb.Keysym.q) return true;
            }
            if (active == 0) break;
        }
        return false;
    }
};
