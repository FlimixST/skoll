const std = @import("std");

pub const BellView = struct {
    app_id: []const u8,
    title: []const u8,
    workspace: u8,
};

pub const Position = union(enum) {
    auto,
    pixels: struct { x: i32, y: i32 },
};

// Write `text` escaped as a JSON string body with quotes. Drops C0 controls
// other than \n/\t/\r and replaces invalid UTF-8 bytes with U+FFFD.
pub fn writeString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte == '"' or byte == '\\') {
            try writer.writeByte('\\');
            try writer.writeByte(byte);
            index += 1;
        } else if (byte == '\n') {
            try writer.writeAll("\\n");
            index += 1;
        } else if (byte == '\t') {
            try writer.writeAll("\\t");
            index += 1;
        } else if (byte == '\r') {
            try writer.writeAll("\\r");
            index += 1;
        } else if (byte < 0x20) {
            index += 1;
        } else if (byte < 0x80) {
            try writer.writeByte(byte);
            index += 1;
        } else {
            var length: usize = 0;
            var low: u8 = 0x80;
            var high: u8 = 0xBF;
            if (byte >= 0xC2 and byte <= 0xDF) {
                length = 2;
            } else if (byte >= 0xE0 and byte <= 0xEF) {
                length = 3;
                if (byte == 0xE0) low = 0xA0 else if (byte == 0xED) high = 0x9F;
            } else if (byte >= 0xF0 and byte <= 0xF4) {
                length = 4;
                if (byte == 0xF0) low = 0x90 else if (byte == 0xF4) high = 0x8F;
            }
            var valid = length > 0 and index + length <= text.len;
            if (valid) {
                for (1..length) |offset| {
                    const next = text[index + offset];
                    const floor: u8 = if (offset == 1) low else 0x80;
                    const ceiling: u8 = if (offset == 1) high else 0xBF;
                    if (next < floor or next > ceiling) {
                        valid = false;
                        break;
                    }
                }
            }
            if (valid) {
                try writer.writeAll(text[index .. index + length]);
                index += length;
            } else {
                try writer.writeAll("\xef\xbf\xbd");
                index += 1;
            }
        }
    }
    try writer.writeByte('"');
}

pub const Sanitized = struct {
    text: []const u8,

    pub fn jsonStringify(self: Sanitized, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        try jw.beginWriteRaw();
        try writeString(jw.writer, self.text);
        jw.endWriteRaw();
    }
};

pub fn sanitized(text: []const u8) Sanitized {
    return .{ .text = text };
}

pub fn eventBell(gpa: std.mem.Allocator, view: ?BellView) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    if (view) |rang| {
        try jw.write(.{
            .event = "bell",
            .appId = sanitized(rang.app_id),
            .title = sanitized(rang.title),
            .workspace = rang.workspace,
        });
    } else {
        try jw.write(.{ .event = "bell" });
    }
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

// Workspace numbers are 1-based on the wire and 0-based in the WM.
pub fn workspaceIndex(number: i64, count: u8) ?u8 {
    if (number < 1 or number > count) return null;
    return @intCast(number - 1);
}

pub fn parsePosition(text: []const u8) ?Position {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.eql(u8, trimmed, "auto")) return .auto;
    const cross = std.mem.findScalar(u8, trimmed, 'x') orelse return null;
    const x = std.fmt.parseInt(i32, trimmed[0..cross], 10) catch return null;
    const y = std.fmt.parseInt(i32, trimmed[cross + 1 ..], 10) catch return null;
    return .{ .pixels = .{ .x = x, .y = y } };
}

// Layout codes come from keyboard layout config, one per comma-separated item: `us`,
// `ru(phonetic)`. The variant is the parenthesised part.
pub fn layoutCode(item: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, item, " \t");
    const paren = std.mem.findScalar(u8, trimmed, '(') orelse return trimmed;
    return std.mem.trim(u8, trimmed[0..paren], " \t");
}

pub fn layoutVariant(item: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, item, " \t");
    const paren = std.mem.findScalar(u8, trimmed, '(') orelse return "";
    const close = std.mem.findScalarPos(u8, trimmed, paren + 1, ')') orelse return "";
    return trimmed[paren + 1 .. close];
}

pub fn layoutCount(text: []const u8) usize {
    var count: usize = 0;
    var split = std.mem.splitScalar(u8, text, ',');
    while (split.next()) |item| {
        if (layoutCode(item).len != 0) count += 1;
    }
    return count;
}

test "json strings escape quotes, keep tab/newline and drop other controls" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeString(&out.writer, "a\"b\\c\nd\te\rf\x01g\xff");
    try std.testing.expectEqualStrings(
        "\"a\\\"b\\\\c\\nd\\te\\rfg\u{fffd}\"",
        out.written(),
    );
}

test "bell lines match the documented framing" {
    const gpa = std.testing.allocator;
    {
        const line = try eventBell(gpa, null);
        defer gpa.free(line);
        try std.testing.expectEqualStrings("{\"event\":\"bell\"}\n", line);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
    }
    {
        const line = try eventBell(gpa, .{ .app_id = "kitty", .title = "~", .workspace = 3 });
        defer gpa.free(line);
        try std.testing.expectEqualStrings(
            "{\"event\":\"bell\",\"appId\":\"kitty\",\"title\":\"~\",\"workspace\":3}\n",
            line,
        );
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("workspace").?.integer);
        try std.testing.expectEqualStrings("kitty", parsed.value.object.get("appId").?.string);
    }
}

test "workspace bounds and layout parts" {
    try std.testing.expectEqual(@as(?u8, 0), workspaceIndex(1, 10));
    try std.testing.expectEqual(@as(?u8, 9), workspaceIndex(10, 10));
    try std.testing.expectEqual(@as(?u8, null), workspaceIndex(0, 10));
    try std.testing.expectEqual(@as(?u8, null), workspaceIndex(11, 10));

    try std.testing.expectEqualStrings("us", layoutCode(" us "));
    try std.testing.expectEqualStrings("ru", layoutCode("ru(phonetic)"));
    try std.testing.expectEqualStrings("phonetic", layoutVariant("ru(phonetic)"));
    try std.testing.expectEqualStrings("", layoutVariant("us"));
    try std.testing.expectEqual(@as(usize, 2), layoutCount("us, ru(phonetic)"));
    try std.testing.expectEqual(@as(usize, 0), layoutCount(" , "));
}

test "output positions parse auto and pixel pairs" {
    try std.testing.expectEqual(Position.auto, parsePosition("auto").?);
    const pixels = parsePosition("1920x-1080").?;
    try std.testing.expectEqual(@as(i32, 1920), pixels.pixels.x);
    try std.testing.expectEqual(@as(i32, -1080), pixels.pixels.y);
    try std.testing.expectEqual(@as(?Position, null), parsePosition("1920"));
}
