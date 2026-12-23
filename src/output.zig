const std = @import("std");
const Server = @import("server.zig").Server;
const ffi = @import("ffi/wlroots.zig");
const fx = @import("ffi/scene_fx.zig");
const wlr = ffi.wlr;
const wl = ffi.wl;
const wm = @import("wm/workspace.zig");
const types = @import("wm/types.zig");
const Box = types.Box;
const drag = @import("input/drag.zig");
const scene = @import("render/scene.zig");
const decor = @import("render/decor.zig");
const lifetime = @import("lifetime.zig");
const config = @import("config/schema.zig");
const wire = @import("ipc/wire.zig");

pub const OutputUpdate = struct {
    enabled: ?bool = null,
    transform: ?u8 = null,
    scale: ?f32 = null,
    mode: ?[]const u8 = null,
    position: ?[]const u8 = null,
};

pub const OutputPositions = [wm.outputs_max]?wire.Position;

pub const Slot = struct {
    name: ?[]const u8 = null,
    live: ?*Output = null,
};

pub const Outputs = struct {
    server: *Server,
    slots: [wm.outputs_max]Slot = @splat(.{}),
    heads_dirty: bool = true,
    layout_dirty: bool = true,
    new_output: wl.Listener(*wlr.Output) = ffi.bind(Outputs, "new_output", onOutput),
    layout_change: wl.Listener(*wlr.OutputLayout) =
        ffi.bind(Outputs, "layout_change", onLayoutChange),

    pub fn init(self: *Outputs, server: *Server) void {
        self.* = .{ .server = server };
        server.backend.?.events.new_output.add(&self.new_output);
        server.layout.events.change.add(&self.layout_change);
    }

    pub fn unlinkBackend(self: *Outputs) void {
        ffi.unlink(&self.new_output);
    }

    pub fn deinit(self: *Outputs) void {
        ffi.unlinkAll(self);
        for (&self.slots) |*slot| {
            std.debug.assert(slot.live == null);
            if (slot.name) |name| self.server.gpa.free(name);
            slot.name = null;
        }
    }

    pub fn markLayoutChanged(self: *Outputs) void {
        self.layout_dirty = true;
        self.heads_dirty = true;
        self.server.changed();
    }

    pub fn idOf(self: *const Outputs, object: *wlr.Output) ?wm.OutputId {
        for (self.slots, 0..) |slot, index| {
            if (slot.live) |output| if (output.object == object) return @intCast(index);
        }
        return null;
    }

    pub fn objectOf(self: *const Outputs, id: wm.OutputId) ?*wlr.Output {
        const slot = self.slots[id];
        if (slot.live) |output| return output.object;
        return null;
    }

    pub fn idByName(self: *const Outputs, name: []const u8) ?wm.OutputId {
        for (self.slots, 0..) |slot, index| {
            const stored = slot.name orelse continue;
            if (std.mem.eql(u8, stored, name)) return @intCast(index);
        }
        return null;
    }

    pub fn markGammaDirty(self: *Outputs, object: *wlr.Output) void {
        const id = self.idOf(object) orelse return;
        self.slots[id].live.?.gamma_dirty = true;
        self.server.changed();
    }

    pub fn wakeAll(self: *const Outputs) void {
        for (self.slots) |slot| {
            if (slot.live) |output| output.object.scheduleFrame();
        }
    }

    pub fn applyWorkspaceHomes(self: *Outputs) void {
        const server = self.server;
        const count = @min(@as(usize, server.config.workspaces), wm.workspaces_max);
        for (&server.policy.workspaces, 0..) |*workspace, index| {
            if (index >= count) {
                workspace.home = null;
                continue;
            }
            const name = server.config.ws_home[index];
            workspace.home = if (name.len == 0) null else self.idByName(name);
        }
    }

    fn outputConfig(self: *const Outputs, name: []const u8) ?*const config.OutputCfg {
        var found: ?*const config.OutputCfg = null;
        for (self.server.config.outputs.items) |*output| {
            if (std.mem.eql(u8, output.name, name)) found = output;
        }
        return found;
    }

    pub fn applyConfigs(self: *Outputs) void {
        var states: [wm.outputs_max]wlr.Backend.OutputState = undefined;
        var count: usize = 0;
        defer for (states[0..count]) |*state| state.base.finish();
        var positions: OutputPositions = @splat(null);
        var positions_changed = false;
        for (self.slots, 0..) |slot, id| {
            const output = slot.live orelse continue;
            const entry = self.outputConfig(slot.name.?) orelse continue;
            const pos = parseValidPosition(entry.position) orelse {
                std.log.warn("output {s}: invalid position", .{slot.name.?});
                continue;
            };
            var state: wlr.Backend.OutputState = .{ .output = output.object, .base = .init() };
            if (!parseOutputState(output.object, &state.base, configuredOutput(entry))) {
                state.base.finish();
                continue;
            }
            if (!std.meta.eql(output.position, pos)) {
                positions[id] = pos;
                positions_changed = true;
            }
            if (stateHasChanges(&state.base)) {
                states[count] = state;
                count += 1;
            } else {
                state.base.finish();
            }
        }
        if (count == 0 and !positions_changed) return;
        if (count == 0) {
            _ = self.applyPositions(positions);
            return;
        }
        if (!self.apply(states[0..count], positions, false)) {
            std.log.warn("configured outputs rejected", .{});
        }
    }

    pub fn update(self: *Outputs, name: []const u8, req: OutputUpdate) bool {
        const id = self.idByName(name) orelse return false;
        const live = self.slots[id].live orelse return false;
        const output = live.object;
        var positions: OutputPositions = @splat(null);
        var pos_changed = false;
        if (req.position) |text| {
            const pos = parseValidPosition(text) orelse return false;
            if (!std.meta.eql(live.position, pos)) {
                positions[id] = pos;
                pos_changed = true;
            }
        }
        var states = [_]wlr.Backend.OutputState{.{ .output = output, .base = .init() }};
        defer states[0].base.finish();
        if (!parseOutputState(output, &states[0].base, req)) return false;
        if (!stateHasChanges(&states[0].base)) {
            return if (pos_changed) self.applyPositions(positions) else true;
        }
        return self.apply(&states, positions, false);
    }

    pub fn apply(
        self: *Outputs,
        states: []wlr.Backend.OutputState,
        positions: OutputPositions,
        test_only: bool,
    ) bool {
        if (states.len == 0) return true;
        const server = self.server;
        const backend = server.backend orelse return false;
        var seen: [wm.outputs_max]bool = @splat(false);
        var needs_swapchains = false;
        for (states) |*state| {
            const id = self.idOf(state.output) orelse return false;
            if (seen[id] or !validOutputState(state, positions[id])) return false;
            seen[id] = true;
            if (state.output.backend.isDrm() and needsModesetBuffer(state)) needs_swapchains = true;
        }

        var swapchains: wlr.OutputSwapchainManager = undefined;
        swapchains.init(backend);
        defer swapchains.finish();
        if (needs_swapchains) {
            if (!swapchains.prepare(states)) return false;
            for (states) |*state| {
                if (!state.output.backend.isDrm() or !needsModesetBuffer(state)) continue;
                const swapchain = swapchains.getSwapchain(state.output) orelse return false;
                const buffer = swapchain.acquire() catch return false;
                defer buffer.unlock();
                const pass = server.renderer.beginBufferPass(buffer, null) catch return false;
                pass.addRect(&.{
                    .box = .{ .x = 0, .y = 0, .width = buffer.width, .height = buffer.height },
                    .color = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
                    .clip = null,
                    .blend_mode = .none,
                });
                if (!pass.submit()) return false;
                state.base.setBuffer(buffer);
            }
        }
        if (!backend.@"test"(states)) return false;
        if (test_only) return true;
        const committed = backend.commit(states);
        if (committed and needs_swapchains) swapchains.apply();
        if (!committed) std.log.warn("output commit failed; keeping positions and reading live heads", .{});
        const layout_ok = self.applyPositions(if (committed) positions else @splat(null));
        return committed and layout_ok;
    }

    fn applyPositions(self: *Outputs, positions: OutputPositions) bool {
        const server = self.server;
        const cursor = server.input.cursor.object;
        const pointer: drag.Point = .{ .x = cursor.x, .y = cursor.y };
        const layout_ok = self.reconcileLayout(positions);
        if (!server.layout.outputs.empty()) cursor.warpClosest(null, pointer.x, pointer.y);
        self.markLayoutChanged();
        self.syncGeometry();
        return layout_ok;
    }

    pub fn syncGeometry(self: *Outputs) void {
        const server = self.server;
        if (server.stopping) return;
        // Skip output evacuation while switched away to another VT so transient
        // connector drops do not reshuffle workspaces across monitors.
        if (server.session) |session| {
            if (!session.active) return;
        }
        if (self.layout_dirty) {
            self.layout_dirty = false;
            server.layer.arrange();
        }
        var geometry: [wm.outputs_max]?wm.OutputGeometry = @splat(null);
        for (self.slots, 0..) |slot, index| {
            const output = slot.live orelse continue;
            if (!output.object.enabled or server.layout.get(output.object) == null) continue;
            var bounds: wlr.Box = undefined;
            server.layout.getBox(output.object, &bounds);
            const full = Box.from(bounds);
            geometry[index] = .{
                .full = full,
                .area = server.layer.usable[index] orelse full,
            };
        }
        if (!server.policy.setOutputs(geometry)) return;
        server.checkDrag();
        server.refresh_pointer = true;
        if (server.policy.activeWorkspace() != null) {
            var pending = server.views.valueIterator();
            while (pending.next()) |entry| {
                if (entry.*.pending_map) server.mapView(entry.*);
            }
        }
    }

    pub fn warpToActive(self: *Outputs) void {
        const server = self.server;
        const id = server.policy.active_output orelse return;
        const output = self.objectOf(id) orelse return;
        var box: wlr.Box = undefined;
        server.layout.getBox(output, &box);
        const area = Box.from(box);
        if (!area.hasArea()) return;
        const cursor = server.input.cursor.object;
        if (area.contains(cursor.x, cursor.y)) return;
        _ = wlr.Cursor.warp(
            cursor,
            null,
            @as(f64, @floatFromInt(area.x)) + @as(f64, @floatFromInt(area.width)) / 2,
            @as(f64, @floatFromInt(area.y)) + @as(f64, @floatFromInt(area.height)) / 2,
        );
        server.input.cursor.refresh();
    }

    fn reconcileLayout(self: *Outputs, positions: OutputPositions) bool {
        const server = self.server;
        for (self.slots) |slot| {
            const output = slot.live orelse continue;
            if (!output.object.enabled) server.layout.remove(output.object);
        }
        var ok = true;
        for (self.slots) |slot| {
            const output = slot.live orelse continue;
            if (!output.object.enabled or server.layout.get(output.object) != null) continue;
            self.setLayoutPosition(output, output.position) catch {
                std.log.err("cannot add output {s} to layout", .{std.mem.span(output.object.name)});
                ok = false;
            };
        }
        if (!ok) return false;
        for (self.slots, positions) |slot, request| {
            const output = slot.live orelse continue;
            const position = request orelse continue;
            if (output.object.enabled) {
                self.setLayoutPosition(output, position) catch unreachable;
            }
            output.position = position;
        }
        return true;
    }

    fn setLayoutPosition(self: *Outputs, output: *Output, position: wire.Position) !void {
        switch (position) {
            .auto => _ = try self.server.layout.addAuto(output.object),
            .pixels => |pixels| _ = try self.server.layout.add(output.object, pixels.x, pixels.y),
        }
    }

    fn allocSlot(self: *Outputs, name: []const u8) !wm.OutputId {
        var empty: ?wm.OutputId = null;
        for (self.slots, 0..) |slot, index| {
            if (slot.name) |stored| {
                if (!std.mem.eql(u8, name, stored)) continue;
                if (slot.live != null) return error.DuplicateOutputName;
                return @intCast(index);
            } else if (empty == null) {
                empty = @intCast(index);
            }
        }
        if (empty == null) {
            // Reclaim a dead slot that has no workspace pins/homes/origin referencing it.
            for (&self.slots, 0..) |*slot, index| {
                if (slot.live != null) continue;
                if (self.slotReferenced(@intCast(index))) continue;
                if (slot.name) |old| self.server.gpa.free(old);
                slot.name = null;
                empty = @intCast(index);
                break;
            }
        }
        const id = empty orelse return error.OutputLimit;
        self.slots[id].name = try self.server.gpa.dupe(u8, name);
        return id;
    }

    fn slotReferenced(self: *const Outputs, id: wm.OutputId) bool {
        for (self.server.policy.workspaces) |workspace| {
            if (workspace.output == id or workspace.home == id or workspace.origin == id) return true;
        }
        return false;
    }

    fn add(self: *Outputs, object: *wlr.Output) !void {
        const server = self.server;
        const name = std.mem.span(object.name);
        const id = try self.allocSlot(name);
        const output = try server.gpa.create(Output);
        errdefer server.gpa.destroy(output);
        if (!object.initRender(server.allocator, server.renderer)) {
            return error.OutputRenderInitFailed;
        }
        var states = [_]wlr.Backend.OutputState{.{ .output = object, .base = .init() }};
        defer states[0].base.finish();
        const configured = self.outputConfig(name);
        var req: OutputUpdate = .{
            .enabled = true,
            .mode = "preferred",
            .scale = if (server.config.scale > 0) server.config.scale else null,
        };
        var positions: OutputPositions = @splat(null);
        if (configured) |entry| {
            const fallback_scale = req.scale;
            req = configuredOutput(entry);
            req.scale = req.scale orelse fallback_scale;
            positions[id] = parseValidPosition(entry.position);
        }
        if (!parseOutputState(object, &states[0].base, req)) {
            req.mode = "preferred";
            if (!parseOutputState(object, &states[0].base, req)) unreachable;
        }
        const visual = try server.scene.addOutput(id, object);
        errdefer server.scene.removeOutput(id, visual);
        output.* = .{ .server = server, .object = object, .scene_output = visual, .id = id };
        self.slots[id].live = output;
        object.events.frame.add(&output.frame);
        object.events.destroy.add(&output.destroy);
        object.events.request_state.add(&output.request_state);
        self.applyWorkspaceHomes();
        server.input.tablet.reapplyConfig();
        if (stateHasChanges(&states[0].base)) {
            if (!self.apply(&states, positions, false)) {
                std.log.warn("output {s}: initial configuration failed", .{name});
                self.markLayoutChanged();
            }
        } else {
            _ = self.applyPositions(positions);
        }
        if (object.enabled) object.scheduleFrame();
        std.log.info("output {s}: {d}x{d}", .{ name, object.width, object.height });
        self.heads_dirty = true;
        server.changed();
    }

    fn onOutput(self: *Outputs, object: *wlr.Output) void {
        self.add(object) catch |err| {
            std.log.err("cannot use output {s}: {t}", .{ std.mem.span(object.name), err });
        };
    }

    fn onLayoutChange(self: *Outputs, _: *wlr.OutputLayout) void {
        self.markLayoutChanged();
    }
};

