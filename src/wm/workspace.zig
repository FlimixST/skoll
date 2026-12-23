const std = @import("std");
const Tree = @import("bsp.zig").Tree;
const Focus = @import("focus.zig").Focus;
const rules = @import("rules.zig");
const types = @import("types.zig");
const outputs = @import("output_policy.zig");
const Box = types.Box;
const ViewRef = types.ViewRef;
pub const OutputId = outputs.OutputId;
pub const WorkspaceId = outputs.WorkspaceId;
pub const outputs_max = outputs.outputs_max;
pub const workspaces_max = 10;

const windows_max = 512;
const relations_max = 128;

const Workspace = struct {
    tree: Tree = .{},
    output: ?OutputId = null,
    home: ?OutputId = null,
    // Output the workspace was evacuated off; returned to when that output reappears.
    origin: ?OutputId = null,
    last_bounds: ?Box = null,
};

const BaseMode = enum { tiled, floating };

const Window = struct {
    view: ViewRef,
    workspace: WorkspaceId,
    base_mode: BaseMode,
    fullscreen: bool = false,
    pinned: bool = false,
    float_box: Box = .{},
    focus_seq: u64 = 0,
};

const Relation = struct {
    child: ViewRef,
    parent: ViewRef,
    modal: bool = false,
};

const Dragged = struct {
    view: ViewRef,
    workspace: WorkspaceId,
    box: Box,
};

pub const Placement = struct {
    workspace: WorkspaceId,
    output: ?OutputId,
    visible: bool,
    assigned_box: Box,
    mode: types.Mode,
    pinned: bool = false,
};

pub const Hit = struct {
    view: ViewRef,
    box: Box,
};

pub const Command = union(enum) {
    map: MapRequest,
    unmap: ViewRef,
    focus: ViewRef,
    activate_output: OutputId,
    select: WorkspaceId,
    cycle,
    cycle_previous,
    toggle_float: struct { view: ViewRef, box: Box = .{} },
    toggle_fullscreen: ViewRef,
    pin_view: ViewRef,
    begin_drag: struct { view: ViewRef, box: Box },
    end_drag: struct { view: ViewRef, x: f64, y: f64 },
    cancel_drag,
    resize_drag: struct { view: ViewRef, dx: f64, dy: f64 },
    float_view: struct { view: ViewRef, box: Box },
    place_float: struct { view: ViewRef, box: Box },
    tile_view: ViewRef,
};

pub const MapRequest = struct {
    view: ViewRef,
    float: ?Box = null,
    focus: bool = true,
    pinned: bool = false,
};

pub const OutputGeometry = struct { area: Box, full: Box };

