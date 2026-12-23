const std = @import("std");
const Server = @import("../server.zig").Server;
const View = @import("../shell/view.zig").View;
const output_mod = @import("../output.zig");
const ffi = @import("../ffi/wlroots.zig");
const fx = @import("../ffi/scene_fx.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;
pub const foreign_toplevel = @import("foreign_toplevel.zig");
const ext_workspace = @import("ext_workspace.zig");
const xx_hotkey = @import("xx_hotkey.zig");
const hyprland_focus_grab = @import("hyprland_focus_grab.zig");

pub const Protocols = struct {
    server: *Server,

    foreign: foreign_toplevel.Manager = undefined,
    workspaces: ext_workspace.Manager = undefined,
    hotkeys: xx_hotkey.Manager = undefined,
    focus_grab: hyprland_focus_grab.Manager = undefined,

    activation_request: wl.Listener(*wlr.XdgActivationV1.event.RequestActivate) =
        ffi.bind(Protocols, "activation_request", onActivation),

    bell_ring: wl.Listener(*fx.c.struct_wlr_xdg_system_bell_v1_ring_event) =
        ffi.bind(Protocols, "bell_ring", onBell),

    gamma: ?*wlr.GammaControlManagerV1 = null,
    gamma_event: wl.Listener(*wlr.GammaControlManagerV1.event.SetGamma) =
        ffi.bind(Protocols, "gamma_event", onGamma),

    shortcuts_inhibit: ?*wlr.KeyboardShortcutsInhibitManagerV1 = null,
    new_inhibitor: wl.Listener(*wlr.KeyboardShortcutsInhibitorV1) =
        ffi.bind(Protocols, "new_inhibitor", onInhibitor),
    inhibitor_focus: wl.Listener(*wlr.Seat.event.KeyboardFocusChange) =
        ffi.bind(Protocols, "inhibitor_focus", onKeyboardFocus),

    request_shape: wl.Listener(*wlr.CursorShapeManagerV1.event.RequestSetShape) =
        ffi.bind(Protocols, "request_shape", onCursorShape),

    pointer_constraints: ?*wlr.PointerConstraintsV1 = null,
    new_constraint: wl.Listener(*wlr.PointerConstraintV1) =
        ffi.bind(Protocols, "new_constraint", onConstraint),

    relative_pointer: ?*wlr.RelativePointerManagerV1 = null,

    output_manager: ?*wlr.OutputManagerV1 = null,
    output_apply: wl.Listener(*wlr.OutputConfigurationV1) =
        ffi.bind(Protocols, "output_apply", onOutputApply),
    output_test: wl.Listener(*wlr.OutputConfigurationV1) =
        ffi.bind(Protocols, "output_test", onOutputTest),

    set_tag: wl.Listener(*wlr.XdgToplevelTagManagerV1.event.SetTag) =
        ffi.bind(Protocols, "set_tag", onSetTag),

    set_icon: wl.Listener(*fx.c.struct_wlr_xdg_toplevel_icon_manager_v1_set_icon_event) =
        ffi.bind(Protocols, "set_icon", onSetIcon),

    pub fn init(protocols: *Protocols, server: *Server) !void {
        protocols.* = .{
            .server = server,
            .foreign = .{ .server = server },
            .workspaces = .{ .server = server },
            .hotkeys = .{ .server = server },
            .focus_grab = .{ .server = server },
        };
        errdefer protocols.deinit();

        const display = server.display;
        const backend = server.backend.?;
        const renderer = server.renderer;

        _ = try wlr.Viewporter.create(display);
        _ = try wlr.FractionalScaleManagerV1.create(display, 1);
        _ = try wlr.LinuxDmabufV1.createWithRenderer(display, 5, renderer);
        const drm_fd = renderer.getDrmFd();
        if (drm_fd >= 0 and renderer.features.timeline and backend.features.timeline) {
            _ = wlr.LinuxDrmSyncobjManagerV1.create(display, 1, drm_fd);
        }
        _ = try wlr.Presentation.create(display, backend, 2);
        _ = try wlr.SinglePixelBufferManagerV1.create(display);
        _ = try wlr.ContentTypeManagerV1.create(display, 1);
        _ = try wlr.TearingControlManagerV1.create(display, 1);
        _ = try wlr.Fixes.create(display, 1);
        _ = try wlr.XdgOutputManagerV1.create(display, server.layout);
        _ = try wlr.ScreencopyManagerV1.create(display);
        _ = try wlr.ExtImageCopyCaptureManagerV1.create(display, 1);
        _ = try wlr.ExtOutputImageCaptureSourceManagerV1.create(display, 1);
        _ = try wlr.PrimarySelectionDeviceManagerV1.create(display);
        _ = try wlr.DataControlManagerV1.create(display);
        _ = try wlr.ExtDataControlManagerV1.create(display, 1);

        const registry = try wlr.XdgForeignRegistry.create(display);
        _ = wlr.XdgForeignV2.create(display, registry) catch return error.OutOfMemory;
        if (fx.c.wlr_xdg_foreign_v1_create(@ptrCast(display), @ptrCast(registry)) == null)
            return error.OutOfMemory;
        if (fx.c.wlr_xdg_wm_dialog_v1_create(@ptrCast(display), 1) == null)
            return error.OutOfMemory;

        const raw_bell: ?*fx.c.struct_wlr_xdg_system_bell_v1 = @ptrCast(
            fx.c.wlr_xdg_system_bell_v1_create(@ptrCast(display), 1),
        );
        const bell = raw_bell orelse return error.OutOfMemory;
        fx.addSignal(&bell.events.ring, &protocols.bell_ring);

        const raw_icons: ?*fx.c.struct_wlr_xdg_toplevel_icon_manager_v1 = @ptrCast(
            fx.c.wlr_xdg_toplevel_icon_manager_v1_create(@ptrCast(display), 1),
        );
        const icons = raw_icons orelse return error.OutOfMemory;
        fx.addSignal(&icons.events.set_icon, &protocols.set_icon);

        const tags = try wlr.XdgToplevelTagManagerV1.create(display, 1);
        tags.events.set_tag.add(&protocols.set_tag);

        const activation = try wlr.XdgActivationV1.create(display);
        activation.events.request_activate.add(&protocols.activation_request);

        const gamma = try wlr.GammaControlManagerV1.create(display);
        gamma.events.set_gamma.add(&protocols.gamma_event);
        protocols.gamma = gamma;

        const inhibit = try wlr.KeyboardShortcutsInhibitManagerV1.create(display);
        inhibit.events.new_inhibitor.add(&protocols.new_inhibitor);
        protocols.shortcuts_inhibit = inhibit;
        server.input.seat.keyboard_state.events.focus_change.add(&protocols.inhibitor_focus);

        const shape = try wlr.CursorShapeManagerV1.create(display, 1);
        shape.events.request_set_shape.add(&protocols.request_shape);

        const constraints = try wlr.PointerConstraintsV1.create(display);
        constraints.events.new_constraint.add(&protocols.new_constraint);
        protocols.pointer_constraints = constraints;

        protocols.relative_pointer = try wlr.RelativePointerManagerV1.create(display);

        const output_manager = try wlr.OutputManagerV1.create(display);
        output_manager.events.apply.add(&protocols.output_apply);
        output_manager.events.@"test".add(&protocols.output_test);
        protocols.output_manager = output_manager;

        try protocols.foreign.init(server);
        try protocols.workspaces.init(server);
        try protocols.hotkeys.init(server);
        try protocols.focus_grab.init(server);
    }

    pub fn deinit(protocols: *Protocols) void {
        ffi.unlinkAll(protocols);
        protocols.foreign.deinit();
        protocols.workspaces.deinit();
        protocols.hotkeys.deinit();
        protocols.focus_grab.deinit();
    }

    pub fn sync(protocols: *Protocols) void {
        protocols.foreign.sync();
        protocols.workspaces.sync();
        if (protocols.server.outputs.heads_dirty) {
            protocols.server.outputs.heads_dirty = false;
            protocols.publishHeads();
        }
    }

    pub fn shortcutsInhibited(protocols: *const Protocols) bool {
        const manager = protocols.shortcuts_inhibit orelse return false;
        const seat = protocols.server.input.seat;
        const focused = seat.keyboard_state.focused_surface orelse return false;
        var iterator = manager.inhibitors.iterator(.forward);
        while (iterator.next()) |inhibitor| {
            if (inhibitor.seat == seat and inhibitor.surface == focused) return true;
        }
        return false;
    }

    fn publishHeads(protocols: *Protocols) void {
        const server = protocols.server;
        const manager = protocols.output_manager orelse return;
        const configuration = wlr.OutputConfigurationV1.create() catch return;
        for (server.outputs.slots) |slot| {
            const output = slot.live orelse continue;
            const head = wlr.OutputConfigurationV1.Head.create(
                configuration,
                output.object,
            ) catch continue;
            var bounds: wlr.Box = undefined;
            server.layout.getBox(output.object, &bounds);
            const position = output.position;
            head.state.x = if (!output.object.enabled and position == .pixels) position.pixels.x else bounds.x;
            head.state.y = if (!output.object.enabled and position == .pixels) position.pixels.y else bounds.y;
        }
        manager.setConfiguration(configuration);
    }

    fn onActivation(
        protocols: *Protocols,
        event: *wlr.XdgActivationV1.event.RequestActivate,
    ) void {
        const server = protocols.server;
        const view = View.fromSurface(event.surface) orelse return;
        if (view.window == null) return;
        // Keep fullscreen exclusive-input games undisturbed; only flag urgency.
        if (server.focus.exclusiveApp(server) != null) {
            server.markUrgent(event.surface, true);
            return;
        }
        _ = server.focusWindow(view);
    }

    fn onBell(
        protocols: *Protocols,
        event: *fx.c.struct_wlr_xdg_system_bell_v1_ring_event,
    ) void {
        protocols.server.bell(@ptrCast(event.surface));
    }

    fn onGamma(
        protocols: *Protocols,
        event: *wlr.GammaControlManagerV1.event.SetGamma,
    ) void {
        protocols.server.outputs.markGammaDirty(event.output);
    }

    fn onInhibitor(
        protocols: *Protocols,
        inhibitor: *wlr.KeyboardShortcutsInhibitorV1,
    ) void {
        protocols.syncInhibitors();
        if (inhibitor.active) protocols.server.keybinds.cancelPending();
    }

    fn onKeyboardFocus(
        protocols: *Protocols,
        _: *wlr.Seat.event.KeyboardFocusChange,
    ) void {
        protocols.syncInhibitors();
    }

    fn syncInhibitors(protocols: *Protocols) void {
        const manager = protocols.shortcuts_inhibit orelse return;
        const focused = protocols.server.input.seat.keyboard_state.focused_surface;
        var iterator = manager.inhibitors.iterator(.forward);
        while (iterator.next()) |inhibitor| {
            const want = inhibitor.seat == protocols.server.input.seat and
                inhibitor.surface == focused;
            if (want and !inhibitor.active) {
                wlr.KeyboardShortcutsInhibitorV1.activate(inhibitor);
            } else if (!want and inhibitor.active) {
                wlr.KeyboardShortcutsInhibitorV1.deactivate(inhibitor);
            }
        }
    }

    fn onCursorShape(
        protocols: *Protocols,
        event: *wlr.CursorShapeManagerV1.event.RequestSetShape,
    ) void {
        const seat = protocols.server.input.seat;
        if (seat.pointer_state.focused_client != event.seat_client) return;
        protocols.server.input.cursor.setShapeName(
            wlr.CursorShapeManagerV1.shapeName(event.shape),
        );
    }

    fn onConstraint(protocols: *Protocols, constraint: *wlr.PointerConstraintV1) void {
        protocols.server.input.cursor.onNewConstraint(constraint);
    }

    fn onOutputApply(protocols: *Protocols, configuration: *wlr.OutputConfigurationV1) void {
        protocols.handleOutputConfig(configuration, false);
    }

    fn onOutputTest(protocols: *Protocols, configuration: *wlr.OutputConfigurationV1) void {
        protocols.handleOutputConfig(configuration, true);
    }

    fn handleOutputConfig(
        protocols: *Protocols,
        configuration: *wlr.OutputConfigurationV1,
        test_only: bool,
    ) void {
        const server = protocols.server;
        defer configuration.destroy();
        const states = configuration.buildState() catch {
            configuration.sendFailed();
            return;
        };
        defer {
            for (states) |*state| state.base.finish();
            std.c.free(@ptrCast(states.ptr));
        }
        var positions: output_mod.OutputPositions = @splat(null);
        var iterator = configuration.heads.iterator(.forward);
        while (iterator.next()) |head| {
            const state = head.state;
            const id = server.outputs.idOf(state.output) orelse {
                configuration.sendFailed();
                return;
            };
            if (state.enabled) positions[id] = .{ .pixels = .{ .x = state.x, .y = state.y } };
        }
        if (server.outputs.apply(states, positions, test_only)) {
            configuration.sendSucceeded();
        } else {
            configuration.sendFailed();
        }
    }

    fn onSetTag(_: *Protocols, event: *wlr.XdgToplevelTagManagerV1.event.SetTag) void {
        const data = event.toplevel.base.data orelse return;
        const view: *View = @ptrCast(@alignCast(data));
        view.setTag(std.mem.span(event.tag));
    }

    fn onSetIcon(
        _: *Protocols,
        event: *fx.c.struct_wlr_xdg_toplevel_icon_manager_v1_set_icon_event,
    ) void {
        const raw_toplevel: ?*wlr.XdgToplevel = @ptrCast(event.toplevel);
        const toplevel = raw_toplevel orelse return;
        const data = toplevel.base.data orelse return;
        const view: *View = @ptrCast(@alignCast(data));
        const raw_icon: ?*fx.c.struct_wlr_xdg_toplevel_icon_v1 = @ptrCast(event.icon);
        const name: ?[]const u8 = if (raw_icon) |icon| blk: {
            const raw_name: ?[*:0]const u8 = @ptrCast(icon.name);
            break :blk if (raw_name) |text| std.mem.span(text) else null;
        } else null;
        view.setIcon(name);
    }
};