pub const Output = struct {
    server: *Server,
    object: *wlr.Output,
    scene_output: *scene.SceneOutput,
    id: wm.OutputId,
    position: wire.Position = .auto,
    gamma_dirty: bool = false,
    ws_snapshot: ?*fx.c.struct_wlr_scene_buffer = null,
    ws_next_snapshot: ?*fx.c.struct_wlr_scene_buffer = null,
    ws_pending_next: bool = false,
    ws_start: i64 = 0,
    ws_bounds: Box = .{},
    ws_dir: i8 = 1,
    ws_swapchain: ?*wlr.Swapchain = null,
    visible_workspace: ?wm.WorkspaceId = null,
    frame: wl.Listener(*wlr.Output) = ffi.bind(Output, "frame", onFrame),
    destroy: wl.Listener(*wlr.Output) = ffi.bind(Output, "destroy", onDestroy),
    request_state: wl.Listener(*wlr.Output.event.RequestState) =
        ffi.bind(Output, "request_state", onRequestState),
    retired: lifetime.Item = .init(Output, "retired"),

    fn onFrame(output: *Output, object: *wlr.Output) void {
        if (output.server.stopping or !object.enabled) return;
        const server = output.server;
        server.project();
        var now: std.c.timespec = undefined;
        if (std.c.clock_gettime(.MONOTONIC, &now) != 0) {
            std.log.err("CLOCK_MONOTONIC failed", .{});
            server.display.terminate();
            return;
        }
        const now_ns = decor.fromTimespec(now);
        const animating = server.animator.tick(server, now_ns);
        const needs = fx.c.wlr_scene_output_needs_frame(output.scene_output) or output.gamma_dirty;
        if (needs) {
            server.applyEffects(output.id);
            var gamma: ?*wlr.GammaControlV1 = null;
            if (output.gamma_dirty) {
                if (server.protocols.gamma) |manager| gamma = manager.getControl(output.object);
            }
            if (!fx.renderFrame(output.scene_output, &now, gamma)) {
                std.log.err("frame commit failed on {s}", .{std.mem.span(object.name)});
            } else {
                output.gamma_dirty = false;
            }
        }
        sendCaptureFrameDoneAll(server, &now, now_ns);
        if (animating) object.scheduleFrame();
    }

    fn sendCaptureFrameDoneAll(server: *Server, now: *std.c.timespec, now_ns: i64) void {
        var iterator = server.views.valueIterator();
        while (iterator.next()) |entry| {
            const view = entry.*;
            const active_capture = if (view.capture_source) |source|
                !source.resources.empty()
            else
                false;
            if (!active_capture and view.capture_frame_until <= now_ns) continue;
            const surface = view.surface orelse continue;
            if (!surface.mapped) continue;
            surface.forEachSurface(*std.c.timespec, sendSurfaceFrameDone, now);
        }
    }

    fn sendSurfaceFrameDone(
        surface: *wlr.Surface,
        _: i32,
        _: i32,
        now: *std.c.timespec,
    ) void {
        surface.sendFrameDone(now);
    }

    fn onRequestState(output: *Output, event: *wlr.Output.event.RequestState) void {
        var states = [_]wlr.Backend.OutputState{.{ .output = output.object, .base = .init() }};
        defer states[0].base.finish();
        if (!states[0].base.copy(event.state) or
            !output.server.outputs.apply(&states, @splat(null), false))
        {
            std.log.warn("cannot change mode on {s}", .{std.mem.span(output.object.name)});
        }
    }

    fn onDestroy(output: *Output, object: *wlr.Output) void {
        const server = output.server;
        ffi.unlinkAll(output);
        if (output.ws_snapshot) |snapshot| {
            fx.c.wlr_scene_node_destroy(&snapshot.node);
            output.ws_snapshot = null;
        }
        if (output.ws_next_snapshot) |snapshot| {
            fx.c.wlr_scene_node_destroy(&snapshot.node);
            output.ws_next_snapshot = null;
        }
        output.ws_pending_next = false;
        if (output.ws_swapchain) |swapchain| {
            swapchain.destroy();
            output.ws_swapchain = null;
        }
        server.outputs.slots[output.id].live = null;
        server.input.tablet.reapplyConfig();
        server.layer.removeOutput(object);
        server.scene.removeOutput(output.id, output.scene_output);
        server.layout.remove(object);
        server.outputs.markLayoutChanged();
        server.outputs.syncGeometry();
        server.retired.retire(&output.retired);
    }
};

