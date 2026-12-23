const std = @import("std");
const Server = @import("../server.zig").Server;
const View = @import("../shell/view.zig").View;
const ffi = @import("../ffi/wlroots.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;

pub const Handle = struct {
    view: *View,
    object: *wlr.ForeignToplevelHandleV1,
    output: ?*wlr.Output = null,
    request_activate: wl.Listener(*wlr.ForeignToplevelHandleV1.event.Activated) =
        ffi.bind(Handle, "request_activate", onActivate),
    request_close: wl.Listener(*wlr.ForeignToplevelHandleV1) =
        ffi.bind(Handle, "request_close", onClose),
    request_fullscreen: wl.Listener(*wlr.ForeignToplevelHandleV1.event.Fullscreen) =
        ffi.bind(Handle, "request_fullscreen", onFullscreen),

    fn init(gpa: std.mem.Allocator, manager: *wlr.ForeignToplevelManagerV1, view: *View) ?*Handle {
        const object = wlr.ForeignToplevelHandleV1.create(manager) catch return null;
        const handle = gpa.create(Handle) catch {
            object.destroy();
            return null;
        };
        handle.* = .{ .view = view, .object = object };
        object.events.request_activate.add(&handle.request_activate);
        object.events.request_close.add(&handle.request_close);
        object.events.request_fullscreen.add(&handle.request_fullscreen);
        return handle;
    }

    pub fn deinit(handle: *Handle, gpa: std.mem.Allocator) void {
        ffi.unlinkAll(handle);
        handle.object.destroy();
        gpa.destroy(handle);
    }

    fn onActivate(handle: *Handle, _: *wlr.ForeignToplevelHandleV1.event.Activated) void {
        _ = handle.view.server.focusWindow(handle.view);
    }

    fn onClose(handle: *Handle, _: *wlr.ForeignToplevelHandleV1) void {
        handle.view.close();
    }

    fn onFullscreen(
        handle: *Handle,
        event: *wlr.ForeignToplevelHandleV1.event.Fullscreen,
    ) void {
        const view = handle.view;
        const place = view.server.policy.placement(view.ref) orelse return;
        if (event.fullscreen != (place.mode == .fullscreen)) {
            view.server.dispatch(.{ .toggle_fullscreen = view.ref });
        }
    }
};

pub const Manager = struct {
    server: *Server,
    wlr_manager: ?*wlr.ForeignToplevelManagerV1 = null,
    ext_list: ?*wlr.ExtForeignToplevelListV1 = null,
    new_capture_request: wl.Listener(
        *wlr.ExtForeignToplevelImageCaptureSourceManagerV1.Request,
    ) = ffi.bind(Manager, "new_capture_request", onCaptureRequest),

    pub fn init(self: *Manager, server: *Server) !void {
        self.* = .{ .server = server };
        const display = server.display;
        self.wlr_manager = try wlr.ForeignToplevelManagerV1.create(display);
        self.ext_list = try wlr.ExtForeignToplevelListV1.create(display, 1);
        const capture = try wlr.ExtForeignToplevelImageCaptureSourceManagerV1.create(display, 1);
        capture.events.new_request.add(&self.new_capture_request);
    }

    pub fn deinit(self: *Manager) void {
        ffi.unlinkAll(self);
    }

    pub fn destroyView(self: *Manager, view: *View) void {
        if (view.foreign) |handle| {
            handle.deinit(self.server.gpa);
            view.foreign = null;
        }
        if (view.ext_foreign) |handle| {
            handle.destroy();
            view.ext_foreign = null;
        }
    }

    pub fn sync(self: *Manager) void {
        const server = self.server;
        const wlr_manager = self.wlr_manager orelse return;
        const ext_list = self.ext_list orelse return;

        var iterator = server.views.valueIterator();
        while (iterator.next()) |entry| {
            const view = entry.*;
            const mapped = view.window != null and !view.unmanaged;
            if (!mapped) {
                self.destroyView(view);
                continue;
            }
            if (view.foreign == null) {
                view.foreign = Handle.init(server.gpa, wlr_manager, view);
            }
            if (view.ext_foreign == null) {
                const state: wlr.ExtForeignToplevelHandleV1.State = .{
                    .title = view.title(),
                    .app_id = view.appId(),
                };
                view.ext_foreign = wlr.ExtForeignToplevelHandleV1.create(ext_list, &state) catch null;
            }
            if (view.foreign) |handle| {
                const obj = handle.object;
                if (view.title()) |title| {
                    if (obj.title == null or !std.mem.eql(u8, std.mem.span(obj.title.?), std.mem.span(title))) {
                        obj.setTitle(title);
                    }
                }
                if (view.appId()) |app| {
                    if (obj.app_id == null or !std.mem.eql(u8, std.mem.span(obj.app_id.?), std.mem.span(app))) {
                        obj.setAppId(app);
                    }
                }
                const activated = server.focus.keyboard_view != null and
                    server.focus.keyboard_view.?.eql(view.ref);
                if (obj.state.activated != activated) obj.setActivated(activated);

                const place = server.policy.placement(view.ref);
                const fullscreen = place != null and place.?.mode == .fullscreen;
                if (obj.state.fullscreen != fullscreen) obj.setFullscreen(fullscreen);

                const target_output: ?*wlr.Output = if (place) |p|
                    if (p.output) |id| server.outputs.objectOf(id) else null
                else
                    null;
                if (handle.output != target_output) {
                    if (handle.output) |old| obj.outputLeave(old);
                    if (target_output) |next| obj.outputEnter(next);
                    handle.output = target_output;
                }
            }
            if (view.ext_foreign) |handle| {
                const state: wlr.ExtForeignToplevelHandleV1.State = .{
                    .title = view.title(),
                    .app_id = view.appId(),
                };
                handle.updateState(&state);
            }
        }
    }

    fn onCaptureRequest(
        self: *Manager,
        request: *wlr.ExtForeignToplevelImageCaptureSourceManagerV1.Request,
    ) void {
        var iterator = self.server.views.valueIterator();
        while (iterator.next()) |entry| {
            const view = entry.*;
            if (view.ext_foreign != request.toplevel_handle) continue;
            const surface = view.surface orelse return;
            const source = view.captureSource(surface) orelse return;
            _ = request.accept(source);
            return;
        }
    }
};
