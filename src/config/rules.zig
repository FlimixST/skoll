const std = @import("std");
const c = @import("regex");
const schema = @import("schema.zig");

pub const Set = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct {
        app_id: Pattern = .any,
        title: Pattern = .any,
        tag: Pattern = .any,
    };

    pub const Pattern = union(enum) {
        any,
        none,
        regex: *c.skoll_regex_t,
    };

    pub fn compile(set: *Set, gpa: std.mem.Allocator, config: *const schema.Config) void {
        set.deinit(gpa);
        set.entries.ensureTotalCapacity(gpa, config.rules.items.len) catch return;
        for (config.rules.items) |rule| {
            set.entries.appendAssumeCapacity(.{
                .app_id = compilePattern(gpa, rule.app_id),
                .title = compilePattern(gpa, rule.title),
                .tag = compilePattern(gpa, rule.tag),
            });
        }
    }

    pub fn deinit(set: *Set, gpa: std.mem.Allocator) void {
        for (set.entries.items) |entry| {
            freePattern(gpa, entry.app_id);
            freePattern(gpa, entry.title);
            freePattern(gpa, entry.tag);
        }
        set.entries.deinit(gpa);
        set.entries = .empty;
    }
};

fn compilePattern(gpa: std.mem.Allocator, source: [:0]const u8) Set.Pattern {
    if (source.len == 0) return .any;
    const compiled = gpa.create(c.skoll_regex_t) catch return .none;
    const regex: *c.regex_t = @ptrCast(compiled);
    if (c.regcomp(regex, source.ptr, c.REG_EXTENDED | c.REG_NOSUB) != 0) {
        gpa.destroy(compiled);
        return .none;
    }
    return .{ .regex = compiled };
}

fn freePattern(gpa: std.mem.Allocator, pattern: Set.Pattern) void {
    switch (pattern) {
        .regex => |compiled| {
            c.regfree(@ptrCast(compiled));
            gpa.destroy(compiled);
        },
        .any, .none => {},
    }
}

fn matches(pattern: Set.Pattern, value: [*:0]const u8) bool {
    return switch (pattern) {
        .any => true,
        .none => false,
        .regex => |compiled| c.regexec(@ptrCast(compiled), value, 0, null, 0) == 0,
    };
}

pub fn matchRules(
    set: *const Set,
    config: *const schema.Config,
    app_id: ?[*:0]const u8,
    title: ?[*:0]const u8,
    tag: ?[*:0]const u8,
) schema.RuleResult {
    var out: schema.RuleResult = .{};
    const count = @min(set.entries.items.len, config.rules.items.len);
    for (config.rules.items[0..count], set.entries.items[0..count]) |rule, entry| {
        if (!matches(entry.app_id, app_id orelse "")) continue;
        if (!matches(entry.title, title orelse "")) continue;
        if (!matches(entry.tag, tag orelse "")) continue;
        out.floating = out.floating or rule.floating;
        out.centered = out.centered or rule.centered;
        out.skip_focus = out.skip_focus or rule.skip_focus;
        out.pinned = out.pinned or rule.pinned;
        if (rule.width > 0) {
            out.width = rule.width;
            out.height = rule.height;
        }
        if (rule.x >= 0) {
            out.x = rule.x;
            out.y = rule.y;
        }
    }
    return out;
}

test "patterns match on app id, title and tag and OR multiple branches" {
    const gpa = std.testing.allocator;
    var config: schema.Config = .{};
    defer config.deinit();
    const arena = config.allocator(gpa);
    try config.rules.append(arena, .{ .app_id = "firefox", .floating = true });
    try config.rules.append(arena, .{ .title = "(term|kitty)", .centered = true });

    var set: Set = .{};
    set.compile(gpa, &config);
    defer set.deinit(gpa);

    const firefox = matchRules(&set, &config, "firefox", "Mozilla", null);
    try std.testing.expect(firefox.floating);
    try std.testing.expect(!firefox.centered);

    const kitty = matchRules(&set, &config, "org.kitty", "kitty - zsh", null);
    try std.testing.expect(kitty.centered);
    try std.testing.expect(!kitty.floating);

    const other = matchRules(&set, &config, "foot", "shell", null);
    try std.testing.expect(!other.floating);
    try std.testing.expect(!other.centered);
}

test "an invalid regex matches nothing and an empty one matches anything" {
    const gpa = std.testing.allocator;
    var config: schema.Config = .{};
    defer config.deinit();
    try config.rules.append(config.allocator(gpa), .{ .app_id = "(unclosed", .floating = true });

    var set: Set = .{};
    set.compile(gpa, &config);
    defer set.deinit(gpa);

    try std.testing.expectEqual(Set.Pattern.none, set.entries.items[0].app_id);
    const result = matchRules(&set, &config, "anything", null, null);
    try std.testing.expect(!result.floating);
}

test "rule precedence: booleans stack and the last size and position win" {
    const gpa = std.testing.allocator;
    var config: schema.Config = .{};
    defer config.deinit();
    const arena = config.allocator(gpa);
    try config.rules.append(arena, .{
        .app_id = "firefox",
        .floating = true,
        .width = 800,
        .height = 600,
        .x = 10,
        .y = 20,
    });
    try config.rules.append(arena, .{
        .app_id = "firefox",
        .centered = true,
        .skip_focus = true,
        .width = 1024,
        .height = 768,
    });

    var set: Set = .{};
    set.compile(gpa, &config);
    defer set.deinit(gpa);

    const result = matchRules(&set, &config, "firefox", null, null);
    try std.testing.expect(result.floating);
    try std.testing.expect(result.centered);
    try std.testing.expect(result.skip_focus);
    try std.testing.expectEqual(@as(i32, 1024), result.width);
    try std.testing.expectEqual(@as(i32, 768), result.height);
    try std.testing.expectEqual(@as(i32, 10), result.x);
    try std.testing.expectEqual(@as(i32, 20), result.y);
}