fn configuredOutput(entry: *const config.OutputCfg) OutputUpdate {
    return .{
        .mode = entry.mode,
        .scale = if (entry.scale > 0) entry.scale else null,
        .transform = if (entry.transform >= 0 and entry.transform <= 7)
            @intCast(entry.transform)
        else
            null,
    };
}

fn stateHasChanges(base: *const wlr.Output.State) bool {
    return @backingInt(base.committed) != 0;
}

fn modeChanges(output: *const wlr.Output, base: *const wlr.Output.State) bool {
    if (!base.committed.mode) return false;
    return switch (base.mode_type) {
        .fixed => base.mode != output.current_mode,
        .custom => base.custom_mode.width != output.width or
            base.custom_mode.height != output.height or
            base.custom_mode.refresh != output.refresh,
    };
}

fn parseValidPosition(text: []const u8) ?wire.Position {
    const pos = wire.parsePosition(text) orelse return null;
    return if (validPosition(pos)) pos else null;
}

fn validPosition(pos: wire.Position) bool {
    const limit = 1_000_000;
    return switch (pos) {
        .auto => true,
        .pixels => |pixels| @abs(pixels.x) <= limit and @abs(pixels.y) <= limit,
    };
}

fn parseOutputState(output: *wlr.Output, state: *wlr.Output.State, req: OutputUpdate) bool {
    if (req.mode) |mode| {
        if (std.mem.eql(u8, mode, "disable")) {
            if (output.enabled) state.setEnabled(false);
        } else if (req.enabled != false) {
            if (std.mem.eql(u8, mode, "preferred")) {
                if (output.preferredMode()) |preferred| {
                    if (preferred != output.current_mode) state.setMode(preferred);
                }
            } else if (!setNamedMode(output, state, mode)) {
                std.log.warn("output {s}: unknown mode {s}", .{ std.mem.span(output.name), mode });
                return false;
            }
            if (!output.enabled) state.setEnabled(true);
        }
    }
    if (req.enabled) |enabled| {
        if (enabled != output.enabled) state.setEnabled(enabled);
    }
    if (state.committed.enabled and state.enabled and !state.committed.mode) {
        if (output.width == 0 or output.height == 0) {
            if (output.preferredMode()) |preferred| state.setMode(preferred);
        }
    }
    if (req.transform) |transform| {
        if (transform > 7) return false;
        const next: wl.Output.Transform = @fromBackingInt(transform);
        if (next != output.transform) state.setTransform(next);
    }
    if (req.scale) |scale| {
        if (!std.math.isFinite(scale) or scale <= 0) return false;
        if (scale != output.scale) state.setScale(scale);
    }
    return true;
}

