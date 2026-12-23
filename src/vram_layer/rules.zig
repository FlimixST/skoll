const std = @import("std");

pub const Mode = enum { max, reserve };
pub const Policy = enum { oom, spill };

pub const Rule = struct {
    mode: Mode,
    bytes: u64,
    policy: Policy,
};

// Keep at least 64 MiB visible on a DEVICE_LOCAL heap so a reserve larger than
// the GPU's VRAM does not advertise a zero-byte heap and crash drivers on init.
pub const min_heap_bytes: u64 = 64 * 1024 * 1024;

pub fn matchRuleText(rules_text: []const u8, cmdline: []const u8) ?Rule {
    if (rules_text.len == 0 or cmdline.len == 0) return null;

    var lines = std.mem.splitScalar(u8, rules_text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        var fields = std.mem.splitScalar(u8, line, '\t');
        const mode_text = fields.next() orelse continue;
        const bytes_text = fields.next() orelse continue;
        const policy_text = fields.next() orelse continue;
        const pattern = fields.next() orelse continue;
        if (pattern.len == 0) continue;

        const mode: Mode = if (std.mem.eql(u8, mode_text, "max"))
            .max
        else if (std.mem.eql(u8, mode_text, "reserve"))
            .reserve
        else
            continue;

        const bytes = std.fmt.parseInt(u64, bytes_text, 10) catch continue;
        if (bytes == 0) continue;

        const policy: Policy = if (std.mem.eql(u8, policy_text, "oom"))
            .oom
        else if (std.mem.eql(u8, policy_text, "spill"))
            .spill
        else
            continue;

        if (containsIgnoreCase(cmdline, pattern)) {
            return .{ .mode = mode, .bytes = bytes, .policy = policy };
        }
    }
    return null;
}

pub fn effectiveHeapCap(real_size: u64, rule: Rule) u64 {
    if (real_size == 0) return 0;
    const floor = @min(real_size, min_heap_bytes);
    return switch (rule.mode) {
        .max => @max(floor, @min(real_size, rule.bytes)),
        .reserve => if (real_size > rule.bytes)
            @max(floor, real_size - rule.bytes)
        else
            floor,
    };
}

pub fn normalizeCmdline(buf: []u8) []const u8 {
    for (buf) |*byte| {
        if (byte.* == 0) byte.* = ' ';
    }
    return std.mem.trim(u8, buf, " \t\r\n");
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const last = haystack.len - needle.len;
    var index: usize = 0;
    while (index <= last) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) {
            return true;
        }
    }
    return false;
}

test "matchRuleText picks the first case-insensitive substring match" {
    const rules_text =
        "reserve\t2147483648\tspill\tPalworld\n" ++
        "max\t6442450944\toom\tPalworld-Win64\n" ++
        "max\t4294967296\toom\tCyberpunk\n";

    var cmdline_buf = "Z:\\Steam\\steamapps\\common\\Palworld\\Palworld-Win64-Shipping.exe\x00-dx12".*;
    const cmdline = normalizeCmdline(&cmdline_buf);

    const matched = matchRuleText(rules_text, cmdline).?;
    try std.testing.expectEqual(Mode.reserve, matched.mode);
    try std.testing.expectEqual(@as(u64, 2147483648), matched.bytes);
    try std.testing.expectEqual(Policy.spill, matched.policy);

    const none = matchRuleText(rules_text, "/usr/bin/firefox");
    try std.testing.expectEqual(@as(?Rule, null), none);
}

test "effectiveHeapCap handles max, reserve, and floor clamping" {
    const eight_gb: u64 = 8 * 1024 * 1024 * 1024;
    const two_gb: u64 = 2 * 1024 * 1024 * 1024;
    const six_gb: u64 = 6 * 1024 * 1024 * 1024;

    try std.testing.expectEqual(
        six_gb,
        effectiveHeapCap(eight_gb, .{ .mode = .reserve, .bytes = two_gb, .policy = .spill }),
    );
    try std.testing.expectEqual(
        six_gb,
        effectiveHeapCap(eight_gb, .{ .mode = .max, .bytes = six_gb, .policy = .oom }),
    );
    try std.testing.expectEqual(
        eight_gb,
        effectiveHeapCap(eight_gb, .{ .mode = .max, .bytes = 12 * 1024 * 1024 * 1024, .policy = .oom }),
    );
    try std.testing.expectEqual(
        min_heap_bytes,
        effectiveHeapCap(eight_gb, .{ .mode = .reserve, .bytes = 16 * 1024 * 1024 * 1024, .policy = .oom }),
    );
}
