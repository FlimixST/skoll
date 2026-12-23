const std = @import("std");
const Box = @import("types.zig").Box;

pub const outputs_max = 10;
pub const OutputId = u8;
pub const WorkspaceId = u8;

pub const Output = struct {
    // Usable box for tiles and floats (the full box minus layer exclusive zones).
    area: Box,
    // Full connector box. A fullscreen view covers this, including the bar.
    full: Box = .{},
    visible: ?WorkspaceId = null,
};

// One workspace as the assignment policy sees it. The live Policy marshals
// these in and out so the rules stay free of trees, views and wlroots.
pub const Workspace = struct {
    home: ?OutputId = null,
    origin: ?OutputId = null,
    output: ?OutputId = null,
    needed: bool = false,
    has_windows: bool = false,
};

pub const Screen = struct {
    id: OutputId,
    visible: ?WorkspaceId = null,
};

fn live(id: ?OutputId, outputs: []const OutputId) bool {
    const target = id orelse return false;
    for (outputs) |output| {
        if (output == target) return true;
    }
    return false;
}

// Assign every workspace to a live output. Order is the rules: configured
// home, evacuation origin, stay put, evacuate, unassigned.
pub fn assignWorkspaces(workspaces: []Workspace, outputs: []const OutputId) void {
    for (workspaces) |*workspace| {
        if (live(workspace.home, outputs)) {
            workspace.output = workspace.home;
            workspace.origin = null;
        } else if (live(workspace.origin, outputs)) {
            workspace.output = workspace.origin;
            workspace.origin = null;
        } else if (live(workspace.output, outputs)) {
            // Still on a live output; unrelated hotplugs must not churn it.
        } else if (workspace.needed and outputs.len > 0) {
            // Preserve the first evacuated output across cascading disconnects.
            if (workspace.origin == null) {
                if (workspace.output) |output| workspace.origin = output;
            }
            workspace.output = outputs[0];
        } else {
            // Idle workspaces stay unassigned so a new output has something to
            // claim. A workspace that was in use keeps its origin for replug.
            if (workspace.needed and workspace.origin == null) {
                if (workspace.output) |output| workspace.origin = output;
            }
            workspace.output = null;
        }
    }
}

// Pick what each enabled output shows. Earlier outputs win a shared workspace,
// and an output with nothing of its own claims a free one.
pub fn assignActive(screens: []Screen, workspaces: []Workspace, focused: ?WorkspaceId) void {
    for (screens) |*screen| {
        if (screen.visible) |shown| {
            if (shown >= workspaces.len or workspaces[shown].output != screen.id) {
                screen.visible = null;
            }
        }
    }

    if (focused) |workspace| {
        if (workspace < workspaces.len) {
            if (workspaces[workspace].output) |output| {
                for (screens) |*screen| {
                    if (screen.id == output) screen.visible = workspace;
                }
            }
        }
    }

    for (screens, 0..) |screen, index| {
        const shown = screen.visible orelse continue;
        for (screens, 0..) |*other, other_index| {
            if (index == other_index) continue;
            if (other.visible == shown) other.visible = null;
        }
    }

    for (screens) |*screen| {
        if (screen.visible != null) continue;

        var best: ?usize = null;
        var best_rank: u8 = 4;
        for (workspaces, 0..) |workspace, index| {
            if (workspace.output != screen.id) continue;
            const homed = workspace.home == screen.id;
            const rank: u8 = if (homed)
                (if (workspace.has_windows) 0 else 1)
            else
                (if (workspace.has_windows) 2 else 3);
            if (rank < best_rank) {
                best_rank = rank;
                best = index;
            }
        }
        if (best == null) {
            for (workspaces, 0..) |workspace, index| {
                if (workspace.output == null and workspace.home == screen.id) {
                    best = index;
                    break;
                }
            }
        }
        if (best == null) {
            for (workspaces, 0..) |workspace, index| {
                if (workspace.output == null and workspace.home == null) {
                    best = index;
                    break;
                }
            }
        }
        if (best) |claimed| workspaces[claimed].output = screen.id;
        screen.visible = if (best) |claimed| @intCast(claimed) else null;
    }
}

