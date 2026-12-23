const std = @import("std");
const Server = @import("../server.zig").Server;
const ffi = @import("../ffi/wlroots.zig");
const wl = ffi.wl;
const wlr = ffi.wlr;
const xkb = ffi.xkb;
const schema = @import("../config/schema.zig");
const generated = @import("wayland").server;

const valid_modifier_mask: u32 = 0x0f;

const Trigger = union(enum) {
    none,
    key: struct {
        keysym: xkb.Keysym,
        modifiers: schema.Modifiers,
    },
    button: struct {
        code: u32,
        modifiers: schema.Modifiers,
    },

    fn eql(a: Trigger, b: Trigger) bool {
        return switch (a) {
            .none => b == .none,
            .key => |ka| switch (b) {
                .key => |kb| ka.keysym == kb.keysym and ka.modifiers.eql(kb.modifiers),
                else => false,
            },
            .button => |ba| switch (b) {
                .button => |bb| ba.code == bb.code and ba.modifiers.eql(bb.modifiers),
                else => false,
            },
        };
    }
};

const ManagerClient = struct {
    manager: *Manager,
    resource: *generated.xx.HotkeyManagerV1,
    app_id: ?[]u8 = null,
    committed_any: bool = false,
};

const Hotkey = struct {
    manager: *Manager,
    client_mgr: ?*ManagerClient,
    resource: *generated.xx.HotkeyV1,
    pending: Trigger = .none,
    active: Trigger = .none,
    bound: bool = false,
    held_keycode: ?u32 = null,
    held_button: ?u32 = null,
    tap_pending: bool = false,
    tap_dirty: bool = false,
    tap_keycode: u32 = 0,
};