pub const Policy = struct {
    workspaces: [workspaces_max]Workspace = @splat(.{}),
    screens: [outputs_max]?outputs.Output = @splat(null),
    last_visible: [outputs_max]?WorkspaceId = @splat(null),
    active_output: ?OutputId = null,
    workspace_count: u8 = workspaces_max,
    focus: Focus = .{},
    windows: [windows_max]Window = undefined,
    window_count: usize = 0,
    relations: [relations_max]Relation = undefined,
    relation_count: usize = 0,
    drag: ?Dragged = null,

    pub fn clearRelations(policy: *Policy) void {
        policy.relation_count = 0;
    }

    pub fn addRelation(policy: *Policy, child: ViewRef, parent: ViewRef, modal: bool) void {
        if (policy.relation_count == relations_max) return;
        policy.relations[policy.relation_count] = .{
            .child = child,
            .parent = parent,
            .modal = modal,
        };
        policy.relation_count += 1;
    }

    // Return the topmost visible modal dialog blocking `view`, or `view` itself.
    fn modalFront(policy: *const Policy, view: ViewRef) ViewRef {
        var front = view;
        for (0..8) |_| {
            var next: ?ViewRef = null;
            var best_seq: u64 = 0;
            for (policy.relations[0..policy.relation_count]) |relation| {
                if (!relation.modal or !relation.parent.eql(front)) continue;
                const child = policy.findWindowConst(relation.child) orelse continue;
                if (!policy.isVisible(child.workspace)) continue;
                if (next == null or child.focus_seq >= best_seq) {
                    next = relation.child;
                    best_seq = child.focus_seq;
                }
            }
            front = next orelse return front;
        }
        return front;
    }

    pub fn setOutputs(policy: *Policy, geometry: [outputs_max]?OutputGeometry) bool {
        var changed = false;
        for (&policy.screens, geometry, 0..) |*slot, entry, index| {
            if (entry) |bounds| {
                const next: outputs.Output = .{
                    .area = bounds.area,
                    .full = bounds.full,
                    .visible = if (slot.*) |old| old.visible else policy.last_visible[index],
                };
                if (!std.meta.eql(slot.*, @as(?outputs.Output, next))) changed = true;
                slot.* = next;
            } else if (slot.*) |old| {
                if (old.visible) |visible| policy.last_visible[index] = visible;
                changed = true;
                slot.* = null;
            }
        }
        if (changed) policy.refreshOutputs();
        return changed;
    }

    pub fn setGaps(policy: *Policy, gaps: i32) void {
        for (&policy.workspaces) |*workspace| workspace.tree.gap_px = gaps;
        for (policy.screens, 0..) |screen, index| {
            const area = if (screen) |live| live.area else continue;
            for (&policy.workspaces) |*workspace| {
                if (workspace.output == @as(OutputId, @intCast(index))) {
                    workspace.tree.layout(area);
                }
            }
        }
    }

    pub fn refreshOutputs(policy: *Policy) void {
        const count = @min(@as(usize, policy.workspace_count), workspaces_max);
        var slots: [workspaces_max]outputs.Workspace = @splat(.{});
        var live: [outputs_max]OutputId = undefined;
        var live_count: usize = 0;
        for (policy.screens, 0..) |screen, index| {
            if (screen == null) continue;
            live[live_count] = @intCast(index);
            live_count += 1;
        }
        for (policy.workspaces[0..count], 0..) |workspace, index| {
            const id: WorkspaceId = @intCast(index);
            const visible_here = if (workspace.output) |output| blk: {
                const screen = policy.screens[output] orelse break :blk false;
                break :blk screen.visible == id;
            } else false;
            const has_windows = policy.hasWindows(id);
            slots[index] = .{
                .home = workspace.home,
                .origin = workspace.origin,
                .output = workspace.output,
                .needed = has_windows or visible_here,
                .has_windows = has_windows,
            };
        }
        outputs.assignWorkspaces(slots[0..count], live[0..live_count]);

        const focused = if (policy.focus.current) |view|
            if (policy.findWindowConst(view)) |win| win.workspace else null
        else
            null;
        var screens: [outputs_max]outputs.Screen = undefined;
        for (live[0..live_count], 0..) |id, index| {
            screens[index] = .{
                .id = id,
                .visible = policy.screens[id].?.visible,
            };
        }
        outputs.assignActive(screens[0..live_count], slots[0..count], focused);

        for (slots[0..count], 0..) |slot, index| {
            policy.workspaces[index].output = slot.output;
            policy.workspaces[index].origin = slot.origin;
        }
        for (screens[0..live_count]) |screen| {
            policy.screens[screen.id].?.visible = screen.visible;
            if (screen.visible) |visible| {
                policy.last_visible[screen.id] = visible;
                policy.followPinned(screen.id, visible);
            }
        }
        if (focused) |workspace| {
            if (policy.workspaces[workspace].output) |output| {
                if (policy.screens[output] != null) policy.active_output = output;
            }
        }
        if (policy.active_output) |active| {
            if (policy.screens[active] == null) policy.active_output = null;
        }
        if (policy.active_output == null) {
            for (policy.screens, 0..) |screen, index| {
                if (screen == null) continue;
                policy.activateOutput(@intCast(index));
                break;
            }
        }
        for (0..count) |index| policy.layoutWorkspace(@intCast(index));
        if (policy.focus.current) |view| {
            const win = policy.findWindowConst(view);
            if (win == null or !policy.isVisible(win.?.workspace)) {
                if (policy.active_output) |active| policy.activateOutput(active);
            }
        }
        if (live_count == 0) _ = policy.focus.set(null);
    }

    pub fn apply(policy: *Policy, command: Command) bool {
        switch (command) {
            .map => |request| {
                if (policy.window_count == windows_max) return false;
                if (policy.findWindowIndex(request.view) != null) return false;
                const workspace = policy.activeWorkspace() orelse return false;
                const area = policy.screens[policy.active_output.?].?.area;
                var entry: Window = .{
                    .view = request.view,
                    .workspace = workspace,
                    .base_mode = if (request.float != null) .floating else .tiled,
                    .pinned = request.pinned and request.float != null,
                };
                if (request.float) |box| {
                    entry.float_box = if (box.hasArea()) box else rules.defaultFloatBox(area);
                } else {
                    const tree = &policy.workspaces[workspace].tree;
                    if (!tree.insert(request.view, policy.focus.current, area)) return false;
                }
                policy.windows[policy.window_count] = entry;
                policy.window_count += 1;
                if (request.focus) policy.setFocus(request.view);
            },
            .unmap => |view| {
                if (policy.drag) |dragged| {
                    if (dragged.view.eql(view)) _ = policy.apply(.cancel_drag);
                }
                const index = policy.findWindowIndex(view) orelse return false;
                const entry = policy.windows[index];
                if (entry.base_mode == .tiled) {
                    const tree = &policy.workspaces[entry.workspace].tree;
                    const area = policy.outputArea(entry.workspace);
                    if (!tree.remove(view, area)) return false;
                }
                policy.removeWindowAt(index);
                if (policy.focus.current) |focused| {
                    if (focused.eql(view)) policy.setFocus(policy.latest(entry.workspace));
                }
                policy.releaseWorkspace(entry.workspace);
            },
            .focus => |view| {
                const entry = policy.findWindowConst(view) orelse return false;
                if (!policy.isVisible(entry.workspace)) return false;
                policy.active_output = policy.workspaces[entry.workspace].output.?;
                policy.setFocus(view);
            },
            .activate_output => |output| {
                if (policy.screens[output] == null or policy.active_output == output) return false;
                policy.activateOutput(output);
            },
            .select => |workspace| return policy.select(workspace),
            .cycle => {
                const workspace = policy.activeWorkspace() orelse return false;
                policy.setFocus(policy.cycleTarget(workspace, 1));
            },
            .cycle_previous => {
                const workspace = policy.activeWorkspace() orelse return false;
                policy.setFocus(policy.cycleTarget(workspace, -1));
            },
            .toggle_float => |request| return policy.toggleFloat(request.view, request.box),
            .toggle_fullscreen => |view| return policy.toggleFullscreen(view),
            .pin_view => |view| return policy.toggleViewPin(view),
            .begin_drag => |request| {
                if (policy.drag != null) return false;
                const entry = policy.findWindowConst(request.view) orelse return false;
                if (entry.base_mode != .tiled or entry.fullscreen) return false;
                if (!policy.isVisible(entry.workspace)) return false;
                const area = policy.outputArea(entry.workspace);
                const tree = &policy.workspaces[entry.workspace].tree;
                if (!tree.lift(request.view, area)) return false;
                policy.drag = .{
                    .view = request.view,
                    .workspace = entry.workspace,
                    .box = request.box,
                };
            },
            .end_drag => |request| {
                const dragged = policy.drag orelse return false;
                if (!dragged.view.eql(request.view)) return false;
                const target_output = policy.outputAt(request.x, request.y);
                const target = if (target_output) |output|
                    policy.screens[output].?.visible orelse dragged.workspace
                else
                    dragged.workspace;
                const source = &policy.workspaces[dragged.workspace].tree;
                const destination = &policy.workspaces[target].tree;
                const beside = destination.tileAt(request.x, request.y);
                const area = policy.outputArea(target);
                if (source == destination) {
                    if (beside == null) return policy.apply(.cancel_drag);
                    if (!source.remove(dragged.view, area)) unreachable;
                }
                const inserted = if (beside) |tile|
                    destination.insertBeside(
                        dragged.view,
                        tile,
                        request.x,
                        request.y,
                        area,
                    )
                else
                    destination.insert(dragged.view, null, area);
                if (!inserted) {
                    std.debug.assert(source != destination);
                    return policy.apply(.cancel_drag);
                }
                if (source != destination) {
                    if (!source.remove(dragged.view, policy.outputArea(dragged.workspace))) {
                        unreachable;
                    }
                    policy.findWindow(dragged.view).?.workspace = target;
                    policy.releaseWorkspace(dragged.workspace);
                }
                policy.drag = null;
                policy.active_output = policy.workspaces[target].output;
                policy.setFocus(dragged.view);
            },
            .cancel_drag => {
                const dragged = policy.drag orelse return false;
                policy.drag = null;
                policy.workspaces[dragged.workspace].tree.lower(
                    policy.outputArea(dragged.workspace),
                );
            },
            .resize_drag => |request| {
                const entry = policy.findWindowConst(request.view) orelse return false;
                if (entry.base_mode != .tiled or entry.fullscreen) return false;
                const area = policy.outputArea(entry.workspace);
                return policy.workspaces[entry.workspace].tree.resizeSplits(
                    request.view,
                    request.dx,
                    request.dy,
                    area,
                );
            },
            .float_view => |request| return policy.floatView(request.view, request.box),
            .place_float => |request| return policy.placeFloat(request.view, request.box),
            .tile_view => |view| return policy.tileView(view),
        }
        return true;
    }

    pub fn placement(policy: *const Policy, view: ViewRef) ?Placement {
        if (policy.drag) |dragged| {
            if (dragged.view.eql(view)) {
                return .{
                    .workspace = dragged.workspace,
                    .output = policy.workspaces[dragged.workspace].output,
                    .visible = policy.isVisible(dragged.workspace),
                    .assigned_box = dragged.box,
                    .mode = .tiled,
                };
            }
        }
        const entry = policy.findWindowConst(view) orelse return null;
        const output = policy.workspaces[entry.workspace].output;
        const visible = policy.isVisible(entry.workspace);
        if (entry.fullscreen) {
            return .{
                .workspace = entry.workspace,
                .output = output,
                .visible = visible,
                .assigned_box = policy.fullOutputArea(entry.workspace),
                .mode = .fullscreen,
                .pinned = entry.pinned,
            };
        }
        return switch (entry.base_mode) {
            .floating => .{
                .workspace = entry.workspace,
                .output = output,
                .visible = visible,
                .assigned_box = entry.float_box,
                .mode = .floating,
                .pinned = entry.pinned,
            },
            .tiled => .{
                .workspace = entry.workspace,
                .output = output,
                .visible = visible,
                .assigned_box = policy.workspaces[entry.workspace].tree.boxFor(view) orelse .{},
                .mode = .tiled,
            },
        };
    }

    pub fn focusSeqFor(policy: *const Policy, view: ViewRef) ?u64 {
        const entry = policy.findWindowConst(view) orelse return null;
        return entry.focus_seq;
    }

    pub fn hasWindows(policy: *const Policy, workspace: WorkspaceId) bool {
        for (policy.windows[0..policy.window_count]) |entry| {
            if (entry.workspace == workspace) return true;
        }
        return false;
    }

    pub fn isVisible(policy: *const Policy, id: WorkspaceId) bool {
        const output = policy.workspaces[id].output orelse return false;
        const screen = policy.screens[output] orelse return false;
        return screen.visible == id;
    }

    pub fn showView(policy: *Policy, view: ViewRef) bool {
        const entry = policy.findWindowConst(view) orelse return false;
        const output = policy.workspaces[entry.workspace].output orelse
            policy.active_output orelse return false;
        const screen = policy.screens[output] orelse return false;
        if (screen.visible != entry.workspace) {
            policy.workspaces[entry.workspace].output = output;
            policy.screens[output].?.visible = entry.workspace;
            policy.layoutWorkspace(entry.workspace);
            policy.followPinned(output, entry.workspace);
        }
        policy.active_output = output;
        policy.setFocus(view);
        return true;
    }

    pub fn moveView(policy: *Policy, view: ViewRef, target: WorkspaceId) bool {
        if (target >= policy.workspace_count) return false;
        const entry = policy.findWindow(view) orelse return false;
        if (entry.workspace == target) return false;
        const source_id = entry.workspace;
        const source = &policy.workspaces[source_id];
        const destination = &policy.workspaces[target];
        const source_output = source.output orelse return false;
        const target_output = destination.output orelse source_output;
        const was_focused = if (policy.focus.current) |focused| focused.eql(view) else false;

        if (entry.base_mode == .floating) {
            if (entry.pinned) return false;
            if (source_output != target_output) {
                const from = policy.screens[source_output].?.full;
                const to = policy.screens[target_output].?.full;
                shiftFloatBox(&entry.float_box, from, to);
            }
            entry.workspace = target;
            destination.output = target_output;
            destination.last_bounds = policy.screens[target_output].?.full;
            policy.refocusAfterMove(source_id, target, view, was_focused);
            policy.releaseWorkspace(source_id);
            return true;
        }

        const source_area = if (policy.screens[source_output]) |screen| screen.area else Box{};
        const target_area = if (policy.screens[target_output]) |screen| screen.area else Box{};
        const hint = policy.latestTiled(target);
        if (!destination.tree.insert(view, hint, target_area)) return false;
        if (!source.tree.remove(view, source_area)) unreachable;
        entry.workspace = target;
        destination.output = target_output;
        policy.refocusAfterMove(source_id, target, view, was_focused);
        policy.releaseWorkspace(source_id);
        return true;
    }

    fn refocusAfterMove(
        policy: *Policy,
        source: WorkspaceId,
        target: WorkspaceId,
        view: ViewRef,
        was_focused: bool,
    ) void {
        if (!was_focused) return;
        if (policy.isVisible(source)) {
            policy.setFocus(policy.latest(source));
        } else if (policy.isVisible(target)) {
            policy.setFocus(view);
        } else {
            _ = policy.focus.set(null);
        }
    }

    pub fn hitTest(policy: *const Policy, x: f64, y: f64) ?Hit {
        for (&policy.workspaces, 0..) |*workspace, index| {
            if (!policy.isVisible(@intCast(index))) continue;
            const view = workspace.tree.tileAt(x, y) orelse continue;
            const box = workspace.tree.boxFor(view) orelse continue;
            return .{ .view = view, .box = box };
        }
        return null;
    }

    fn outputAt(policy: *const Policy, x: f64, y: f64) ?OutputId {
        for (policy.screens, 0..) |screen, index| {
            const live = screen orelse continue;
            if (live.area.contains(x, y)) return @intCast(index);
        }
        return null;
    }

    pub fn activeWorkspace(policy: *const Policy) ?WorkspaceId {
        const output = policy.active_output orelse return null;
        return policy.screens[output].?.visible;
    }

    pub fn activeArea(policy: *const Policy) Box {
        const output = policy.active_output orelse return .{};
        const screen = policy.screens[output] orelse return .{};
        return screen.area;
    }

    fn setFocus(policy: *Policy, view: ?ViewRef) void {
        const target_view = if (view) |requested| policy.modalFront(requested) else null;
        const seq = policy.focus.set(target_view) orelse return;
        if (policy.findWindow(target_view.?)) |entry| entry.focus_seq = seq;
    }

    fn cycleTarget(policy: *const Policy, workspace: WorkspaceId, step: i8) ?ViewRef {
        var candidates: [windows_max]ViewRef = undefined;
        var count: usize = policy.workspaces[workspace].tree.tiles(candidates[0..]);
        for (policy.windows[0..policy.window_count]) |entry| {
            if (count == candidates.len) break;
            if (entry.workspace != workspace or entry.base_mode != .floating) continue;
            candidates[count] = entry.view;
            count += 1;
        }
        if (count == 0) return null;
        const current = policy.focus.current;
        var index: usize = 0;
        if (current) |focused| {
            for (candidates[0..count], 0..) |candidate, position| {
                if (!candidate.eql(focused)) continue;
                const total: i32 = @intCast(count);
                const next = @mod(@as(i32, @intCast(position)) + step, total);
                index = @intCast(next);
                break;
            }
        }
        return candidates[index];
    }

    fn activateOutput(policy: *Policy, id: OutputId) void {
        policy.active_output = id;
        if (policy.activeWorkspace()) |workspace| {
            policy.setFocus(policy.latest(workspace));
        } else {
            _ = policy.focus.set(null);
        }
    }

    fn select(policy: *Policy, id: WorkspaceId) bool {
        if (id >= policy.workspace_count) return false;
        const current = policy.active_output orelse return false;
        const workspace = &policy.workspaces[id];
        const target = if (workspace.output) |output|
            if (policy.screens[output] != null) output else current
        else
            current;
        const screen = policy.screens[target] orelse return false;
        if (target == current and screen.visible == id) return false;
        const previous = screen.visible;
        policy.screens[target].?.visible = id;
        workspace.output = target;
        policy.layoutWorkspace(id);
        if (previous) |old| {
            if (old != id) policy.releaseWorkspace(old);
        }
        policy.followPinned(target, id);
        policy.activateOutput(target);
        return true;
    }

    fn releaseWorkspace(policy: *Policy, id: WorkspaceId) void {
        if (id >= policy.workspace_count) return;
        const workspace = &policy.workspaces[id];
        if (workspace.home != null) return;
        const output = workspace.output orelse return;
        if (policy.screens[output]) |screen| {
            if (screen.visible == id) return;
        }
        if (policy.hasWindows(id)) return;
        workspace.output = null;
    }

    fn toggleFloat(policy: *Policy, view: ViewRef, preferred: Box) bool {
        const entry = policy.findWindow(view) orelse return false;
        const workspace = &policy.workspaces[entry.workspace];
        const area = policy.outputArea(entry.workspace);
        if (entry.base_mode == .tiled) {
            if (!workspace.tree.remove(view, area)) return false;
            entry.base_mode = .floating;
            entry.fullscreen = false;
            entry.pinned = false;
            entry.float_box = if (preferred.hasArea())
                preferred
            else if (entry.float_box.hasArea())
                entry.float_box
            else
                rules.defaultFloatBox(area);
        } else {
            if (!workspace.tree.insert(view, null, area)) return false;
            entry.base_mode = .tiled;
            entry.fullscreen = false;
            entry.pinned = false;
        }
        policy.setFocus(view);
        return true;
    }

    fn floatView(policy: *Policy, view: ViewRef, box: Box) bool {
        const entry = policy.findWindow(view) orelse return false;
        if (entry.fullscreen) return false;
        if (entry.base_mode == .floating) return policy.placeFloat(view, box);
        const workspace = &policy.workspaces[entry.workspace];
        const area = policy.outputArea(entry.workspace);
        if (!workspace.tree.remove(view, area)) return false;
        entry.base_mode = .floating;
        entry.pinned = false;
        entry.float_box = box;
        return true;
    }

    fn placeFloat(policy: *Policy, view: ViewRef, box: Box) bool {
        const entry = policy.findWindow(view) orelse return false;
        if (entry.base_mode != .floating or entry.fullscreen) return false;
        entry.float_box = box;
        return true;
    }

    fn tileView(policy: *Policy, view: ViewRef) bool {
        const entry = policy.findWindow(view) orelse return false;
        if (entry.base_mode != .floating or entry.fullscreen) return false;
        const workspace = &policy.workspaces[entry.workspace];
        const area = policy.outputArea(entry.workspace);
        if (!workspace.tree.insert(view, null, area)) return false;
        entry.base_mode = .tiled;
        entry.pinned = false;
        return true;
    }

    fn toggleFullscreen(policy: *Policy, view: ViewRef) bool {
        const entry = policy.findWindow(view) orelse return false;
        entry.fullscreen = !entry.fullscreen;
        policy.setFocus(view);
        return true;
    }

    fn toggleViewPin(policy: *Policy, view: ViewRef) bool {
        const entry = policy.findWindow(view) orelse return false;
        if (entry.base_mode != .floating or entry.fullscreen) return false;
        entry.pinned = !entry.pinned;
        return true;
    }

    fn latest(policy: *const Policy, workspace: WorkspaceId) ?ViewRef {
        var found: ?Window = null;
        for (policy.windows[0..policy.window_count]) |entry| {
            if (entry.workspace != workspace) continue;
            if (found == null or entry.focus_seq > found.?.focus_seq) found = entry;
        }
        return if (found) |entry| entry.view else null;
    }

    fn latestTiled(policy: *const Policy, workspace: WorkspaceId) ?ViewRef {
        var found: ?Window = null;
        for (policy.windows[0..policy.window_count]) |entry| {
            if (entry.workspace != workspace or entry.base_mode != .tiled) continue;
            if (found == null or entry.focus_seq > found.?.focus_seq) found = entry;
        }
        return if (found) |entry| entry.view else null;
    }

    fn layoutWorkspace(policy: *Policy, id: WorkspaceId) void {
        const workspace = &policy.workspaces[id];
        const output = workspace.output orelse return;
        const screen = policy.screens[output] orelse return;
        workspace.tree.layout(screen.area);
        if (workspace.last_bounds) |previous| {
            if (!std.meta.eql(previous, screen.full)) {
                for (policy.windows[0..policy.window_count]) |*entry| {
                    if (entry.workspace == id and entry.base_mode == .floating) {
                        shiftFloatBox(&entry.float_box, previous, screen.full);
                    }
                }
            }
        }
        workspace.last_bounds = screen.full;
    }

    fn shiftFloatBox(box: *Box, from: Box, to: Box) void {
        if (!box.hasArea()) return;
        const offset_x = box.x -| from.x;
        const offset_y = box.y -| from.y;
        box.x = to.x +| if (from.width == to.width)
            offset_x
        else
            std.math.clamp(offset_x, 0, @max(0, to.width - box.width));
        box.y = to.y +| if (from.height == to.height)
            offset_y
        else
            std.math.clamp(offset_y, 0, @max(0, to.height - box.height));
    }

    fn followPinned(policy: *Policy, output: OutputId, workspace: WorkspaceId) void {
        for (policy.windows[0..policy.window_count]) |*entry| {
            if (!entry.pinned) continue;
            if (policy.workspaces[entry.workspace].output == output) {
                entry.workspace = workspace;
            }
        }
    }

    fn findWindowIndex(policy: *const Policy, view: ViewRef) ?usize {
        for (policy.windows[0..policy.window_count], 0..) |entry, index| {
            if (entry.view.eql(view)) return index;
        }
        return null;
    }

    fn findWindow(policy: *Policy, view: ViewRef) ?*Window {
        const index = policy.findWindowIndex(view) orelse return null;
        return &policy.windows[index];
    }

    fn findWindowConst(policy: *const Policy, view: ViewRef) ?*const Window {
        const index = policy.findWindowIndex(view) orelse return null;
        return &policy.windows[index];
    }

    fn removeWindowAt(policy: *Policy, index: usize) void {
        policy.window_count -= 1;
        policy.windows[index] = policy.windows[policy.window_count];
    }

    fn outputArea(policy: *const Policy, workspace: WorkspaceId) Box {
        const output = policy.workspaces[workspace].output orelse return .{};
        return if (policy.screens[output]) |screen| screen.area else .{};
    }

    fn fullOutputArea(policy: *const Policy, workspace: WorkspaceId) Box {
        const output = policy.workspaces[workspace].output orelse return .{};
        const screen = policy.screens[output] orelse return .{};
        return if (screen.full.hasArea()) screen.full else screen.area;
    }
};

