const std = @import("std");
const Server = @import("server.zig").Server;
const View = @import("shell/view.zig").View;
const ffi = @import("ffi/wlroots.zig");
const wlr = ffi.wlr;
const types = @import("wm/types.zig");
const ViewRef = types.ViewRef;
const focus_util = @import("wm/focus.zig");
const schema = @import("config/schema.zig");

pub const Controller = struct {
    policy_focused: ?ViewRef = null,
    keyboard_view: ?ViewRef = null,
    layer_focus: ?*wlr.Surface = null,
    override_focus: ?ViewRef = null,

    pub fn focusOverride(self: *Controller, server: *Server, view: *View) void {
        self.override_focus = view.ref;
        server.changed();
    }

    pub fn focusLayer(self: *Controller, server: *Server, surface: *wlr.Surface) void {
        if (server.layer.keyboardTarget(surface)) {
            self.layer_focus = surface;
            self.override_focus = null;
            server.changed();
        }
    }

    pub fn forgetView(self: *Controller, old: ViewRef) void {
        if (focus_util.eql(self.override_focus, old)) self.override_focus = null;
    }

    pub fn forgetLayer(self: *Controller, surface: *wlr.Surface) void {
        if (self.layer_focus == surface) self.layer_focus = null;
    }

    pub fn dismissSoft(self: *Controller) void {
        self.layer_focus = null;
        self.override_focus = null;
    }

    pub fn exclusiveApp(self: *const Controller, server: *const Server) ?*const schema.ExclusiveApp {
        const ref = self.keyboard_view orelse return null;
        const view = server.resolve(ref) orelse return null;
        const app_id = view.appId() orelse return null;
        return schema.exclusiveAppFor(&server.config, std.mem.span(app_id));
    }

    fn overrideSurface(self: *const Controller, server: *const Server) ?*wlr.Surface {
        if (server.policy.active_output == null) return null;
        const reference = self.override_focus orelse return null;
        const view = server.resolve(reference) orelse return null;
        return view.surface;
    }

    fn selectedSurface(self: *const Controller, server: *const Server) ?*wlr.Surface {
        const reference = self.policy_focused orelse return null;
        const place = server.policy.placement(reference) orelse return null;
        if (!place.visible) return null;
        const view = server.resolve(reference) orelse return null;
        const surface = view.surface orelse return null;
        return if (surface.mapped) surface else null;
    }

    pub fn sync(self: *Controller, server: *Server) void {
        if (!focus_util.eql(self.policy_focused, server.policy.focus.current)) {
            self.dismissSoft();
            self.policy_focused = server.policy.focus.current;
        }
        const seat = server.input.seat;
        if (seat.keyboardHasGrab()) return;
        const current = seat.keyboard_state.focused_surface;
        const grabbed = server.protocols.focus_grab.target(current);
        if (self.layer_focus) |surface| {
            if (!server.layer.keyboardTarget(surface)) self.layer_focus = null;
        }
        const managed = self.selectedSurface(server);
        const target = server.layer.exclusiveTarget(current) orelse grabbed orelse
            self.overrideSurface(server) orelse self.layer_focus orelse managed;

        if (target != current) {
            server.keybinds.cancelPending();
            server.input.focus(target);
        }

        var activated_view: ?*View = null;
        if (target) |surface| {
            if (View.fromSurface(surface)) |view| {
                if (view.window != null and !view.unmanaged) activated_view = view;
            }
        }
        const activated: ?ViewRef = if (activated_view) |view| view.ref else null;
        if (focus_util.eql(self.keyboard_view, activated)) return;
        if (self.keyboard_view) |previous| {
            if (server.resolve(previous)) |view| view.activate(false);
        }
        self.keyboard_view = activated;
        if (activated_view) |view| {
            view.urgent = false;
            view.activate(true);
        }
    }
};