pub const Manager = struct {
    server: *Server,
    global: ?*wl.Global = null,
    clients: std.ArrayList(*ManagerClient) = .empty,
    hotkeys: std.ArrayList(*Hotkey) = .empty,

    pub fn init(self: *Manager, server: *Server) !void {
        self.* = .{ .server = server };
        self.global = try wl.Global.create(
            server.display,
            generated.xx.HotkeyManagerV1,
            1,
            *Manager,
            self,
            bind,
        );
    }

    pub fn deinit(self: *Manager) void {
        while (self.hotkeys.items.len > 0) {
            self.hotkeys.items[0].resource.destroy();
        }
        self.hotkeys.deinit(self.server.gpa);
        while (self.clients.items.len > 0) {
            self.clients.items[0].resource.destroy();
        }
        self.clients.deinit(self.server.gpa);
        if (self.global) |global| global.destroy();
        self.global = null;
    }

    pub fn onKeyboardDetached(self: *Manager) void {
        const serial = self.server.display.nextSerial();
        const now_ms = monotonicMs();
        for (self.hotkeys.items) |hotkey| {
            if (hotkey.held_keycode != null) {
                hotkey.held_keycode = null;
                hotkey.resource.sendReleased(serial, now_ms);
            }
            hotkey.tap_pending = false;
            hotkey.tap_dirty = false;
            hotkey.tap_keycode = 0;
        }
    }

    pub fn spoilTaps(self: *Manager, except_keycode: ?u32) void {
        for (self.hotkeys.items) |hotkey| {
            if (!hotkey.tap_pending) continue;
            if (except_keycode) |kc| {
                if (hotkey.tap_keycode == kc) continue;
            }
            hotkey.tap_dirty = true;
        }
    }

    pub fn handleKeyRelease(self: *Manager, keycode: u32, time_msec: u32) bool {
        var consumed = false;
        const serial = self.server.display.nextSerial();
        for (self.hotkeys.items) |hotkey| {
            if (!hotkey.bound) continue;
            if (hotkey.held_keycode) |held| {
                if (held == keycode) {
                    hotkey.held_keycode = null;
                    hotkey.resource.sendReleased(serial, time_msec);
                    consumed = true;
                }
            }
            if (hotkey.tap_pending and hotkey.tap_keycode == keycode) {
                const dirty = hotkey.tap_dirty;
                hotkey.tap_pending = false;
                hotkey.tap_dirty = false;
                hotkey.tap_keycode = 0;
                if (!dirty) {
                    hotkey.resource.sendTriggered(serial, time_msec);
                    hotkey.resource.sendReleased(serial, time_msec);
                }
            }
        }
        return consumed;
    }

    pub fn handleKeyPress(
        self: *Manager,
        state: *xkb.State,
        keycode: u32,
        modifiers: schema.Modifiers,
        time_msec: u32,
        inhibited: bool,
    ) bool {
        if (inhibited) return false;
        const keymap = state.getKeymap();
        const xkb_keycode = keycode + 8;
        const relevant = modifiers.relevant();
        const num_layouts = keymap.numLayoutsForKey(xkb_keycode);
        const serial = self.server.display.nextSerial();

        var consumed = false;
        for (self.hotkeys.items) |hotkey| {
            if (!hotkey.bound) continue;
            const kt = switch (hotkey.active) {
                .key => |k| k,
                else => continue,
            };
            if (isModifierKeysym(kt.keysym)) {
                var pre = relevant;
                clearModifierForSym(&pre, kt.keysym);
                if (!kt.modifiers.eql(pre)) continue;
                if (!keycodeMatchesSym(keymap, xkb_keycode, num_layouts, kt.keysym)) continue;
                hotkey.tap_pending = true;
                hotkey.tap_dirty = false;
                hotkey.tap_keycode = keycode;
            } else {
                if (!kt.modifiers.eql(relevant)) continue;
                if (!keycodeMatchesSym(keymap, xkb_keycode, num_layouts, kt.keysym)) continue;
                hotkey.held_keycode = keycode;
                hotkey.resource.sendTriggered(serial, time_msec);
                consumed = true;
            }
        }
        return consumed;
    }

    pub fn handleButton(
        self: *Manager,
        button: u32,
        pressed: bool,
        modifiers: schema.Modifiers,
        time_msec: u32,
        inhibited: bool,
    ) bool {
        if (pressed) self.spoilTaps(null);
        const serial = self.server.display.nextSerial();

        if (!pressed) {
            var consumed = false;
            for (self.hotkeys.items) |hotkey| {
                if (!hotkey.bound) continue;
                if (hotkey.held_button) |held| {
                    if (held == button) {
                        hotkey.held_button = null;
                        hotkey.resource.sendReleased(serial, time_msec);
                        consumed = true;
                    }
                }
            }
            return consumed;
        }

        if (inhibited) return false;
        const relevant = modifiers.relevant();
        var consumed = false;
        for (self.hotkeys.items) |hotkey| {
            if (!hotkey.bound) continue;
            const bt = switch (hotkey.active) {
                .button => |b| b,
                else => continue,
            };
            if (bt.code != button or !bt.modifiers.eql(relevant)) continue;
            hotkey.held_button = button;
            hotkey.resource.sendTriggered(serial, time_msec);
            consumed = true;
        }
        return consumed;
    }

    fn bind(client: *wl.Client, self: *Manager, version: u32, id: u32) void {
        const resource = generated.xx.HotkeyManagerV1.create(client, version, id) catch {
            client.postNoMemory();
            return;
        };
        const cm = self.server.gpa.create(ManagerClient) catch {
            resource.destroy();
            client.postNoMemory();
            return;
        };
        cm.* = .{ .manager = self, .resource = resource };
        self.clients.append(self.server.gpa, cm) catch {
            self.server.gpa.destroy(cm);
            resource.destroy();
            client.postNoMemory();
            return;
        };
        resource.setHandler(*ManagerClient, onManagerRequest, onManagerDestroy, cm);
    }

    fn onManagerRequest(
        resource: *generated.xx.HotkeyManagerV1,
        request: generated.xx.HotkeyManagerV1.Request,
        cm: *ManagerClient,
    ) void {
        switch (request) {
            .destroy => resource.destroy(),
            .set_app_id => |ev| {
                const text = std.mem.span(ev.app_id);
                if (text.len == 0 or cm.app_id != null or cm.committed_any) {
                    resource.postError(.invalid_app_id, "invalid app_id sequence");
                    return;
                }
                cm.app_id = cm.manager.server.gpa.dupe(u8, text) catch {
                    resource.postNoMemory();
                    return;
                };
            },
            .create_hotkey => |ev| {
                cm.manager.createHotkey(cm, ev.id) catch resource.postNoMemory();
            },
        }
    }

    fn onManagerDestroy(_: *generated.xx.HotkeyManagerV1, cm: *ManagerClient) void {
        const self = cm.manager;
        for (self.hotkeys.items) |hotkey| {
            if (hotkey.client_mgr == cm) hotkey.client_mgr = null;
        }
        if (std.mem.findScalar(*ManagerClient, self.clients.items, cm)) |index| {
            _ = self.clients.swapRemove(index);
        }
        if (cm.app_id) |app_id| self.server.gpa.free(app_id);
        self.server.gpa.destroy(cm);
    }

    fn createHotkey(self: *Manager, cm: *ManagerClient, resource_id: u32) !void {
        const gpa = self.server.gpa;
        const resource = try generated.xx.HotkeyV1.create(
            cm.resource.getClient(),
            cm.resource.getVersion(),
            resource_id,
        );
        errdefer resource.destroy();
        const hotkey = try gpa.create(Hotkey);
        errdefer gpa.destroy(hotkey);
        hotkey.* = .{
            .manager = self,
            .client_mgr = cm,
            .resource = resource,
        };
        try self.hotkeys.append(gpa, hotkey);
        resource.setHandler(*Hotkey, onHotkeyRequest, onHotkeyDestroy, hotkey);
    }

    fn isAlreadyBound(self: *const Manager, ignore: *const Hotkey, trigger: Trigger) bool {
        for (self.hotkeys.items) |other| {
            if (other == ignore or !other.bound) continue;
            if (other.active.eql(trigger)) return true;
        }
        switch (trigger) {
            .key => |k| {
                for (self.server.config.binds.items) |*bind_entry| {
                    if (bind_entry.matches(k.modifiers, k.keysym)) return true;
                }
            },
            .button => |b| {
                if (self.server.config.mouseAction(b.modifiers, .{ .button = b.code }) != null) {
                    return true;
                }
            },
            .none => {},
        }
        return false;
    }
};

