const std = @import("std");
const Server = @import("../server.zig").Server;
const schema = @import("../config/schema.zig");
const wire = @import("../ipc/wire.zig");

pub fn execute(server: *Server, action: schema.Action, arg: []const u8) void {
    switch (action) {
        .close_focused_window => server.closeFocused(),
        .quit => server.display.terminate(),
        .reload_config => server.reload(),
        .focus_next_window => server.dispatch(.cycle),
        .focus_workspace => {
            const workspace = workspaceArg(arg, server.config.workspaces) orelse return;
            server.dispatch(.{ .select = workspace });
        },
        .send_to_workspace => {
            const workspace = workspaceArg(arg, server.config.workspaces) orelse return;
            const focused = server.policy.focus.current orelse return;
            const view = server.resolve(focused) orelse return;
            _ = server.moveWindow(view, workspace);
        },
        .fullscreen_focused_window => server.toggleFullscreenFocused(),
        .float_focused_window => server.toggleFloatingFocused(),
        .pin => server.togglePinFocused(),
        .run_command => server.spawn(arg),
    }
}

pub fn executeMouse(server: *Server, action: schema.MouseAction) void {
    switch (action) {
        .swap_tile, .resize_tile => {},
        .focus_next_window => server.dispatch(.cycle),
        .focus_previous_window => server.dispatch(.cycle_previous),
        .focus_next_workspace => cycleWorkspace(server, 1),
        .focus_previous_workspace => cycleWorkspace(server, -1),
    }
}

pub fn executeByName(server: *Server, name: []const u8, arg_int: ?i64, arg_str: []const u8) bool {
    if (std.mem.eql(u8, name, "exit")) {
        server.display.terminate();
        return true;
    }
    if (schema.mouseActionFromName(name)) |mouse_action| {
        if (mouse_action != .swap_tile and mouse_action != .resize_tile) {
            executeMouse(server, mouse_action);
            return true;
        }
    }
    const action = schema.actionFromName(name) orelse return false;
    switch (action) {
        .focus_workspace => {
            const number = arg_int orelse return true;
            const workspace = wire.workspaceIndex(number, server.config.workspaces) orelse return true;
            server.dispatch(.{ .select = workspace });
        },
        .send_to_workspace => {
            const focused = server.policy.focus.current orelse return true;
            const view = server.resolve(focused) orelse return true;
            const number = arg_int orelse return true;
            const workspace = wire.workspaceIndex(number, server.config.workspaces) orelse return true;
            _ = server.moveWindow(view, workspace);
        },
        else => execute(server, action, arg_str),
    }
    return true;
}

pub fn cycleWorkspace(server: *Server, delta: i32) void {
    const current = server.policy.activeWorkspace() orelse return;
    const count: i32 = server.policy.workspace_count;
    if (count <= 0) return;
    const next: u8 = @intCast(@mod(@as(i32, current) + delta, count));
    server.dispatch(.{ .select = next });
}

fn workspaceArg(text: []const u8, count: u8) ?u8 {
    const number = std.fmt.parseInt(i64, text, 10) catch return null;
    return wire.workspaceIndex(number, count);
}