fn testSetOutput(policy: *Policy, id: OutputId, area: Box, full: Box) void {
    var geometry: [outputs_max]?OutputGeometry = @splat(null);
    for (policy.screens, 0..) |screen, index| {
        if (screen) |live| geometry[index] = .{ .area = live.area, .full = live.full };
    }
    geometry[id] = .{ .area = area, .full = full };
    _ = policy.setOutputs(geometry);
}

fn testRemoveOutput(policy: *Policy, id: OutputId) void {
    var geometry: [outputs_max]?OutputGeometry = @splat(null);
    for (policy.screens, 0..) |screen, index| {
        if (index == id) continue;
        if (screen) |live| geometry[index] = .{ .area = live.area, .full = live.full };
    }
    _ = policy.setOutputs(geometry);
}

test "home output routes selection to the owning monitor and survives monitor removal" {
    const first: ViewRef = .{ .id = 1 };
    const area: Box = .{ .width = 1280, .height = 720 };
    const right: Box = .{ .x = 1280, .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    testSetOutput(&policy, 1, right, right);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = first } }));
    policy.workspaces[0].home = 0;
    try std.testing.expect(policy.apply(.{ .select = 2 }));
    try std.testing.expect(policy.apply(.{ .activate_output = 1 }));
    try std.testing.expect(policy.apply(.{ .select = 0 }));
    try std.testing.expectEqual(@as(?OutputId, 0), policy.active_output);
    try std.testing.expectEqual(first, policy.focus.current.?);
    testRemoveOutput(&policy, 0);
    try std.testing.expect(!policy.apply(.{ .select = 0 }));
    try std.testing.expect(policy.placement(first).?.visible);
    try std.testing.expectEqual(@as(?OutputId, 1), policy.workspaces[0].output);
    try std.testing.expectEqual(@as(?OutputId, 0), policy.workspaces[0].origin);
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.placement(first).?.visible);
    try std.testing.expectEqual(@as(?OutputId, null), policy.workspaces[0].origin);
    try std.testing.expectEqual(@as(?WorkspaceId, 1), policy.screens[1].?.visible);
}

