const std = @import("std");
const Server = @import("../server.zig").Server;
const wlr = @import("wlroots");
const schema = @import("../config/schema.zig");
const Box = @import("../wm/types.zig").Box;
const wire = @import("wire.zig");

const Decimal = struct {
    value: f32,

    pub fn jsonStringify(self: Decimal, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        try jw.print("{d}", .{self.value});
    }
};

const WindowId = struct {
    ipc_id: ?[]const u8,
    view_id: u64,

    pub fn jsonStringify(self: WindowId, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        if (self.ipc_id) |id| {
            try wire.sanitized(id).jsonStringify(jw);
        } else {
            try jw.print("\"{d}\"", .{self.view_id});
        }
    }
};

pub fn snapshot(gpa: std.mem.Allocator, server: *const Server) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };

    try jw.beginObject();
    try writeOutputs(&jw, server);
    try writeCursor(&jw, server);
    try writeWorkspaces(&jw, server);
    try writeWindows(&jw, server);
    try writeActiveWindow(&jw, server);
    try writeLayers(&jw, server);
    try writeKeyboard(&jw, server);
    try jw.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn writeOutputs(jw: *std.json.Stringify, server: *const Server) std.Io.Writer.Error!void {
    try jw.objectField("outputs");
    try jw.beginArray();
    for (server.outputs.slots, 0..) |slot, index| {
        const output = slot.live orelse continue;
        var box: wlr.Box = undefined;
        server.layout.getBox(output.object, &box);
        const id: u8 = @intCast(index);
        var active: u8 = 0;
        if (output.object.enabled) {
            if (server.policy.screens[id]) |screen| {
                if (screen.visible) |workspace| active = workspace + 1;
            }
        }
        const usable: Box = if (!output.object.enabled)
            .{}
        else
            server.layer.usable[id] orelse Box.from(box);

        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(wire.sanitized(slot.name orelse ""));
        try jw.objectField("enabled");
        try jw.write(output.object.enabled);
        try jw.objectField("active");
        try jw.write(active);
        try jw.objectField("focused");
        try jw.write(server.policy.active_output == id);
        try jw.objectField("x");
        try jw.write(box.x);
        try jw.objectField("y");
        try jw.write(box.y);
        try jw.objectField("width");
        try jw.write(box.width);
        try jw.objectField("height");
        try jw.write(box.height);
        try jw.objectField("scale");
        try jw.write(Decimal{ .value = output.object.scale });
        try jw.objectField("mode");
        if (output.object.current_mode) |current| {
            try jw.print("\"{d}x{d}@{d}\"", .{
                current.width,
                current.height,
                roundedHz(current.refresh),
            });
        } else {
            try jw.print("\"{d}x{d}\"", .{ output.object.width, output.object.height });
        }
        try jw.objectField("modes");
        try jw.beginArray();
        var modes = output.object.modes.iterator(.forward);
        while (modes.next()) |mode_entry| {
            try jw.print("\"{d}x{d}@{d}\"", .{
                mode_entry.width,
                mode_entry.height,
                roundedHz(mode_entry.refresh),
            });
        }
        try jw.endArray();
        try jw.objectField("transform");
        try jw.write(@backingInt(output.object.transform));
        try jw.objectField("usable");
        try jw.write(usable);
        try jw.endObject();
    }
    try jw.endArray();
}

fn roundedHz(refresh_mhz: i32) i32 {
    return @divTrunc(refresh_mhz + 500, 1000);
}

fn writeCursor(jw: *std.json.Stringify, server: *const Server) std.Io.Writer.Error!void {
    try jw.objectField("cursor");
    try jw.write(.{
        .x = @as(i64, @intFromFloat(server.input.cursor.object.x)),
        .y = @as(i64, @intFromFloat(server.input.cursor.object.y)),
    });
}

fn writeWorkspaces(jw: *std.json.Stringify, server: *const Server) std.Io.Writer.Error!void {
    try jw.objectField("workspaces");
    try jw.beginObject();
    try jw.objectField("active");
    const active = server.policy.activeWorkspace();
    try jw.write(if (active) |id| @as(i64, id) + 1 else 0);

    try jw.objectField("occupied");
    try jw.beginArray();
    for (0..server.policy.workspace_count) |index| {
        const workspace_id: u8 = @intCast(index);
        if (!server.policy.isVisible(workspace_id) and !server.policy.hasWindows(workspace_id)) {
            continue;
        }
        try jw.write(@as(i64, workspace_id) + 1);
    }
    try jw.endArray();

    try jw.objectField("urgent");
    try jw.beginArray();
    var urgent_mask: [schema.workspaces_max]bool = @splat(false);
    var views = server.views.valueIterator();
    while (views.next()) |entry| {
        const view = entry.*;
        if (!view.urgent) continue;
        const place = server.policy.placement(view.ref) orelse continue;
        urgent_mask[place.workspace] = true;
    }
    for (0..server.policy.workspace_count) |index| {
        if (!urgent_mask[index]) continue;
        try jw.write(@as(i64, @intCast(index)) + 1);
    }
    try jw.endArray();
    try jw.endObject();
}