test "home pulls a workspace back when its output appears" {
    var workspaces: [2]Workspace = @splat(.{});
    workspaces[0] = .{ .home = 0, .needed = true, .has_windows = true };
    const only_external = [_]OutputId{1};
    assignWorkspaces(&workspaces, &only_external);
    try std.testing.expectEqual(@as(?OutputId, 1), workspaces[0].output);

    const both = [_]OutputId{ 0, 1 };
    assignWorkspaces(&workspaces, &both);
    try std.testing.expectEqual(@as(?OutputId, 0), workspaces[0].output);
    try std.testing.expectEqual(@as(?OutputId, null), workspaces[0].origin);
}

test "evacuation records origin and replug restores it" {
    var workspaces: [2]Workspace = @splat(.{});
    workspaces[0] = .{ .output = 1, .needed = true, .has_windows = true };
    const panel_only = [_]OutputId{0};
    assignWorkspaces(&workspaces, &panel_only);
    try std.testing.expectEqual(@as(?OutputId, 0), workspaces[0].output);
    try std.testing.expectEqual(@as(?OutputId, 1), workspaces[0].origin);

    const both = [_]OutputId{ 0, 1 };
    assignWorkspaces(&workspaces, &both);
    try std.testing.expectEqual(@as(?OutputId, 1), workspaces[0].output);
    try std.testing.expectEqual(@as(?OutputId, null), workspaces[0].origin);
}

test "two outputs never show the same workspace" {
    var workspaces: [2]Workspace = @splat(.{});
    workspaces[0] = .{ .output = 0, .has_windows = true };
    var screens = [_]Screen{
        .{ .id = 0, .visible = 0 },
        .{ .id = 1, .visible = 0 },
    };
    assignActive(&screens, &workspaces, null);
    try std.testing.expectEqual(@as(?WorkspaceId, 0), screens[0].visible);
    try std.testing.expectEqual(@as(?WorkspaceId, 1), screens[1].visible);
}

test "focus follows an evacuated workspace" {
    var workspaces: [2]Workspace = @splat(.{});
    workspaces[0] = .{ .output = 1, .has_windows = true };
    workspaces[1] = .{ .output = 1 };
    var screens = [_]Screen{
        .{ .id = 0, .visible = 1 },
        .{ .id = 1, .visible = 0 },
    };
    assignActive(&screens, &workspaces, 0);
    try std.testing.expectEqual(@as(?WorkspaceId, 0), screens[1].visible);
}

test "sequential disconnect of all outputs keeps original origin" {
    var workspaces: [2]Workspace = @splat(.{});
    workspaces[0] = .{ .output = 0, .needed = true, .has_windows = true };
    workspaces[1] = .{ .output = 1, .needed = true, .has_windows = true };

    const only_second = [_]OutputId{1};
    assignWorkspaces(&workspaces, &only_second);
    try std.testing.expectEqual(@as(?OutputId, 1), workspaces[0].output);
    try std.testing.expectEqual(@as(?OutputId, 0), workspaces[0].origin);

    const none = [_]OutputId{};
    assignWorkspaces(&workspaces, &none);
    try std.testing.expectEqual(@as(?OutputId, null), workspaces[0].output);
    try std.testing.expectEqual(@as(?OutputId, 0), workspaces[0].origin);
    try std.testing.expectEqual(@as(?OutputId, null), workspaces[1].output);
    try std.testing.expectEqual(@as(?OutputId, 1), workspaces[1].origin);

    const both = [_]OutputId{ 0, 1 };
    assignWorkspaces(&workspaces, &both);
    try std.testing.expectEqual(@as(?OutputId, 0), workspaces[0].output);
    try std.testing.expectEqual(@as(?OutputId, 1), workspaces[1].output);
    try std.testing.expectEqual(@as(?OutputId, null), workspaces[0].origin);
    try std.testing.expectEqual(@as(?OutputId, null), workspaces[1].origin);
}