test "fullscreen covers the whole output, not just the usable area" {
    const view: ViewRef = .{ .id = 1 };
    const full: Box = .{ .x = -1920, .width = 1920, .height = 1080 };
    const usable: Box = .{ .x = -1920, .y = 40, .width = 1920, .height = 1040 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, usable, full);
    _ = policy.apply(.{ .activate_output = 0 });
    try std.testing.expect(policy.apply(.{ .map = .{ .view = view } }));
    try std.testing.expect(policy.apply(.{ .toggle_fullscreen = view }));
    try std.testing.expectEqual(full, policy.placement(view).?.assigned_box);
    try std.testing.expectEqual(types.Mode.fullscreen, policy.placement(view).?.mode);
}

test "a hidden workspace returns to the screen that last showed it" {
    const view: ViewRef = .{ .id = 1 };
    const left: Box = .{ .width = 1280, .height = 720 };
    const right: Box = .{ .x = 1280, .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, left, left);
    testSetOutput(&policy, 1, right, right);
    _ = policy.apply(.{ .activate_output = 0 });
    try std.testing.expect(policy.apply(.{ .map = .{ .view = view } }));
    try std.testing.expect(policy.apply(.{ .select = 2 }));
    try std.testing.expectEqual(@as(?OutputId, 0), policy.workspaces[0].output);
    try std.testing.expect(policy.apply(.{ .activate_output = 1 }));
    try std.testing.expect(policy.apply(.{ .select = 0 }));
    try std.testing.expectEqual(@as(?OutputId, 0), policy.active_output);
    try std.testing.expectEqual(@as(?WorkspaceId, 0), policy.screens[0].?.visible);
    try std.testing.expect(policy.placement(view).?.visible);
}