fn writeWindows(jw: *std.json.Stringify, server: *const Server) std.Io.Writer.Error!void {
    try jw.objectField("windows");
    try jw.beginArray();
    var iterator = server.views.valueIterator();
    while (iterator.next()) |entry| {
        const view = entry.*;
        if (view.window == null) continue;
        if (view.unmanaged) continue;
        const place = server.policy.placement(view.ref) orelse continue;
        // Report layout geometry rather than transient slide/scale animation state.
        const frame = place.assigned_box;
        const output_name = if (place.output) |output_id|
            server.outputs.slots[output_id].name orelse ""
        else
            "";
        const focused = if (server.focus.policy_focused) |reference|
            reference.eql(view.ref)
        else
            false;

        try jw.write(.{
            .id = WindowId{ .ipc_id = view.ipcId(), .view_id = view.ref.id },
            .appId = wire.sanitized(spanOrEmpty(view.appId())),
            .title = wire.sanitized(spanOrEmpty(view.title())),
            .icon = wire.sanitized(view.icon orelse ""),
            .tag = wire.sanitized(view.tag orelse ""),
            .workspace = @as(i64, place.workspace) + 1,
            .output = wire.sanitized(output_name),
            .floating = place.mode != .tiled,
            .fullscreen = place.mode == .fullscreen,
            .pinned = place.pinned,
            .focused = focused,
            .urgent = view.urgent,
            .pid = view.pid(),
            .focusSeq = server.policy.focusSeqFor(view.ref) orelse 0,
            .x = frame.x,
            .y = frame.y,
            .width = frame.width,
            .height = frame.height,
        });
    }
    try jw.endArray();
}

fn writeActiveWindow(jw: *std.json.Stringify, server: *const Server) std.Io.Writer.Error!void {
    try jw.objectField("activeWindow");
    const focused = if (server.focus.policy_focused) |reference|
        server.resolve(reference)
    else
        null;
    const view = focused orelse {
        try jw.write(null);
        return;
    };
    try jw.write(.{
        .appId = wire.sanitized(spanOrEmpty(view.appId())),
        .title = wire.sanitized(spanOrEmpty(view.title())),
        .icon = wire.sanitized(view.icon orelse ""),
        .tag = wire.sanitized(view.tag orelse ""),
    });
}

fn writeLayers(jw: *std.json.Stringify, server: *const Server) std.Io.Writer.Error!void {
    try jw.objectField("layers");
    try jw.beginArray();
    for (server.layer.surfaces.items) |surface| {
        const handle = surface.handle;
        const output_name = if (handle.output) |object|
            if (server.outputs.idOf(object)) |output_id|
                server.outputs.slots[output_id].name orelse ""
            else
                ""
        else
            "";
        var lx: c_int = 0;
        var ly: c_int = 0;
        _ = wlr.SceneNode.coords(&surface.scene.tree.node, &lx, &ly);
        var origin: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        if (handle.output) |object| server.layout.getBox(object, &origin);
        try jw.write(.{
            .namespace = wire.sanitized(std.mem.span(handle.namespace)),
            .output = wire.sanitized(output_name),
            .layer = @backingInt(handle.current.layer),
            .mapped = surface.mapped,
            .x = lx - origin.x,
            .y = ly - origin.y,
            .width = handle.current.actual_width,
            .height = handle.current.actual_height,
        });
    }
    try jw.endArray();
}

fn writeKeyboard(jw: *std.json.Stringify, server: *const Server) std.Io.Writer.Error!void {
    const keyboard = server.input.seat.getKeyboard();
    const keymap = if (keyboard) |source| source.keymap else null;
    const codes = server.config.keyboard_layout;
    const code_count = wire.layoutCount(codes);
    const layout_count: u32 = if (keymap) |map| map.numLayouts() else @intCast(code_count);
    const use_codes = code_count != 0 and code_count == layout_count;

    try jw.objectField("keyboard");
    try jw.beginObject();
    try jw.objectField("layouts");
    try jw.beginArray();
    if (use_codes) {
        var split = std.mem.splitScalar(u8, codes, ',');
        while (split.next()) |item| {
            const code = wire.layoutCode(item);
            if (code.len == 0) continue;
            try jw.write(wire.sanitized(code));
        }
    } else if (keymap) |map| {
        for (0..layout_count) |index| {
            const name = if (map.layoutGetName(@intCast(index))) |ptr| std.mem.span(ptr) else "";
            try jw.write(wire.sanitized(name));
        }
    }
    try jw.endArray();

    try jw.objectField("variants");
    try jw.beginArray();
    if (use_codes) {
        var split = std.mem.splitScalar(u8, codes, ',');
        while (split.next()) |item| {
            if (wire.layoutCode(item).len == 0) continue;
            try jw.write(wire.sanitized(wire.layoutVariant(item)));
        }
    }
    try jw.endArray();

    try jw.objectField("current");
    try jw.write(if (keyboard) |source| source.modifiers.group else 0);
    try jw.endObject();
}

fn spanOrEmpty(text: ?[*:0]const u8) []const u8 {
    return if (text) |value| std.mem.span(value) else "";
}