fn needsModesetBuffer(state: *const wlr.Backend.OutputState) bool {
    const base = &state.base;
    const enabled = if (base.committed.enabled) base.enabled else state.output.enabled;
    return enabled and !base.committed.buffer and
        (modeChanges(state.output, base) or base.committed.render_format or !state.output.enabled);
}

fn validOutputState(state: *const wlr.Backend.OutputState, position: ?wire.Position) bool {
    const base = &state.base;
    const output = state.output;
    const limit = 1_000_000;
    if (position) |value| {
        if (!validPosition(value)) return false;
    }
    const scale = if (base.committed.scale) base.scale else output.scale;
    if (!std.math.isFinite(scale) or scale <= 0) return false;
    if (base.committed.transform and @backingInt(base.transform) > 7) return false;
    const enabled = if (base.committed.enabled) base.enabled else output.enabled;
    if (!enabled) return !base.committed.mode;
    var width = output.width;
    var height = output.height;
    if (base.committed.mode) switch (base.mode_type) {
        .fixed => {
            const mode = base.mode orelse return false;
            width = mode.width;
            height = mode.height;
        },
        .custom => {
            width = base.custom_mode.width;
            height = base.custom_mode.height;
            if (base.custom_mode.refresh < 0) return false;
        },
    };
    for ([_]i32{ width, height }) |dimension| {
        if (dimension <= 0 or dimension > limit) return false;
        const logical = @as(f64, @floatFromInt(dimension)) / @as(f64, scale);
        if (logical < 1 or logical > limit) return false;
    }
    return true;
}