test "float detaches from the tile and returns to it on the next toggle" {
    const view: ViewRef = .{ .id = 1 };
    const area: Box = .{ .width = 1280, .height = 720 };
    const tiled_area: Box = .{ .x = 8, .y = 8, .width = 1264, .height = 704 };
    const float_box: Box = .{ .x = 100, .y = 50, .width = 400, .height = 300 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = view } }));
    try std.testing.expectEqual(types.Mode.tiled, policy.placement(view).?.mode);
    try std.testing.expect(policy.apply(.{ .toggle_float = .{ .view = view, .box = float_box } }));
    const floating = policy.placement(view).?;
    try std.testing.expectEqual(types.Mode.floating, floating.mode);
    try std.testing.expectEqual(float_box, floating.assigned_box);
    try std.testing.expect(floating.visible);
    try std.testing.expect(policy.workspaces[0].tree.isEmpty());
    try std.testing.expect(policy.apply(.{ .toggle_float = .{ .view = view, .box = float_box } }));
    const tiled = policy.placement(view).?;
    try std.testing.expectEqual(types.Mode.tiled, tiled.mode);
    try std.testing.expectEqual(tiled_area, tiled.assigned_box);
    try std.testing.expectEqual(view, policy.focus.current.?);
}

test "fullscreen covers the output and restores the tile or float below it" {
    const view: ViewRef = .{ .id = 1 };
    const area: Box = .{ .width = 1280, .height = 720 };
    const tiled_area: Box = .{ .x = 8, .y = 8, .width = 1264, .height = 704 };
    const float_box: Box = .{ .x = 90, .y = 40, .width = 500, .height = 320 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = view } }));
    try std.testing.expect(policy.apply(.{ .toggle_fullscreen = view }));
    try std.testing.expectEqual(types.Mode.fullscreen, policy.placement(view).?.mode);
    try std.testing.expectEqual(area, policy.placement(view).?.assigned_box);
    try std.testing.expect(policy.apply(.{ .toggle_fullscreen = view }));
    try std.testing.expectEqual(types.Mode.tiled, policy.placement(view).?.mode);
    try std.testing.expectEqual(tiled_area, policy.placement(view).?.assigned_box);

    try std.testing.expect(policy.apply(.{ .toggle_float = .{ .view = view, .box = float_box } }));
    try std.testing.expect(policy.apply(.{ .toggle_fullscreen = view }));
    try std.testing.expectEqual(area, policy.placement(view).?.assigned_box);
    try std.testing.expect(policy.apply(.{ .toggle_fullscreen = view }));
    try std.testing.expectEqual(types.Mode.floating, policy.placement(view).?.mode);
    try std.testing.expectEqual(float_box, policy.placement(view).?.assigned_box);
}

