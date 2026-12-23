const std = @import("std");
const Server = @import("../server.zig").Server;
const schema = @import("../config/schema.zig");
const actions = @import("../wm/actions.zig");
const wire = @import("wire.zig");
const json = std.json;

const Command = enum {
    workspace,
    dispatch,
    move_window,
    focus_window,
    close_window,
    keyboard,
    output,
    reload,
    exit,
};

const command_map = std.StaticStringMap(Command).initComptime(.{
    .{ "workspace", .workspace },
    .{ "dispatch", .dispatch },
    .{ "move-window", .move_window },
    .{ "focus-window", .focus_window },
    .{ "close-window", .close_window },
    .{ "keyboard", .keyboard },
    .{ "output", .output },
    .{ "reload", .reload },
    .{ "exit", .exit },
});

pub fn handle(server: *Server, line: []const u8) void {
    if (line.len == 0) return;
    const parsed = json.parseFromSlice(json.Value, server.gpa, line, .{}) catch |err| {
        std.log.warn("ipc: invalid json: {t}", .{err});
        return;
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => {
            std.log.warn("ipc: command is not an object", .{});
            return;
        },
    };
    const command = stringField(object, "cmd") orelse {
        std.log.warn("ipc: command has no cmd", .{});
        return;
    };
    const tag = command_map.get(command) orelse {
        std.log.warn("ipc: unknown command {s}", .{command});
        return;
    };
    switch (tag) {
        .workspace => commandWorkspace(server, object),
        .dispatch => commandDispatch(server, object),
        .move_window => commandMoveWindow(server, object),
        .focus_window => commandFocusWindow(server, object),
        .close_window => commandCloseWindow(server, object),
        .keyboard => commandKeyboard(server, object),
        .output => commandOutput(server, object),
        .reload => server.reload(),
        .exit => server.display.terminate(),
    }
}

fn commandWorkspace(server: *Server, object: json.ObjectMap) void {
    const number = integerField(object, "n") orelse return;
    const workspace = wire.workspaceIndex(number, server.config.workspaces) orelse return;
    server.dispatch(.{ .select = workspace });
}

fn commandDispatch(server: *Server, object: json.ObjectMap) void {
    const action = stringField(object, "action") orelse return;
    if (!actions.executeByName(
        server,
        action,
        argInteger(object),
        stringField(object, "arg") orelse "",
    )) {
        std.log.info("ipc: dispatch {s} ignored", .{action});
    }
}

fn commandMoveWindow(server: *Server, object: json.ObjectMap) void {
    const id = stringField(object, "id") orelse return;
    const number = integerField(object, "workspace") orelse return;
    const workspace = wire.workspaceIndex(number, server.config.workspaces) orelse return;
    const view = server.viewById(id) orelse return;
    _ = server.moveWindow(view, workspace);
}

fn commandFocusWindow(server: *Server, object: json.ObjectMap) void {
    const id = stringField(object, "id") orelse return;
    const view = server.viewById(id) orelse return;
    _ = server.focusWindow(view);
}

fn commandCloseWindow(server: *Server, object: json.ObjectMap) void {
    const id = stringField(object, "id") orelse return;
    const view = server.viewById(id) orelse return;
    view.close();
}

fn commandKeyboard(server: *Server, object: json.ObjectMap) void {
    const index = integerField(object, "layout") orelse return;
    if (index < 0) return;
    const target: u32 = @intCast(index);
    var changed = false;
    var devices = server.input.devices.valueIterator();
    while (devices.next()) |entry| {
        const device = entry.*;
        if (device.object.type != .keyboard) continue;
        const keyboard = device.object.toKeyboard();
        const keymap = keyboard.keymap orelse continue;
        if (target >= keymap.numLayouts()) continue;
        var modifiers = keyboard.modifiers;
        modifiers.group = target;
        keyboard.notifyModifiers(modifiers);
        changed = true;
    }
    if (changed) server.changed();
}

fn commandOutput(server: *Server, object: json.ObjectMap) void {
    const name = stringField(object, "name") orelse return;
    const enabled = boolField(object, "enabled");
    const transform_value = integerField(object, "transform");
    const transform: ?u8 = if (transform_value) |value| blk: {
        if (value < 0 or value > 7) return;
        break :blk @intCast(value);
    } else null;
    const scale = floatField(object, "scale");
    const mode = stringField(object, "mode");
    const position = stringField(object, "position");
    if ((enabled == null and object.contains("enabled")) or
        (transform == null and object.contains("transform")) or
        (scale == null and object.contains("scale")) or
        (mode == null and object.contains("mode")) or
        (position == null and object.contains("position"))) return;
    if (!server.outputs.update(name, .{
        .enabled = enabled,
        .transform = transform,
        .scale = scale,
        .mode = mode,
        .position = position,
    })) return;

    const arena = server.config.allocator(server.gpa);
    var existing: ?*schema.OutputCfg = null;
    for (server.config.outputs.items) |*item| {
        if (std.mem.eql(u8, item.name, name)) {
            existing = item;
            break;
        }
    }
    const output = existing orelse blk: {
        const added: schema.OutputCfg = .{ .name = arena.dupe(u8, name) catch return };
        server.config.outputs.append(arena, added) catch return;
        break :blk server.config.outputs.lastPtr().?;
    };
    if (mode) |text| output.mode = arena.dupe(u8, text) catch output.mode;
    if (enabled) |on| {
        if (!on) {
            output.mode = "disable";
        } else if (std.mem.eql(u8, output.mode, "disable")) {
            output.mode = "preferred";
        }
    }
    if (position) |text| output.position = arena.dupe(u8, text) catch output.position;
    if (scale) |value| output.scale = value;
    if (transform) |value| output.transform = @intCast(value);
}

fn argInteger(object: json.ObjectMap) ?i64 {
    const value = object.get("arg") orelse return null;
    return switch (value) {
        .integer => |inner| inner,
        .string => |inner| std.fmt.parseInt(i64, inner, 10) catch null,
        else => null,
    };
}

fn fieldAs(
    object: json.ObjectMap,
    name: []const u8,
    comptime tag: std.meta.Tag(json.Value),
) ?@FieldType(json.Value, @tagName(tag)) {
    const value = object.get(name) orelse return null;
    return if (value == tag) @field(value, @tagName(tag)) else null;
}

fn stringField(object: json.ObjectMap, name: []const u8) ?[]const u8 {
    return fieldAs(object, name, .string);
}

fn integerField(object: json.ObjectMap, name: []const u8) ?i64 {
    return fieldAs(object, name, .integer);
}

fn boolField(object: json.ObjectMap, name: []const u8) ?bool {
    return fieldAs(object, name, .bool);
}

fn floatField(object: json.ObjectMap, name: []const u8) ?f32 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .float => |inner| @floatCast(inner),
        .integer => |inner| @floatFromInt(inner),
        else => null,
    };
}