fn onHotkeyRequest(
    resource: *generated.xx.HotkeyV1,
    request: generated.xx.HotkeyV1.Request,
    hotkey: *Hotkey,
) void {
    switch (request) {
        .destroy => resource.destroy(),
        .set_description, .set_seat => {},
        .set_key_trigger => |ev| {
            const raw_mods: u32 = @bitCast(ev.modifiers);
            if (ev.keysym == 0 or (raw_mods & ~valid_modifier_mask) != 0) {
                resource.postError(.invalid_trigger, "invalid key trigger");
                return;
            }
            hotkey.pending = .{
                .key = .{
                    .keysym = @fromBackingInt(ev.keysym),
                    .modifiers = xxModsToSchema(ev.modifiers),
                },
            };
        },
        .set_button_trigger => |ev| {
            const raw_mods: u32 = @bitCast(ev.modifiers);
            if (ev.button == 0 or (raw_mods & ~valid_modifier_mask) != 0) {
                resource.postError(.invalid_trigger, "invalid button trigger");
                return;
            }
            hotkey.pending = .{
                .button = .{
                    .code = ev.button,
                    .modifiers = xxModsToSchema(ev.modifiers),
                },
            };
        },
        .commit => {
            if (hotkey.pending == .none) {
                resource.postError(.no_trigger, "commit before trigger was set");
                return;
            }
            if (hotkey.client_mgr) |cm| cm.committed_any = true;

            if (!isAcceptableTrigger(hotkey.pending)) {
                resource.sendDenied(.not_permitted, "trigger not permitted");
                return;
            }
            if (hotkey.manager.isAlreadyBound(hotkey, hotkey.pending)) {
                resource.sendDenied(.already_bound, "trigger already bound");
                return;
            }
            hotkey.active = hotkey.pending;
            hotkey.bound = true;
            resource.sendBound();
        },
    }
}

fn onHotkeyDestroy(_: *generated.xx.HotkeyV1, hotkey: *Hotkey) void {
    const self = hotkey.manager;
    if (std.mem.findScalar(*Hotkey, self.hotkeys.items, hotkey)) |index| {
        _ = self.hotkeys.swapRemove(index);
    }
    self.server.gpa.destroy(hotkey);
}

fn xxModsToSchema(mods: generated.xx.HotkeyManagerV1.Modifiers) schema.Modifiers {
    return .{
        .shift = mods.shift,
        .ctrl = mods.ctrl,
        .alt = mods.alt,
        .logo = mods.super,
    };
}

fn isAcceptableTrigger(trigger: Trigger) bool {
    switch (trigger) {
        .none => return false,
        .key => |k| {
            if (k.modifiers.ctrl or k.modifiers.alt or k.modifiers.logo) return true;
            if (isModifierKeysym(k.keysym)) return true;
            const raw = @backingInt(k.keysym);
            // Keypad keys, function keys, navigation, and XF86 media keys are allowed unmodified.
            if (raw >= 0xff00 and raw != 0xff08 and raw != 0xff09 and raw != 0xff0d and raw != 0xff1b) {
                return true;
            }
            if (raw >= 0x1008_0000) return true;
            return false;
        },
        .button => |b| {
            if (b.modifiers.ctrl or b.modifiers.alt or b.modifiers.logo) return true;
            return b.code >= schema.mouse_button.side;
        },
    }
}

fn isModifierKeysym(sym: xkb.Keysym) bool {
    const raw = @backingInt(sym);
    return raw >= 0xffe1 and raw <= 0xffee;
}

fn clearModifierForSym(mods: *schema.Modifiers, sym: xkb.Keysym) void {
    switch (@backingInt(sym)) {
        0xffe1, 0xffe2 => mods.shift = false,
        0xffe3, 0xffe4 => mods.ctrl = false,
        0xffe9, 0xffea => mods.alt = false,
        0xffeb, 0xffec => mods.logo = false,
        else => {},
    }
}

fn keycodeMatchesSym(
    keymap: *xkb.Keymap,
    xkb_keycode: u32,
    num_layouts: xkb.LayoutIndex,
    want: xkb.Keysym,
) bool {
    var layout: xkb.LayoutIndex = 0;
    while (layout < num_layouts) : (layout += 1) {
        for (keymap.keyGetSymsByLevel(xkb_keycode, layout, 0)) |sym| {
            if (sym == want) return true;
        }
    }
    return false;
}

fn monotonicMs() u32 {
    var now: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &now) != 0) return 0;
    const ms: u64 = @as(u64, @intCast(now.sec)) * 1000 + @as(u64, @intCast(now.nsec)) / 1_000_000;
    return @truncate(ms);
}