test "cycling does not duplicate a fullscreened tiled window" {
    const first: ViewRef = .{ .id = 1 };
    const second: ViewRef = .{ .id = 2 };
    const area: Box = .{ .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = first } }));
    try std.testing.expect(policy.apply(.{ .map = .{ .view = second } }));
    try std.testing.expect(policy.apply(.{ .toggle_fullscreen = second }));
    try std.testing.expectEqual(second, policy.focus.current.?);
    try std.testing.expect(policy.apply(.cycle));
    try std.testing.expectEqual(first, policy.focus.current.?);
    try std.testing.expect(policy.apply(.cycle));
    try std.testing.expectEqual(second, policy.focus.current.?);
}

test "a pinned float follows the visible workspace on its output" {
    const view: ViewRef = .{ .id = 1 };
    const area: Box = .{ .width = 1280, .height = 720 };
    const float_box: Box = .{ .x = 20, .y = 30, .width = 360, .height = 240 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = view } }));
    try std.testing.expect(!policy.apply(.{ .pin_view = view }));
    try std.testing.expect(policy.apply(.{ .toggle_float = .{ .view = view, .box = float_box } }));
    try std.testing.expect(policy.apply(.{ .pin_view = view }));
    try std.testing.expect(policy.placement(view).?.pinned);
    try std.testing.expect(policy.apply(.{ .select = 1 }));
    const place = policy.placement(view).?;
    try std.testing.expectEqual(@as(WorkspaceId, 1), place.workspace);
    try std.testing.expectEqual(types.Mode.floating, place.mode);
    try std.testing.expect(place.visible);
}

