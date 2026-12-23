const std = @import("std");
const drag = @import("input/drag.zig");
const ffi = @import("ffi/wlroots.zig");
const fx = @import("ffi/scene_fx.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;

extern "c" fn wl_display_set_default_max_buffer_size(
    display: *wl.Server,
    max_buffer_size: usize,
) void;
const Input = @import("input/seat.zig").Input;
const Keybinds = @import("input/keybinds.zig").Keybinds;
const Xdg = @import("shell/xdg.zig").Shell;
const Decoration = @import("shell/decoration.zig").Decoration;
const Xwayland = @import("shell/xwayland.zig").Shell;
const LayerShell = @import("shell/layer.zig").Shell;
const View = @import("shell/view.zig").View;
const ToplevelDrag = @import("shell/toplevel_drag.zig").Manager;
const wm = @import("wm/workspace.zig");
const types = @import("wm/types.zig");
const Box = types.Box;
const ViewRef = types.ViewRef;
const scene = @import("render/scene.zig");
const boxes = @import("render/boxes.zig");
const animator_mod = @import("render/animator.zig");
const Animator = animator_mod.Animator;
const lifetime = @import("lifetime.zig");
const config_load = @import("config/load.zig");
const config = @import("config/schema.zig");
const config_rules = @import("config/rules.zig");
const ConfigWatcher = @import("config/watch.zig").Watcher;
const rules = @import("wm/rules.zig");
const ipc_mod = @import("ipc/server.zig");
const Protocols = @import("protocols/root.zig").Protocols;
const Outputs = @import("output.zig").Outputs;
const FocusController = @import("focus.zig").Controller;
const vram = @import("vram.zig");

extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

const views_max = 512;

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    display: *wl.Server,
    backend: ?*wlr.Backend,
    session: ?*wlr.Session,
    renderer: *wlr.Renderer,
    allocator: *wlr.Allocator,
    layout: *wlr.OutputLayout,
    scene: scene.Scene,
    input: Input,
    keybinds: Keybinds = .{},
    xdg: Xdg,
    decoration: Decoration,
    xwayland: Xwayland,
    layer: LayerShell,
    toplevel_drag: ToplevelDrag,
    config: config.Config,
    rules: config_rules.Set = .{},
    config_watch: ConfigWatcher = .{},
    ipc: ipc_mod.Ipc,
    protocols: Protocols,
    outputs: Outputs = undefined,
    focus: FocusController = .{},
    animator: Animator = .{},
    retired: lifetime.Queue,
    views: std.AutoHashMapUnmanaged(u64, *View) = .empty,
    next_view_id: u64 = 1,
    policy: wm.Policy = .{},
    drag_origin: ?struct { output: wm.OutputId, geometry: wm.OutputGeometry } = null,
    refresh_pointer: bool = false,
    project_idle: ?*wl.EventSource = null,
    dirty: bool = true,
    stopping: bool = false,
    new_input: wl.Listener(*wlr.InputDevice) = ffi.bind(Server, "new_input", onInput),
    backend_destroy: wl.Listener(*wlr.Backend) = ffi.bind(Server, "backend_destroy", onBackendDestroy),
    session_active: wl.Listener(void) = ffi.bind(Server, "session_active", onSessionActive),

    pub fn init(server: *Server, process_init: std.process.Init) !void {
        const gpa = process_init.gpa;
        fx.c.wlr_log_init(fx.c.WLR_INFO, null);
        const display = try wl.Server.create();
        errdefer display.destroy();
        // Default 4 KiB client buffer overflows on 1000Hz+ mice during brief client stalls.
        wl_display_set_default_max_buffer_size(display, 1024 * 1024);
        const loop = display.getEventLoop();
        var session: ?*wlr.Session = null;
        const backend = try wlr.Backend.autocreate(loop, &session);
        errdefer if (session) |object| object.destroy();
        errdefer backend.destroy();
        const renderer = try fx.createForBackend(backend);
        errdefer renderer.destroy();
        const allocator = try wlr.Allocator.autocreate(backend, renderer);
        errdefer allocator.destroy();
        const layout = try wlr.OutputLayout.create(display);
        errdefer layout.destroy();
        const compositor = try wlr.Compositor.create(display, 6, renderer);
        try renderer.initWlShm(display);
        _ = try wlr.Subcompositor.create(display);
        _ = try wlr.DataDeviceManager.create(display);

        server.* = .{
            .gpa = gpa,
            .io = process_init.io,
            .display = display,
            .backend = backend,
            .session = session,
            .renderer = renderer,
            .allocator = allocator,
            .layout = layout,
            .scene = undefined,
            .input = undefined,
            .xdg = undefined,
            .decoration = undefined,
            .xwayland = undefined,
            .layer = undefined,
            .toplevel_drag = .{ .server = server },
            .config = undefined,
            .ipc = .{},
            .protocols = undefined,
            .retired = .{ .gpa = gpa, .loop = loop },
        };
        server.keybinds.init(server);
        config_load.load(process_init.io, gpa, &server.config);
        errdefer server.config.deinit();
        server.rules.compile(gpa, &server.config);
        errdefer server.rules.deinit(gpa);
        server.policy.workspace_count = server.config.workspaces;
        server.policy.setGaps(server.config.gaps);
        try server.scene.init();
        errdefer server.scene.deinit();
        try server.layer.init(server);
        errdefer server.layer.deinit();
        try server.input.init(server);
        errdefer server.input.deinit();
        try server.toplevel_drag.init(server);
        errdefer server.toplevel_drag.deinit();
        try server.xdg.init(server);
        errdefer server.xdg.deinit();
        try server.decoration.init(server);
        errdefer server.decoration.deinit();
        try server.xwayland.init(server, compositor);
        errdefer server.xwayland.deinit();
        try server.protocols.init(server);
        errdefer server.protocols.deinit();
        server.outputs.init(server);
        errdefer server.outputs.deinit();
        server.protocols.sync();

        backend.events.new_input.add(&server.new_input);
        backend.events.destroy.add(&server.backend_destroy);
        if (session) |object| object.events.active.add(&server.session_active);
    }

    pub fn run(server: *Server) !void {
        const loop = server.display.getEventLoop();
        const sigint = try loop.addSignal(
            *Server,
            @intCast(@backingInt(std.posix.SIG.INT)),
            stop,
            server,
        );
        defer sigint.remove();
        const sigterm = try loop.addSignal(
            *Server,
            @intCast(@backingInt(std.posix.SIG.TERM)),
            stop,
            server,
        );
        defer sigterm.remove();
        const sighup = try loop.addSignal(
            *Server,
            @intCast(@backingInt(std.posix.SIG.HUP)),
            reloadSignal,
            server,
        );
        defer sighup.remove();
        var socket_buffer: [11]u8 = undefined;
        const socket = try server.display.addSocketAuto(&socket_buffer);
        // A client may run with a different XDG_RUNTIME_DIR than the compositor
        // (the integration harness does); an absolute path still reaches us.
        var display_buffer: [512]u8 = undefined;
        const display: [:0]const u8 = if (std.c.getenv("XDG_RUNTIME_DIR")) |runtime|
            std.mem.printSentinel(
                &display_buffer,
                "{s}/{s}",
                .{ std.mem.span(runtime), socket },
                0,
            ) catch socket
        else
            socket;
        _ = ffi.setenv("WAYLAND_DISPLAY", display.ptr, 1);
        server.ipc.init(server, socket) catch |err|
            std.log.warn("ipc: disabled: {t}", .{err});
        server.config_watch.start(server);
        try server.backend.?.start();
        if (server.backend == null) return error.BackendStopped;
        server.runStartup();
        server.project();
        std.log.info("WAYLAND_DISPLAY={s}", .{display});
        server.display.run();
    }

    pub fn deinit(server: *Server) void {
        server.stopping = true;
        server.clearIdle();
        server.keybinds.deinit();
        server.config_watch.deinit();
        server.ipc.deinit();
        server.toplevel_drag.deinit();
        server.xwayland.deinit();
        server.display.destroyClients();
        server.protocols.deinit();
        server.decoration.deinit();
        server.xdg.deinit();
        std.debug.assert(server.views.count() == 0);
        server.views.deinit(server.gpa);

        server.outputs.unlinkBackend();
        ffi.unlinkAll(server);
        if (server.backend) |backend| backend.destroy();
        if (server.session) |session| session.destroy();
        server.layer.deinit();
        server.outputs.deinit();
        server.input.deinit();
        server.rules.deinit(server.gpa);
        server.config.deinit();
        server.animator.deinit(server.gpa);
        server.layout.destroy();
        server.scene.deinit();
        server.allocator.destroy();
        server.renderer.destroy();
        server.retired.deinit();
        server.display.destroy();
    }

    pub fn createView(server: *Server) !*View {
        if (server.views.count() >= views_max) return error.ViewLimit;
        const view = try server.gpa.create(View);
        errdefer server.gpa.destroy(view);
        const id = server.next_view_id;
        server.next_view_id += 1;
        view.* = .{ .server = server, .ref = .{ .id = id }, .role = undefined };
        try server.views.putNoClobber(server.gpa, id, view);
        return view;
    }

    pub fn resolve(server: *const Server, reference: ViewRef) ?*View {
        const view = server.views.get(reference.id) orelse return null;
        if (!view.ref.eql(reference) or view.window == null) return null;
        return view;
    }

    pub fn mapView(server: *Server, view: *View) void {
        if (view.unmanaged) {
            server.changed();
            return;
        }
        if (server.policy.activeWorkspace() == null) {
            view.pending_map = true;
            server.changed();
            return;
        }
        view.pending_map = false;
        server.refreshRelations();
        if (!server.policy.apply(.{ .map = server.mapRequest(view) })) {
            std.log.warn("no workspace slot for view {d}", .{view.ref.id});
            server.changed();
            return;
        }
        // A fullscreen request can arrive before the first commit, when the
        // surface is not mapped yet; apply the recorded request now.
        switch (view.role) {
            .xdg => |xdg| if (xdg.object.requested.fullscreen and !view.fullscreenDenied()) {
                server.dispatch(.{ .toggle_fullscreen = view.ref });
            },
            .x11 => |x11| if ((view.pending_fullscreen or x11.object.fullscreen) and
                !view.fullscreenDenied())
            {
                view.pending_fullscreen = false;
                server.dispatch(.{ .toggle_fullscreen = view.ref });
            },
        }
        server.changed();
    }

    // Window rules and auto-float run before the view is tiled or focused, so a
    // rule-floated window never joins the tree and a skip-focus map never steals focus.
    fn mapRequest(server: *Server, view: *View) wm.MapRequest {
        const result = config_rules.matchRules(
            &server.rules,
            &server.config,
            view.appId(),
            view.title(),
            view.tagZ(),
        );
        var request: wm.MapRequest = .{
            .view = view.ref,
            .focus = !result.skip_focus,
            .pinned = result.pinned,
        };
        const auto = view.autoFloat();
        if (result.floating or auto) {
            if (auto and result.width <= 0 and result.height <= 0 and
                result.x < 0 and view.committed_box.hasArea())
            {
                const border = 2 * @max(0, server.config.style.border_width);
                request.float = rules.box(
                    server.policy.activeArea(),
                    view.committed_box.width + border,
                    view.committed_box.height + border,
                    -1,
                    -1,
                    .{},
                );
            } else {
                request.float = rules.box(
                    server.policy.activeArea(),
                    result.width,
                    result.height,
                    result.x,
                    result.y,
                    view.limits(),
                );
            }
        }
        if (server.toplevel_drag.adopt(view, request.float != null)) |box| {
            request.float = box;
            request.focus = false;
        }
        return request;
    }

    pub fn forgetView(server: *Server, old: ViewRef) void {
        server.cancelViewDrag(old);
        server.input.cursor.forgetView(old);
        server.focus.forgetView(old);
        server.dispatch(.{ .unmap = old });
    }

    pub fn closeFocused(server: *Server) void {
        const target = server.policy.focus.current orelse return;
        if (server.resolve(target)) |view| view.close();
    }

    pub fn toggleFloatingFocused(server: *Server) void {
        const target = server.policy.focus.current orelse return;
        const view = server.resolve(target) orelse return;
        const place = server.policy.placement(target) orelse return;
        if (place.mode == .floating) view.float_box = place.assigned_box;
        server.dispatch(.{ .toggle_float = .{ .view = target, .box = view.float_box } });
    }

    pub fn toggleFullscreenFocused(server: *Server) void {
        const target = server.policy.focus.current orelse return;
        const view = server.resolve(target) orelse return;
        const place = server.policy.placement(target) orelse return;
        if (place.mode == .fullscreen) {
            view.denyFullscreen();
        } else {
            view.allowFullscreen();
        }
        server.dispatch(.{ .toggle_fullscreen = target });
    }

    pub fn togglePinFocused(server: *Server) void {
        const target = server.policy.focus.current orelse return;
        server.dispatch(.{ .pin_view = target });
    }

    pub fn reload(server: *Server) void {
        var next: config.Config = .{};
        config_load.load(server.io, server.gpa, &next);
        server.swapConfig(&next);
        std.log.info("config: reloaded", .{});
    }

    pub fn swapConfig(server: *Server, next: *config.Config) void {
        server.keybinds.cancelPending();
        server.config.deinit();
        server.config = next.*;
        next.* = .{};
        server.applyConfig();
    }

    pub fn applyConfig(server: *Server) void {
        server.rules.compile(server.gpa, &server.config);
        server.policy.workspace_count = server.config.workspaces;
        server.policy.setGaps(server.config.gaps);
        server.applyEnv();
        server.input.reapplyConfig();
        server.input.cursor.reloadTheme() catch |err|
            std.log.warn("cursor: theme reload failed: {t}", .{err});
        server.outputs.applyWorkspaceHomes();
        server.outputs.applyConfigs();
        server.policy.refreshOutputs();
        server.checkDrag();
        server.changed();
    }

    fn applyEnv(server: *Server) void {
        for (server.config.env.items) |item| {
            _ = ffi.setenv(item.name.ptr, item.value.ptr, 1);
        }
        vram.sync(server.io, server.gpa, server.config.vram_limits.items);
        if (server.config.cursor_theme.len != 0)
            _ = ffi.setenv("XCURSOR_THEME", server.config.cursor_theme.ptr, 1);
        if (server.config.cursor_size > 0) {
            var buffer: [16]u8 = undefined;
            const text = std.mem.printSentinel(
                &buffer,
                "{d}",
                .{server.config.cursor_size},
                0,
            ) catch return;
            _ = ffi.setenv("XCURSOR_SIZE", text.ptr, 1);
        }
    }

    // Double fork so the command reparents to init; reset the signal mask and
    // dispositions first, or a blocked SIGINT leaks into every spawned shell.
    pub fn spawn(_: *Server, cmd: []const u8) void {
        if (cmd.len == 0) return;
        if (std.mem.findScalar(u8, cmd, 0) != null) return;
        var buffer: [512]u8 = undefined;
        const command = std.mem.printSentinel(&buffer, "{s}", .{cmd}, 0) catch {
            std.log.warn("spawn: command exceeds {d} bytes", .{buffer.len - 1});
            return;
        };
        const pid = std.c.fork();
        if (pid < 0) return;
        if (pid == 0) {
            const empty = std.os.linux.sigemptyset();
            _ = std.os.linux.sigprocmask(std.os.linux.SIG.SETMASK, &empty, null);
            const default_action: std.os.linux.Sigaction = .{
                .handler = .{ .handler = std.os.linux.SIG.DFL },
                .mask = empty,
                .flags = 0,
            };
            const SigInt = std.meta.BackingInt(std.os.linux.SIG);
            for (1..std.os.linux.NSIG) |raw| {
                const sig: std.os.linux.SIG = @fromBackingInt(@as(SigInt, @intCast(raw)));
                if (sig == .KILL or sig == .STOP) continue;
                _ = std.os.linux.sigaction(sig, &default_action, null);
            }
            _ = std.c.setsid();
            if (std.c.fork() == 0) {
                const argv = [_:null]?[*:0]const u8{ "sh", "-c", command.ptr };
                _ = execv("/bin/sh", &argv);
                std.c._exit(127);
            }
            std.c._exit(0);
        }
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
    }

    pub fn runStartup(server: *Server) void {
        server.applyEnv();
        for (server.config.exec_once.items) |command| spawn(server, command);
    }

    pub fn viewById(server: *const Server, id_text: []const u8) ?*View {
        var iterator = server.views.valueIterator();
        while (iterator.next()) |entry| {
            const view = entry.*;
            if (view.window == null) continue;
            if (view.ipcId()) |id| {
                if (std.mem.eql(u8, id, id_text)) return view;
            }
        }
        const id = std.fmt.parseInt(u64, id_text, 10) catch return null;
        const view = server.views.get(id) orelse return null;
        if (view.window == null) return null;
        return view;
    }

    pub fn markUrgent(server: *Server, surface: *wlr.Surface, hidden_only: bool) void {
        const view = View.fromSurface(surface) orelse return;
        if (server.focus.policy_focused) |focused| {
            if (focused.eql(view.ref)) return;
        }
        if (hidden_only) {
            const place = server.policy.placement(view.ref) orelse return;
            if (place.visible) return;
        }
        if (view.urgent) return;
        view.urgent = true;
        server.changed();
    }

    pub fn bell(server: *Server, surface: ?*wlr.Surface) void {
        if (surface) |hit| {
            if (View.fromSurface(hit)) |view| {
                server.markUrgent(hit, false);
                server.ipc.bell(.{
                    .app_id = if (view.appId()) |app_id| std.mem.span(app_id) else "",
                    .title = if (view.title()) |title| std.mem.span(title) else "",
                    .workspace = if (server.policy.placement(view.ref)) |place|
                        place.workspace + 1
                    else
                        0,
                });
                server.changed();
                return;
            }
        }
        server.ipc.bell(null);
        server.changed();
    }

    fn viewParent(view: *const View) ?*View {
        switch (view.role) {
            .xdg => |xdg| {
                const parent = xdg.object.parent orelse return null;
                const data = parent.base.data orelse return null;
                return @ptrCast(@alignCast(data));
            },
            .x11 => |x11| {
                const parent = x11.object.parent orelse return null;
                const data = parent.data orelse return null;
                return @ptrCast(@alignCast(data));
            },
        }
    }

    fn refreshRelations(server: *Server) void {
        server.policy.clearRelations();
        var iterator = server.views.valueIterator();
        while (iterator.next()) |entry| {
            const view = entry.*;
            if (view.window == null or view.unmanaged) continue;
            const parent = viewParent(view) orelse continue;
            if (parent.window == null) continue;
            server.policy.addRelation(view.ref, parent.ref, view.modal());
        }
    }

    fn descendsFrom(child: *const View, ancestor: *const View) bool {
        var current: *const View = child;
        for (0..8) |_| {
            current = viewParent(current) orelse return false;
            if (current == ancestor) return true;
        }
        return false;
    }

    fn raiseTransients(server: *Server, view: *const View) void {
        var iterator = server.views.valueIterator();
        while (iterator.next()) |entry| {
            const child = entry.*;
            const window = child.window orelse continue;
            if (!descendsFrom(child, view)) continue;
            fx.c.wlr_scene_node_raise_to_top(&window.root.node);
        }
    }

    pub fn focusWindow(server: *Server, view: *View) bool {
        if (view.unmanaged) return false;
        server.refreshRelations();
        if (!server.policy.showView(view.ref)) return false;
        server.focus.dismissSoft();
        server.checkDrag();
        server.changed();
        return true;
    }

    pub fn moveWindow(server: *Server, view: *View, workspace: wm.WorkspaceId) bool {
        if (view.unmanaged) return false;
        server.cancelViewDrag(view.ref);
        if (!server.policy.moveView(view.ref, workspace)) return false;
        server.changed();
        return true;
    }

    pub fn dispatch(server: *Server, command: wm.Command) void {
        switch (command) {
            .toggle_float => |request| server.cancelViewDrag(request.view),
            .toggle_fullscreen, .pin_view, .tile_view => |view| server.cancelViewDrag(view),
            .float_view => |request| server.cancelViewDrag(request.view),
            else => {},
        }
        server.refreshRelations();
        if (!server.policy.apply(command)) return;
        server.checkDrag();
        if (command == .focus or command == .select) server.focus.dismissSoft();
        if (command == .select) server.outputs.warpToActive();
        server.changed();
    }

    pub fn floatStartBox(server: *const Server, view: *const View, assigned: Box) Box {
        if (!view.settled() or !view.committed_box.hasArea()) return assigned;
        return boxes.derive(
            assigned,
            view.committed_box,
            .floating,
            server.config.style.border_width,
            null,
        ).visual_box;
    }

    pub fn beginDrag(server: *Server, button: drag.Button, view: ViewRef, place: wm.Placement, options: struct {
        start: Box,
        offset: drag.Point,
        action: drag.Action,
        edges: drag.Edges,
    }) bool {
        const tracker = &server.input.cursor.tracker;
        if (place.mode == .floating) {
            if (!tracker.beginFloat(
                button,
                view,
                options.offset,
                options.action,
                options.start,
                options.edges,
            )) return false;
        } else {
            if (!tracker.beginAction(button, view, options.offset, options.action)) return false;
            if (options.action == .move) {
                const lifted = server.policy.apply(.{ .begin_drag = .{
                    .view = view,
                    .box = place.assigned_box,
                } });
                if (!lifted) unreachable;
            }
        }
        const output = place.output.?;
        const screen = server.policy.screens[output].?;
        server.drag_origin = .{
            .output = output,
            .geometry = .{ .area = screen.area, .full = screen.full },
        };
        server.changed();
        return true;
    }

    pub fn releaseDragButton(server: *Server, button: drag.Button) bool {
        const pointer = &server.input.cursor;
        switch (pointer.tracker.release(button)) {
            .forward => return false,
            .stale => {},
            .drop => server.finishDrag(.{ .x = pointer.object.x, .y = pointer.object.y }),
        }
        return true;
    }

    pub fn forgetDragPointer(server: *Server, id: u64) void {
        if (server.input.cursor.tracker.forgetPointer(id)) server.finishDrag(null);
    }

    fn cancelViewDrag(server: *Server, view: ViewRef) void {
        const active = server.input.cursor.tracker.active orelse return;
        if (active.view.eql(view)) server.finishDrag(null);
    }

    pub fn checkDrag(server: *Server) void {
        const active = server.input.cursor.tracker.active orelse return;
        const origin = server.drag_origin.?;
        if (server.policy.placement(active.view)) |place| {
            if (place.visible and place.output == origin.output) {
                const screen = server.policy.screens[origin.output].?;
                const geometry: wm.OutputGeometry = .{ .area = screen.area, .full = screen.full };
                if (std.meta.eql(geometry, origin.geometry)) return;
            }
        }
        server.finishDrag(null);
    }

    fn finishDrag(server: *Server, drop: ?drag.Point) void {
        const tracker = &server.input.cursor.tracker;
        const active = tracker.active orelse return;
        if (active.action == .move and active.float_box == null) {
            const finished = if (drop) |point| server.policy.apply(.{ .end_drag = .{
                .view = active.view,
                .x = point.x,
                .y = point.y,
            } }) else server.policy.apply(.cancel_drag);
            if (!finished) unreachable;
        }
        tracker.cancel();
        server.drag_origin = null;
        server.refresh_pointer = true;
        server.changed();
    }

    pub fn resizeDrag(server: *Server, view: ViewRef, dx: f64, dy: f64) void {
        if (!server.policy.apply(.{ .resize_drag = .{ .view = view, .dx = dx, .dy = dy } })) return;
        server.changed();
    }

    pub fn floatDrag(server: *Server, view: ViewRef, box: Box) void {
        if (!server.policy.apply(.{ .place_float = .{ .view = view, .box = box } })) return;
        server.changed();
    }

    pub fn surfaceVisible(server: *const Server, surface: *wlr.Surface) bool {
        if (!surface.mapped) return false;
        var root = surface.getRootSurface();
        for (0..256) |_| {
            if (!root.mapped) return false;
            const xdg = wlr.XdgSurface.tryFromWlrSurface(root) orelse break;
            if (xdg.role != .popup) break;
            const popup = xdg.role_data.popup orelse return false;
            root = (popup.parent orelse return false).getRootSurface();
        }
        if (wlr.LayerSurfaceV1.tryFromWlrSurface(root)) |layer| {
            const output = layer.output orelse return false;
            return output.enabled and server.layout.get(output) != null;
        }
        const view = View.fromSurface(root) orelse return false;
        if (view.window == null) return false;
        if (view.unmanaged) return server.policy.active_output != null;
        const place = server.policy.placement(view.ref) orelse return false;
        return place.visible;
    }

    pub fn changed(server: *Server) void {
        server.dirty = true;
        if (server.stopping or server.project_idle != null) return;
        server.project_idle = server.display.getEventLoop().addIdle(
            *Server,
            onProject,
            server,
        ) catch {
            server.outputs.wakeAll();
            return;
        };
    }

    fn clearIdle(server: *Server) void {
        if (server.project_idle) |source| source.remove();
        server.project_idle = null;
    }

    fn onProject(server: *Server) void {
        server.project_idle = null;
        server.project();
    }

    pub fn project(server: *Server) void {
        if (!server.dirty or server.stopping) return;
        // Converge nested state changes (pending maps, pointer refocus) in a
        // bounded number of passes without discarding a late dirty flag.
        for (0..4) |_| {
            if (!server.dirty or server.stopping) break;
            server.clearIdle();
            server.dirty = false;
            server.outputs.syncGeometry();
            for (server.outputs.slots, 0..) |slot, index| {
                const output = slot.live orelse continue;
                const id: wm.OutputId = @intCast(index);
                const screen = server.policy.screens[id] orelse {
                    output.visible_workspace = null;
                    Animator.clearWorkspace(output);
                    server.scene.hideOutput(id);
                    continue;
                };
                const visible = screen.visible;
                if (visible != output.visible_workspace) {
                    if (output.visible_workspace) |previous| {
                        if (visible) |next| {
                            Animator.beginWorkspaceTransition(server, output, previous, next);
                        }
                    }
                    output.visible_workspace = visible;
                }
                server.scene.positionOutput(id, output.scene_output, screen.full);
                server.scene.projectOutput(id, visible);
            }
            server.focus.sync(server);
            var iterator = server.views.valueIterator();
            while (iterator.next()) |entry| {
                server.projectView(entry.*);
            }
            for (server.outputs.slots) |slot| {
                const output = slot.live orelse continue;
                if (output.ws_pending_next) Animator.finishWorkspaceCapture(server, output);
            }
            if (server.refresh_pointer) {
                server.refresh_pointer = false;
                server.input.cursor.refreshAfterTransition();
            }
        }
        server.protocols.sync();
        server.ipc.publish();
    }

    pub fn projectView(server: *Server, view: *View) void {
        const window = if (view.window) |*node| node else return;
        if (view.unmanaged) {
            if (server.policy.active_output == null) {
                window.hide();
                return;
            }
            const pose = boxes.derive(.{}, view.committed_box, .override_redirect, 0, null);
            window.project(
                server.scene.layer(.xwayland_override_redirect),
                pose,
                .{ .mode = .override_redirect },
                server.config.style,
            );
            return;
        }
        const place = server.policy.placement(view.ref) orelse {
            window.hide();
            return;
        };
        view.configure(place.assigned_box, place.mode);
        if (!place.visible) {
            window.hide();
            view.anim_prev_box = null;
            return;
        }
        const lift = if (place.mode == .tiled) server.input.cursor.lift(view.ref) else null;
        Animator.trackGeometry(server, view, place, lift);
        const style = server.config.style;
        const border = if (place.mode == .fullscreen) 0 else style.border_width;
        var assigned = place.assigned_box;
        if (lift == null and place.mode != .fullscreen) {
            assigned.x += view.anim_slide_x;
            assigned.y += view.anim_slide_y;
            assigned.width = @max(1, assigned.width + view.anim_slide_w);
            assigned.height = @max(1, assigned.height + view.anim_slide_h);
        }
        if (place.mode == .tiled and lift == null and view.settled()) {
            assigned = boxes.fitContent(
                assigned,
                view.committed_box.width,
                view.committed_box.height,
                border,
            );
        }
        var pose = boxes.derive(assigned, view.committed_box, boxMode(place.mode), border, lift);
        if (view.anim_scale != 1 and pose.visual_box.hasArea())
            pose.visual_box = animator_mod.scaleBox(pose.visual_box, view.anim_scale);
        const parent = server.scene.viewTree(place) orelse {
            window.hide();
            return;
        };
        const focused = if (server.focus.policy_focused) |reference|
            reference.eql(view.ref)
        else
            false;
        const look = scene.Look{
            .mode = boxMode(place.mode),
            .focused = focused,
            .alpha = view.anim_alpha,
            .scale = view.anim_scale,
        };
        window.project(
            if (lift != null) server.scene.layer(.lifted_view) else parent,
            pose,
            look,
            style,
        );
        if (place.mode != .tiled) server.raiseTransients(view);
    }

    pub fn applyEffects(server: *Server, output_id: wm.OutputId) void {
        var iterator = server.views.valueIterator();
        while (iterator.next()) |entry| {
            const view = entry.*;
            if (view.window == null) continue;
            const place = server.policy.placement(view.ref) orelse continue;
            if (!place.visible or place.output != output_id) continue;
            view.applyEffects();
        }
    }

    fn onInput(server: *Server, device: *wlr.InputDevice) void {
        server.input.addDevice(device) catch |err| std.log.err("cannot add input: {t}", .{err});
    }

    fn onSessionActive(server: *Server) void {
        const session = server.session orelse return;
        if (!session.active or server.stopping) return;
        server.outputs.markLayoutChanged();
        server.outputs.wakeAll();
    }

    fn onBackendDestroy(server: *Server, _: *wlr.Backend) void {
        server.outputs.unlinkBackend();
        ffi.unlinkAll(server);
        server.backend = null;
        server.display.terminate();
    }

    fn stop(_: c_int, server: *Server) c_int {
        server.display.terminate();
        return 0;
    }

    fn reloadSignal(_: c_int, server: *Server) c_int {
        server.reload();
        return 0;
    }
};

fn boxMode(mode: types.Mode) boxes.Mode {
    return switch (mode) {
        .tiled => .tiled,
        .floating => .floating,
        .fullscreen => .fullscreen,
    };
}