fn setNamedMode(output: *wlr.Output, state: *wlr.Output.State, text: []const u8) bool {
    var size_text = text;
    var refresh: ?f64 = null;
    if (std.mem.findScalar(u8, text, '@')) |at| {
        size_text = text[0..at];
        const hz = std.fmt.parseFloat(f64, text[at + 1 ..]) catch return false;
        if (!std.math.isFinite(hz) or hz < 0 or hz > 1_000_000) return false;
        refresh = hz;
    }
    const dims = config.parsePair(size_text, 'x') orelse return false;
    const width = dims[0];
    const height = dims[1];
    if (output.modes.empty()) {
        const refresh_mhz: i32 = @intFromFloat(@round((refresh orelse 0) * 1000));
        if (width != output.width or height != output.height or refresh_mhz != output.refresh) {
            state.setCustomMode(width, height, refresh_mhz);
        }
        return true;
    }
    var iterator = output.modes.iterator(.forward);
    while (iterator.next()) |mode| {
        if (mode.width != width or mode.height != height) continue;
        if (refresh) |hz| {
            if (@abs(@as(f64, @floatFromInt(mode.refresh)) / 1000.0 - hz) > 0.5) continue;
        }
        if (mode != output.current_mode) state.setMode(mode);
        return true;
    }
    return false;
}