test "focus cycle advances the sequence and unmap restores the newest survivor" {
    const first: ViewRef = .{ .id = 1 };
    const second: ViewRef = .{ .id = 2 };
    const third: ViewRef = .{ .id = 3 };
    const area: Box = .{ .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    for ([_]ViewRef{ first, second, third }) |view| {
        try std.testing.expect(policy.apply(.{ .map = .{ .view = view } }));
    }
    try std.testing.expect(policy.apply(.cycle));
    try std.testing.expectEqual(first, policy.focus.current.?);
    try std.testing.expectEqual(@as(u64, 4), policy.focus.focus_counter);
    try std.testing.expect(policy.apply(.{ .focus = second }));
    try std.testing.expect(policy.apply(.{ .unmap = second }));
    try std.testing.expectEqual(first, policy.focus.current.?);
    try std.testing.expect(!policy.apply(.{ .focus = second }));
}

test "a mapped float lands in a floater and skip-focus leaves focus alone" {
    const first: ViewRef = .{ .id = 1 };
    const second: ViewRef = .{ .id = 2 };
    const area: Box = .{ .width = 1280, .height = 720 };
    const float_box: Box = .{ .x = 10, .y = 10, .width = 400, .height = 300 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = first } }));
    try std.testing.expect(
        policy.apply(.{ .map = .{ .view = second, .float = float_box, .focus = false } }),
    );
    const place = policy.placement(second).?;
    try std.testing.expectEqual(types.Mode.floating, place.mode);
    try std.testing.expectEqual(float_box, place.assigned_box);
    try std.testing.expectEqual(first, policy.focus.current.?);
}

test "a modal child holds focus and releases it when the flag clears" {
    const parent: ViewRef = .{ .id = 1 };
    const child: ViewRef = .{ .id = 2 };
    const area: Box = .{ .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = parent } }));
    policy.addRelation(child, parent, true);
    try std.testing.expect(policy.apply(.{ .map = .{
        .view = child,
        .float = .{ .x = 100, .y = 100, .width = 300, .height = 200 },
    } }));
    try std.testing.expectEqual(child, policy.focus.current.?);

    try std.testing.expect(policy.apply(.cycle));
    try std.testing.expectEqual(child, policy.focus.current.?);
    try std.testing.expect(policy.apply(.{ .focus = parent }));
    try std.testing.expectEqual(child, policy.focus.current.?);

    policy.clearRelations();
    try std.testing.expect(policy.apply(.cycle));
    try std.testing.expectEqual(parent, policy.focus.current.?);
}

test "move-window and focus-window cross a hidden workspace" {
    const view: ViewRef = .{ .id = 1 };
    const area: Box = .{ .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = view } }));
    try std.testing.expectEqual(@as(u64, 1), policy.focusSeqFor(view).?);
    try std.testing.expect(policy.moveView(view, 1));
    try std.testing.expectEqual(@as(WorkspaceId, 1), policy.placement(view).?.workspace);
    try std.testing.expect(!policy.placement(view).?.visible);
    try std.testing.expect(policy.showView(view));
    try std.testing.expect(policy.placement(view).?.visible);
    try std.testing.expectEqual(@as(?WorkspaceId, 1), policy.screens[0].?.visible);
    try std.testing.expectEqual(view, policy.focus.current.?);
}

test "a lifted tile reflows its sibling and drops beside it" {
    const first: ViewRef = .{ .id = 1 };
    const second: ViewRef = .{ .id = 2 };
    const area: Box = .{ .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = first } }));
    try std.testing.expect(policy.apply(.{ .map = .{ .view = second } }));
    const before = policy.placement(second).?.assigned_box.width;
    const dragged_box = policy.placement(first).?.assigned_box;
    try std.testing.expect(policy.apply(.{ .begin_drag = .{ .view = first, .box = dragged_box } }));
    try std.testing.expect(policy.placement(first).?.mode == .tiled);
    try std.testing.expect(policy.placement(second).?.assigned_box.width > before);
    try std.testing.expect(policy.apply(.{ .end_drag = .{ .view = first, .x = 1000, .y = 360 } }));
    try std.testing.expect(
        policy.placement(first).?.assigned_box.x > policy.placement(second).?.assigned_box.x,
    );
    try std.testing.expectEqual(first, policy.focus.current.?);
}

test "cancellation restores the reserved split after the user switches workspace" {
    const first: ViewRef = .{ .id = 1 };
    const second: ViewRef = .{ .id = 2 };
    const area: Box = .{ .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, area, area);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = first } }));
    try std.testing.expect(policy.apply(.{ .map = .{ .view = second } }));
    try std.testing.expect(policy.apply(.{ .resize_drag = .{ .view = first, .dx = 87, .dy = 0 } }));
    const before = policy.placement(first).?.assigned_box;
    try std.testing.expect(policy.apply(.{ .begin_drag = .{ .view = first, .box = before } }));
    try std.testing.expect(policy.apply(.{ .select = 2 }));
    try std.testing.expect(policy.apply(.cancel_drag));
    try std.testing.expectEqual(@as(?Dragged, null), policy.drag);
    try std.testing.expectEqual(before, policy.placement(first).?.assigned_box);
    try std.testing.expect(policy.apply(.{ .select = 0 }));
    try std.testing.expect(policy.apply(.{ .begin_drag = .{ .view = first, .box = before } }));
}

test "a full destination rejects the drop without moving the source tile" {
    const first: ViewRef = .{ .id = 1 };
    const left: Box = .{ .width = 1280, .height = 720 };
    const right: Box = .{ .x = 1280, .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, left, left);
    testSetOutput(&policy, 1, right, right);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = first } }));
    try std.testing.expect(policy.apply(.{ .map = .{ .view = .{ .id = 2 } } }));
    try std.testing.expect(policy.apply(.{ .activate_output = 1 }));
    for (3..35) |id| {
        try std.testing.expect(policy.apply(.{ .map = .{ .view = .{ .id = id } } }));
    }
    try std.testing.expect(!policy.apply(.{ .map = .{ .view = .{ .id = 35 } } }));
    try std.testing.expect(policy.apply(.{ .focus = first }));
    const before = policy.placement(first).?;
    try std.testing.expect(
        policy.apply(.{ .begin_drag = .{ .view = first, .box = before.assigned_box } }),
    );
    try std.testing.expect(policy.apply(.{ .end_drag = .{ .view = first, .x = 2000, .y = 360 } }));
    try std.testing.expectEqual(@as(?Dragged, null), policy.drag);
    try std.testing.expectEqual(before, policy.placement(first).?);
    try std.testing.expectEqual(first, policy.focus.current.?);
}

test "float-only workspace follows output movement, evacuation and return" {
    const view: ViewRef = .{ .id = 1 };
    const left: Box = .{ .width = 1280, .height = 720 };
    var right: Box = .{ .x = 1280, .width = 1280, .height = 720 };
    var geometry: [outputs_max]?OutputGeometry = @splat(null);
    geometry[0] = .{ .area = left, .full = left };
    geometry[1] = .{ .area = right, .full = right };
    var policy: Policy = .{};
    try std.testing.expect(policy.setOutputs(geometry));
    try std.testing.expect(policy.apply(.{ .activate_output = 1 }));
    const box: Box = .{ .x = right.x + 90, .y = 110, .width = 300, .height = 230 };
    try std.testing.expect(policy.apply(.{ .map = .{ .view = view, .float = box } }));
    right.x += 80;
    right.y -= 30;
    geometry[1] = .{ .area = right, .full = right };
    try std.testing.expect(policy.setOutputs(geometry));
    try std.testing.expectEqual(right.x + 90, policy.placement(view).?.assigned_box.x);
    geometry[1] = null;
    try std.testing.expect(policy.setOutputs(geometry));
    try std.testing.expectEqual(@as(?OutputId, 0), policy.placement(view).?.output);
    try std.testing.expectEqual(@as(i32, 90), policy.placement(view).?.assigned_box.x);
    try std.testing.expect(policy.placement(view).?.visible);
    geometry[1] = .{ .area = right, .full = right };
    try std.testing.expect(policy.setOutputs(geometry));
    try std.testing.expectEqual(@as(?OutputId, 1), policy.placement(view).?.output);
    try std.testing.expectEqual(right.y + 110, policy.placement(view).?.assigned_box.y);
    try std.testing.expectEqual(view, policy.focus.current.?);
}

test "a tile dropped on another output joins that output's workspace" {
    const view: ViewRef = .{ .id = 1 };
    const left: Box = .{ .width = 1280, .height = 720 };
    const right: Box = .{ .x = 1280, .width = 1280, .height = 720 };
    var policy: Policy = .{};
    testSetOutput(&policy, 0, left, left);
    testSetOutput(&policy, 1, right, right);
    try std.testing.expect(policy.apply(.{ .map = .{ .view = view } }));
    const box = policy.placement(view).?.assigned_box;
    try std.testing.expect(policy.apply(.{ .begin_drag = .{ .view = view, .box = box } }));
    try std.testing.expect(policy.apply(.{ .end_drag = .{ .view = view, .x = 2000, .y = 360 } }));
    const place = policy.placement(view).?;
    try std.testing.expectEqual(@as(?OutputId, 1), place.output);
    try std.testing.expectEqual(policy.screens[1].?.visible, place.workspace);
    try std.testing.expectEqual(@as(?OutputId, 1), policy.active_output);
}
