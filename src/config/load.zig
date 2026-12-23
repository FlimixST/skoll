const std = @import("std");
const kdl = @import("kdl");
const schema = @import("schema.zig");
const xdg = @import("xdg.zig");

const file_size_max = 256 * 1024;

pub fn load(io: std.Io, gpa: std.mem.Allocator, config: *schema.Config) void {
    config.* = .{};
    const path = configPath(config.allocator(gpa)) catch {
        std.log.info("config: built-in defaults", .{});
        return;
    };
    config.path = path;
    loadFile(io, gpa, config, path) catch |err| {
        if (err == error.FileNotFound) {
            std.log.info("config: {s} missing; using defaults", .{path});
        } else {
            std.log.warn("config: cannot read {s}: {t}; using defaults", .{ path, err });
        }
        config.deinit();
        config.* = .{};
        config.path = configPath(config.allocator(gpa)) catch null;
        return;
    };
    std.log.info("config: {s}", .{path});
}

fn configPath(arena: std.mem.Allocator) ![]u8 {
    const base = try xdg.configHome(arena);
    return xdg.appPath(arena, base, "skoll", "compositor.kdl");
}

fn loadFile(
    io: std.Io,
    gpa: std.mem.Allocator,
    config: *schema.Config,
    path: []const u8,
) !void {
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const source = try reader.interface.allocRemainingAlignedSentinel(
        gpa,
        .limited(file_size_max + 1),
        .of(u8),
        0,
    );
    defer gpa.free(source);
    try parseSource(gpa, source, config);
}

const Section = enum {
    none,
    vars,
    general,
    decorations,
    animations,
    input,
    cursor,
    keybinds,
    mousebinds,
    rule,
    output,
    exclusive_input,
    autostart,
    env,
    vram_limits,
};

const AnimGroup = enum { none, window, geometry, workspace };

const VarTable = struct {
    arena: std.heap.ArenaAllocator,
    map: std.StringHashMapUnmanaged(kdl.Parser.Value) = .empty,

    fn init(gpa: std.mem.Allocator) VarTable {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    fn deinit(self: *VarTable) void {
        self.arena.deinit();
    }

    fn put(self: *VarTable, key: []const u8, raw: kdl.Parser.Value) !void {
        if (key.len == 0) return;
        const resolved = self.resolve(raw);
        const a = self.arena.allocator();
        try self.map.put(a, try a.dupe(u8, key), .{
            .val = try a.dupe(u8, resolved.val),
            .val_tok = resolved.val_tok,
        });
    }

    fn resolve(self: *const VarTable, value: kdl.Parser.Value) kdl.Parser.Value {
        if (value.val_tok != .string) return value;
        const text = decodeString(value);
        if (text.len < 2 or text[0] != '$') return value;
        return self.map.get(text[1..]) orelse value;
    }

    fn string(self: *const VarTable, value: kdl.Parser.Value) []const u8 {
        return decodeString(self.resolve(value));
    }

    fn prop(self: *const VarTable, node: anytype, name: []const u8) ?kdl.Parser.Value {
        const value = node.props.get(name) orelse return null;
        return self.resolve(value);
    }

    fn boolProp(self: *const VarTable, node: anytype, name: []const u8) bool {
        const value = self.prop(node, name) orelse return false;
        return value.into(bool) orelse false;
    }
};

// Parse the whole KDL config in a single streaming pass.
pub fn parseSource(
    gpa: std.mem.Allocator,
    source: [:0]const u8,
    config: *schema.Config,
) !void {
    const start: usize = if (std.mem.startsWith(u8, source, "\u{FEFF}")) 3 else 0;
    var parser = kdl.Parser.init(source[start..]);
    var iterator = parser.nodeIterator();
    var vars = VarTable.init(gpa);
    defer vars.deinit();

    var section: Section = .none;
    var anim_group: AnimGroup = .none;
    var in_curve = false;
    var active_rule: ?schema.WindowRule = null;
    var active_output: ?usize = null;
    var active_exclusive_app: ?usize = null;
    var block_depth: usize = 0;

    while (true) {
        const event = iterator.next(gpa) catch |err| switch (err) {
            error.EndOfFile => break,
            else => return err,
        };
        switch (event) {
            .node => |node| {
                defer node.deinit(gpa);
                if (node.depth == 0) {
                    if (active_rule) |*rule| {
                        try addRule(gpa, config, rule);
                        active_rule = null;
                    }
                    anim_group = .none;
                    in_curve = false;
                    active_output = null;
                    active_exclusive_app = null;
                    section = try parseTopNode(
                        gpa,
                        config,
                        &vars,
                        node,
                        &active_rule,
                        &active_output,
                    );
                } else if (node.depth == 1) {
                    anim_group = .none;
                    in_curve = false;
                    active_exclusive_app = null;
                    try parseDepth1(
                        gpa,
                        config,
                        &vars,
                        section,
                        node,
                        &anim_group,
                        &active_rule,
                        active_output,
                        &active_exclusive_app,
                    );
                } else if (node.depth == 2) {
                    in_curve = false;
                    if (section == .animations and anim_group != .none) {
                        if (std.mem.eql(u8, node.name, "curve")) {
                            const kind = if (vars.prop(node, "type")) |v| decodeString(v) else "cubic";
                            in_curve = std.mem.eql(u8, kind, "cubic");
                        }
                    } else if (section == .exclusive_input) {
                        if (active_exclusive_app) |idx| {
                            try parseExclusiveAppChild(gpa, config, &vars, idx, node);
                        }
                    }
                } else if (node.depth == 3 and section == .animations and in_curve and anim_group != .none) {
                    applyCurveNode(&vars, node, anim_group, config);
                }
            },
            .child_block_begin => block_depth += 1,
            .child_block_end => {
                block_depth -|= 1;
                if (block_depth == 0) {
                    if (active_rule) |*rule| {
                        try addRule(gpa, config, rule);
                        active_rule = null;
                    }
                    section = .none;
                    anim_group = .none;
                    in_curve = false;
                    active_output = null;
                    active_exclusive_app = null;
                }
            },
        }
    }
    if (active_rule) |*rule| try addRule(gpa, config, rule);
}

const TopNode = enum {
    vars,
    general,
    decorations,
    animations,
    input,
    cursor,
    keybinds,
    mousebinds,
    @"exclusive-input",
    rule,
    output,
    autostart,
    env,
    @"vram-limits",
};

const top_nodes = std.StaticStringMap(TopNode).initEnum();

fn parseTopNode(
    gpa: std.mem.Allocator,
    config: *schema.Config,
    vars: *VarTable,
    node: anytype,
    active_rule: *?schema.WindowRule,
    active_output: *?usize,
) !Section {
    switch (top_nodes.get(node.name) orelse return .none) {
        .vars => {
            var props = node.props.iterator();
            while (props.next()) |entry| {
                const raw_key = entry.key_ptr.*;
                const decoded_key = if (raw_key.len != 0 and (raw_key[0] == '"' or raw_key[0] == '#'))
                    kdl.string_utils.makeRealString(gpa, raw_key) catch continue
                else
                    null;
                defer if (decoded_key) |k| gpa.free(k);
                try vars.put(decoded_key orelse raw_key, entry.value_ptr.*);
            }
            return .vars;
        },
        .general => {
            try applyPathProps(gpa, config, vars, node, &.{"general"});
            return .general;
        },
        .decorations => {
            try applyPathProps(gpa, config, vars, node, &.{"decorations"});
            return .decorations;
        },
        .animations => return .animations,
        .input => return .input,
        .cursor => {
            try applyPathProps(gpa, config, vars, node, &.{"cursor"});
            return .cursor;
        },
        .keybinds => return .keybinds,
        .mousebinds => return .mousebinds,
        .@"exclusive-input" => return .exclusive_input,
        .rule => {
            var rule: schema.WindowRule = .{};
            readRuleProps(vars, node, &rule);
            active_rule.* = rule;
            return .rule;
        },
        .output => {
            if (node.args.len > 0) {
                const name = vars.string(node.args[0]);
                if (name.len != 0) {
                    var output: schema.OutputCfg = .{
                        .name = try config.dupe(gpa, name),
                    };
                    try readOutputProps(gpa, config, vars, &output, node);
                    try config.outputs.append(config.allocator(gpa), output);
                    active_output.* = config.outputs.items.len - 1;
                }
            }
            return .output;
        },
        .autostart => {
            const arena = config.allocator(gpa);
            for (node.args) |arg| {
                const cmd = vars.string(arg);
                if (cmd.len == 0) continue;
                try config.exec_once.append(arena, try arena.dupe(u8, cmd));
            }
            return .autostart;
        },
        .env => {
            const arena = config.allocator(gpa);
            var props = node.props.iterator();
            while (props.next()) |entry| {
                const raw_key = entry.key_ptr.*;
                const decoded_key = if (raw_key.len != 0 and (raw_key[0] == '"' or raw_key[0] == '#'))
                    kdl.string_utils.makeRealString(gpa, raw_key) catch continue
                else
                    null;
                defer if (decoded_key) |k| gpa.free(k);
                const name = decoded_key orelse raw_key;
                if (name.len == 0) continue;
                try config.env.append(arena, .{
                    .name = try arena.dupeSentinel(u8, name, 0),
                    .value = try arena.dupeSentinel(u8, vars.string(entry.value_ptr.*), 0),
                });
            }
            return .env;
        },
        .@"vram-limits" => return .vram_limits,
    }
}

fn parseDepth1(
    gpa: std.mem.Allocator,
    config: *schema.Config,
    vars: *VarTable,
    section: Section,
    node: anytype,
    anim_group: *AnimGroup,
    active_rule: *?schema.WindowRule,
    active_output: ?usize,
    active_exclusive_app: *?usize,
) !void {
    switch (section) {
        .vars => {
            if (node.args.len > 0) try vars.put(node.name, node.args[0]);
        },
        .decorations => {
            if (std.mem.eql(u8, node.name, "border")) {
                try applyPathProps(gpa, config, vars, node, &.{ "decorations", "border" });
            } else if (std.mem.eql(u8, node.name, "shadow")) {
                try applyPathProps(gpa, config, vars, node, &.{ "decorations", "shadow" });
            }
        },
        .animations => {
            if (std.mem.eql(u8, node.name, "window-open-close")) {
                anim_group.* = .window;
                try applyPathProps(gpa, config, vars, node, &.{ "animations", "window-open-close" });
            } else if (std.mem.eql(u8, node.name, "window-geometry")) {
                anim_group.* = .geometry;
                try applyPathProps(gpa, config, vars, node, &.{ "animations", "window-geometry" });
            } else if (std.mem.eql(u8, node.name, "workspace-switch")) {
                anim_group.* = .workspace;
                try applyPathProps(gpa, config, vars, node, &.{ "animations", "workspace-switch" });
                applyWorkspaceSwitchProps(vars, node, &config.style);
            }
        },
        .input => {
            if (std.mem.eql(u8, node.name, "mouse")) {
                try applyPathProps(gpa, config, vars, node, &.{ "input", "mouse" });
            } else if (std.mem.eql(u8, node.name, "keyboard")) {
                try applyPathProps(gpa, config, vars, node, &.{ "input", "keyboard" });
            } else if (std.mem.eql(u8, node.name, "tablet")) {
                try applyPathProps(gpa, config, vars, node, &.{ "input", "tablet" });
            }
        },
        .keybinds => try addBind(gpa, config, vars, node),
        .mousebinds => try addMouseBind(gpa, config, vars, node),
        .rule => if (active_rule.*) |*rule| try readRuleChild(gpa, config, vars, node, rule),
        .output => if (active_output) |index| try readOutputChild(gpa, config, vars, index, node),
        .exclusive_input => {
            if (std.mem.eql(u8, node.name, "keep-binds")) {
                const arena = config.allocator(gpa);
                for (node.args) |arg| try appendPattern(arena, &config.keep_binds, vars.string(arg));
            } else if (std.mem.eql(u8, node.name, "app")) {
                active_exclusive_app.* = try addExclusiveApp(gpa, config, vars, node);
            }
        },
        .autostart => {
            const cmd = if (node.name.len >= 2 and node.name[0] == '$')
                if (vars.map.get(node.name[1..])) |v| decodeString(v) else node.name
            else
                node.name;
            if (cmd.len != 0) {
                const arena = config.allocator(gpa);
                try config.exec_once.append(arena, try arena.dupe(u8, cmd));
            }
        },
        .env => {
            if (node.name.len != 0 and node.args.len > 0) {
                const arena = config.allocator(gpa);
                try config.env.append(arena, .{
                    .name = try arena.dupeSentinel(u8, node.name, 0),
                    .value = try arena.dupeSentinel(u8, vars.string(node.args[0]), 0),
                });
            }
        },
        .vram_limits => {
            if (std.mem.eql(u8, node.name, "app")) {
                try addVramLimit(gpa, config, vars, node);
            }
        },
        .none, .general, .cursor => {},
    }
}

fn pathEql(comptime a: []const []const u8, comptime b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |lhs, rhs| {
        if (!std.mem.eql(u8, lhs, rhs)) return false;
    }
    return true;
}

fn applyPathProps(
    gpa: std.mem.Allocator,
    config: *schema.Config,
    vars: *const VarTable,
    node: anytype,
    comptime path: []const []const u8,
) !void {
    comptime var matched: usize = 0;
    inline for (schema.settings) |info| {
        if (comptime pathEql(info.key.path, path)) {
            matched += 1;
            if (vars.prop(node, info.key.property)) |raw| {
                if (kdlValueToSchema(raw)) |value| {
                    config.apply(gpa, info.setting, value) catch |err| switch (err) {
                        error.TypeMismatch => std.log.warn(
                            "config: invalid value for {s}",
                            .{info.key.property},
                        ),
                        else => return err,
                    };
                }
            }
        }
    }
    comptime std.debug.assert(matched > 0);
}

fn kdlValueToSchema(value: kdl.Parser.Value) ?schema.Value {
    return switch (value.val_tok) {
        .number => blk: {
            if (std.mem.findAny(u8, value.val, ".eE") == null) {
                if (std.fmt.parseInt(i32, value.val, 0)) |n| break :blk .{ .integer = n } else |_| {}
            }
            const f = std.fmt.parseFloat(f32, value.val) catch return null;
            break :blk .{ .float = f };
        },
        .keyword => blk: {
            if (std.mem.eql(u8, value.val, "#true")) break :blk .{ .boolean = true };
            if (std.mem.eql(u8, value.val, "#false")) break :blk .{ .boolean = false };
            return null;
        },
        .string, .raw => .{ .string = decodeString(value) },
        else => null,
    };
}

// zig-kdl's makeRealString leaves `""` wrapped in quotes.
fn decodeString(value: kdl.Parser.Value) []const u8 {
    if (value.val_tok == .string and std.mem.eql(u8, value.val, "\"\"")) return "";
    return value.val;
}

fn applyWorkspaceSwitchProps(vars: *const VarTable, node: anytype, style: *schema.Style) void {
    if (vars.prop(node, "style")) |raw| {
        const text = decodeString(raw);
        if (std.mem.eql(u8, text, "fade")) {
            style.workspace_style = .fade;
        } else if (std.mem.eql(u8, text, "slide")) {
            style.workspace_style = .slide;
        } else {
            std.log.warn("config: unknown workspace-switch style {s}", .{text});
        }
    }
    if (vars.prop(node, "direction")) |raw| {
        const text = decodeString(raw);
        if (std.mem.eql(u8, text, "horizontal")) {
            style.workspace_direction = .horizontal;
        } else if (std.mem.eql(u8, text, "vertical")) {
            style.workspace_direction = .vertical;
        } else {
            std.log.warn("config: unknown workspace-switch direction {s}", .{text});
        }
    }
}

fn applyCurveNode(vars: *const VarTable, node: anytype, group: AnimGroup, config: *schema.Config) void {
    const curve: *schema.Curve = switch (group) {
        .window => &config.style.window_curve,
        .geometry => &config.style.geometry_curve,
        .workspace => &config.style.workspace_curve,
        .none => return,
    };
    if (node.args.len < 2) return;
    const x = std.fmt.parseFloat(f64, vars.resolve(node.args[0]).val) catch return;
    const y = std.fmt.parseFloat(f64, vars.resolve(node.args[1]).val) catch return;
    if (std.mem.eql(u8, node.name, "p1")) {
        curve.x1 = std.math.clamp(x, 0, 1);
        curve.y1 = std.math.clamp(y, -10, 10);
    } else if (std.mem.eql(u8, node.name, "p2")) {
        curve.x2 = std.math.clamp(x, 0, 1);
        curve.y2 = std.math.clamp(y, -10, 10);
    }
}

fn addVramLimit(
    gpa: std.mem.Allocator,
    config: *schema.Config,
    vars: *const VarTable,
    node: anytype,
) !void {
    const match = if (vars.prop(node, "match")) |value|
        decodeString(value)
    else if (node.args.len > 0)
        vars.string(node.args[0])
    else
        "";
    if (match.len == 0) {
        std.log.warn("config: vram-limits app needs a match pattern", .{});
        return;
    }
    if (std.mem.findAny(u8, match, "\t\r\n") != null) {
        std.log.warn("config: vram-limits match cannot contain tabs or newlines", .{});
        return;
    }

    var mode: schema.VramLimitMode = .max;
    var size_text: []const u8 = "";
    if (vars.prop(node, "max")) |value| {
        mode = .max;
        size_text = decodeString(value);
    } else if (vars.prop(node, "reserve")) |value| {
        mode = .reserve;
        size_text = decodeString(value);
    } else {
        std.log.warn("config: vram-limits app {s} needs max or reserve", .{match});
        return;
    }

    const bytes = schema.parseByteSize(size_text) orelse {
        std.log.warn("config: vram-limits app {s} has invalid size {s}", .{ match, size_text });
        return;
    };

    var policy: schema.VramLimitPolicy = .oom;
    if (vars.prop(node, "policy")) |value| {
        const text = decodeString(value);
        if (std.mem.eql(u8, text, "oom")) {
            policy = .oom;
        } else if (std.mem.eql(u8, text, "spill")) {
            policy = .spill;
        } else {
            std.log.warn("config: vram-limits app {s} has unknown policy {s}", .{ match, text });
            return;
        }
    }

    const arena = config.allocator(gpa);
    try config.vram_limits.append(arena, .{
        .match = try arena.dupe(u8, match),
        .mode = mode,
        .bytes = bytes,
        .policy = policy,
    });
}

fn addExclusiveApp(gpa: std.mem.Allocator, config: *schema.Config, vars: *const VarTable, node: anytype) !?usize {
    const raw = if (vars.prop(node, "app")) |v|
        decodeString(v)
    else if (node.args.len > 0)
        vars.string(node.args[0])
    else
        "";
    if (raw.len == 0) {
        std.log.warn("config: exclusive-input app needs an app id", .{});
        return null;
    }
    const arena = config.allocator(gpa);
    const app: schema.ExclusiveApp = .{
        .app = try arena.dupe(u8, raw),
        .confine_cursor = vars.boolProp(node, "confine-cursor"),
    };
    try config.exclusive_apps.append(arena, app);
    return config.exclusive_apps.items.len - 1;
}

fn parseExclusiveAppChild(
    gpa: std.mem.Allocator,
    config: *schema.Config,
    vars: *const VarTable,
    index: usize,
    node: anytype,
) !void {
    const arena = config.allocator(gpa);
    const app = &config.exclusive_apps.items[index];
    if (std.mem.eql(u8, node.name, "extra-keep-binds")) {
        for (node.args) |arg| try appendPattern(arena, &app.extra_keep_binds, vars.string(arg));
    } else if (std.mem.eql(u8, node.name, "only-keep-binds")) {
        for (node.args) |arg| try appendPattern(arena, &app.only_keep_binds, vars.string(arg));
    }
}

fn appendPattern(
    arena: std.mem.Allocator,
    list: *std.ArrayList(schema.BindPattern),
    raw: []const u8,
) !void {
    const pattern = schema.parsePattern(raw) catch return;
    try list.append(arena, .{ .modifiers = pattern.modifiers, .keysym = pattern.keysym });
}

fn readOutputProps(
    gpa: std.mem.Allocator,
    config: *schema.Config,
    vars: *const VarTable,
    output: *schema.OutputCfg,
    node: anytype,
) !void {
    if (vars.prop(node, "mode")) |v| try setOutputString(gpa, config, &output.mode, decodeString(v));
    if (vars.prop(node, "position")) |v| try setOutputString(gpa, config, &output.position, decodeString(v));
    if (vars.prop(node, "scale")) |v| setOutputScale(output, decodeString(v));
    if (vars.prop(node, "transform")) |v| {
        if (v.into(i32)) |number| output.transform = std.math.clamp(number, 0, 7);
    }
    if (vars.prop(node, "disable")) |v| {
        if (v.into(bool)) |off| if (off) {
            output.mode = "disable";
        };
    }
    if (vars.prop(node, "workspaces")) |v| {
        if (v.into(i32)) |number| {
            if (number >= 1 and number <= schema.workspaces_max) {
                config.ws_home[@intCast(number - 1)] = output.name;
            }
        }
    }
}

fn readOutputChild(
    gpa: std.mem.Allocator,
    config: *schema.Config,
    vars: *const VarTable,
    index: usize,
    node: anytype,
) !void {
    const output = &config.outputs.items[index];
    if (std.mem.eql(u8, node.name, "workspaces")) {
        for (node.args) |arg| {
            const number = vars.resolve(arg).into(i32) orelse continue;
            if (number < 1 or number > schema.workspaces_max) continue;
            config.ws_home[@intCast(number - 1)] = output.name;
        }
        return;
    }
    if (node.args.len == 0) return;
    const resolved = vars.resolve(node.args[0]);
    const value = decodeString(resolved);
    if (std.mem.eql(u8, node.name, "mode")) {
        try setOutputString(gpa, config, &output.mode, value);
    } else if (std.mem.eql(u8, node.name, "position")) {
        try setOutputString(gpa, config, &output.position, value);
    } else if (std.mem.eql(u8, node.name, "scale")) {
        setOutputScale(output, value);
    } else if (std.mem.eql(u8, node.name, "transform")) {
        const number = std.fmt.parseInt(i32, value, 10) catch return;
        output.transform = std.math.clamp(number, 0, 7);
    }
}

fn setOutputString(
    gpa: std.mem.Allocator,
    config: *schema.Config,
    field: *[]const u8,
    value: []const u8,
) !void {
    if (value.len != 0) field.* = try config.dupe(gpa, value);
}

fn setOutputScale(output: *schema.OutputCfg, value: []const u8) void {
    if (std.mem.eql(u8, value, "auto")) {
        output.scale = -1;
        return;
    }
    const number = std.fmt.parseFloat(f32, value) catch return;
    if (!std.math.isFinite(number)) return;
    output.scale = std.math.clamp(number, 0.25, 10);
}

fn readRuleProps(vars: *const VarTable, node: anytype, rule: *schema.WindowRule) void {
    rule.floating = vars.boolProp(node, "floating");
    rule.centered = vars.boolProp(node, "centered");
    rule.skip_focus = vars.boolProp(node, "skip-focus");
    rule.pinned = vars.boolProp(node, "pinned") or vars.boolProp(node, "pin");
    if (vars.prop(node, "size")) |value| parseSize(decodeString(value), rule);
}

fn readRuleChild(
    gpa: std.mem.Allocator,
    config: *schema.Config,
    vars: *const VarTable,
    node: anytype,
    rule: *schema.WindowRule,
) !void {
    const arena = config.allocator(gpa);
    if (std.mem.eql(u8, node.name, "match-app-id")) {
        rule.app_id = try joinPatterns(arena, vars, node.args);
    } else if (std.mem.eql(u8, node.name, "match-title")) {
        rule.title = try joinPatterns(arena, vars, node.args);
    } else if (std.mem.eql(u8, node.name, "match-tag")) {
        rule.tag = try joinPatterns(arena, vars, node.args);
    } else if (std.mem.eql(u8, node.name, "location")) {
        const x = if (vars.prop(node, "x")) |value| parseCoord(value) else null;
        const y = if (vars.prop(node, "y")) |value| parseCoord(value) else null;
        if (x != null and y != null) {
            rule.x = x.?;
            rule.y = y.?;
        }
    } else if (std.mem.eql(u8, node.name, "size")) {
        if (node.args.len > 0) parseSize(vars.string(node.args[0]), rule);
    }
}

fn joinPatterns(arena: std.mem.Allocator, vars: *const VarTable, args: []const kdl.Parser.Value) ![:0]const u8 {
    if (args.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    const wrapped = args.len > 1;
    for (args) |arg| {
        const text = vars.string(arg);
        if (text.len == 0) continue;
        if (!first) try out.append(arena, '|');
        first = false;
        if (wrapped) try out.append(arena, '(');
        try out.appendSlice(arena, text);
        if (wrapped) try out.append(arena, ')');
    }
    if (out.items.len == 0) return "";
    return out.toOwnedSliceSentinel(arena, 0);
}

fn parseSize(text: []const u8, rule: *schema.WindowRule) void {
    const pair = schema.parsePair(text, 'x') orelse return;
    if (pair[0] < 1 or pair[1] < 1) return;
    rule.width = pair[0];
    rule.height = pair[1];
}

fn parseCoord(value: kdl.Parser.Value) ?i32 {
    const number = value.into(i32) orelse return null;
    if (number < 0) return null;
    return @min(number, 100000);
}

fn addRule(gpa: std.mem.Allocator, config: *schema.Config, rule: *const schema.WindowRule) !void {
    if (rule.app_id.len == 0 and rule.title.len == 0 and rule.tag.len == 0) {
        std.log.warn("config: ignoring rule with no match field", .{});
        return;
    }
    try config.rules.append(config.allocator(gpa), rule.*);
}

fn addBind(gpa: std.mem.Allocator, config: *schema.Config, vars: *const VarTable, node: anytype) !void {
    const pattern = schema.parsePattern(node.name) catch |err| {
        std.log.warn("config: ignoring keybind {s}: {t}", .{ node.name, err });
        return;
    };
    var action_name: []const u8 = undefined;
    var payload: ?[]const u8 = null;
    if (vars.prop(node, "action")) |value| {
        action_name = decodeString(value);
        if (node.args.len > 0) payload = vars.string(node.args[0]);
    } else {
        if (node.args.len == 0) {
            std.log.warn("config: keybind {s} needs an action", .{node.name});
            return;
        }
        action_name = vars.string(node.args[0]);
        if (node.args.len > 1) payload = vars.string(node.args[1]);
    }
    const action = schema.actionFromName(action_name) orelse {
        std.log.warn("config: ignoring keybind {s}: unknown action {s}", .{ node.name, action_name });
        return;
    };
    const arena = config.allocator(gpa);
    const bind: schema.Bind = .{
        .modifiers = pattern.modifiers,
        .keysym = pattern.keysym,
        .action = action,
        .arg = if (payload) |text| try arena.dupe(u8, text) else "",
        .repeat = vars.boolProp(node, "repeat"),
        .tap = vars.boolProp(node, "tap"),
    };
    try config.binds.append(arena, bind);
}

fn addMouseBind(gpa: std.mem.Allocator, config: *schema.Config, vars: *const VarTable, node: anytype) !void {
    const pattern = schema.parseMousePattern(node.name) catch |err| {
        std.log.warn("config: ignoring mouse bind {s}: {t}", .{ node.name, err });
        return;
    };
    const action_name = if (vars.prop(node, "action")) |value|
        decodeString(value)
    else if (node.args.len > 0)
        vars.string(node.args[0])
    else {
        std.log.warn("config: mouse bind {s} needs an action", .{node.name});
        return;
    };
    const action = schema.mouseActionFromName(action_name) orelse {
        std.log.warn("config: ignoring mouse bind {s}: unknown action {s}", .{ node.name, action_name });
        return;
    };
    try config.mouse_binds.append(config.allocator(gpa), .{
        .modifiers = pattern.modifiers,
        .trigger = pattern.trigger,
        .action = action,
    });
}

test "rules parse match fields, actions and location over both property forms" {
    std.testing.log_level = .err;
    const source =
        "rule floating=#true centered=#true skip-focus=#true size=\"800x600\" {\n" ++
        "    match-app-id \"^firefox$\"\n" ++
        "    match-title \"Mozilla\" \"Firefox\"\n" ++
        "    match-tag \"main\"\n" ++
        "    location x=100 y=200\n" ++
        "}\n" ++
        "rule {\n    match-app-id \"foot\"\n    size \"320x240\"\n}\n";
    var config: schema.Config = .{};
    defer config.deinit();
    try parseSource(std.testing.allocator, source, &config);
    try std.testing.expectEqual(@as(usize, 2), config.rules.items.len);
    try std.testing.expectEqualStrings("^firefox$", config.rules.items[0].app_id);
    try std.testing.expectEqualStrings("(Mozilla)|(Firefox)", config.rules.items[0].title);
    try std.testing.expectEqualStrings("main", config.rules.items[0].tag);
    try std.testing.expect(config.rules.items[0].floating);
    try std.testing.expect(config.rules.items[0].centered);
    try std.testing.expect(config.rules.items[0].skip_focus);
    try std.testing.expectEqual(@as(i32, 800), config.rules.items[0].width);
    try std.testing.expectEqual(@as(i32, 600), config.rules.items[0].height);
    try std.testing.expectEqual(@as(i32, 100), config.rules.items[0].x);
    try std.testing.expectEqual(@as(i32, 200), config.rules.items[0].y);
    try std.testing.expectEqualStrings("foot", config.rules.items[1].app_id);
    try std.testing.expectEqual(@as(i32, 320), config.rules.items[1].width);
}

test "keybinds skip bad entries and preserve flags" {
    std.testing.log_level = .err;
    const source =
        "keybinds {\n" ++
        "    \"Super-q\" \"close-focused-window\"\n" ++
        "    \"Super-1\" action=\"focus-workspace\" 1\n" ++
        "    \"Super-Return\" action=\"run-command\" \"foot\" repeat=#true\n" ++
        "    \"Super-Bogus\" \"quit\"\n" ++
        "    \"XF86Launch7\" action=\"run-command\" \"echo\" tap=#true\n" ++
        "}\n";
    var config: schema.Config = .{};
    defer config.deinit();
    try parseSource(std.testing.allocator, source, &config);
    try std.testing.expectEqual(@as(usize, 4), config.binds.items.len);
    try std.testing.expectEqual(schema.Action.close_focused_window, config.binds.items[0].action);
    try std.testing.expectEqual(schema.Action.focus_workspace, config.binds.items[1].action);
    try std.testing.expectEqualStrings("1", config.binds.items[1].arg);
    try std.testing.expect(config.binds.items[2].repeat);
    try std.testing.expect(config.binds.items[3].tap);
}

test "mousebinds parse buttons and wheel patterns" {
    std.testing.log_level = .err;
    const source =
        "mousebinds {\n" ++
        "    \"Super-Left\" \"swap-tile\"\n" ++
        "    \"Super-Right\" \"resize-tile\"\n" ++
        "    \"Super-WheelUp\" \"focus-next-workspace\"\n" ++
        "    \"Left\" \"bogus\"\n" ++
        "}\n";
    var config: schema.Config = .{};
    defer config.deinit();
    try parseSource(std.testing.allocator, source, &config);
    try std.testing.expectEqual(@as(usize, 3), config.mouse_binds.items.len);
    try std.testing.expectEqual(
        schema.MouseAction.resize_tile,
        config.mouseAction(.{ .logo = true }, .{ .button = schema.mouse_button.right }).?,
    );
    try std.testing.expectEqual(
        schema.MouseAction.focus_next_workspace,
        config.mouseAction(.{ .logo = true }, .{ .wheel = .up }).?,
    );
}

test "single pass reads general, decorations, animations, curves, exclusive, env, autostart and outputs" {
    std.testing.log_level = .err;
    const source =
        "general gaps=4 workspaces=6 scale=1.5\n" ++
        "cursor name=\"\" size=32\n" ++
        "decorations tearing=#true {\n" ++
        "    border width=0 radius=24 active-color=\"#112233\"\n" ++
        "    shadow enabled=#false\n" ++
        "}\n" ++
        "animations {\n" ++
        "    window-open-close duration-ms=0 close-duration-ms=0 open-scale=0.5 {\n" ++
        "        curve type=\"cubic\" {\n" ++
        "            p1 0.2 0.3\n" ++
        "            p2 0.4 0.5\n" ++
        "        }\n" ++
        "    }\n" ++
        "    window-geometry duration-ms=0\n" ++
        "    workspace-switch duration-ms=800\n" ++
        "}\n" ++
        "input {\n" ++
        "    tablet output=\"eDP-1\" transform=3\n" ++
        "}\n" ++
        "exclusive-input {\n" ++
        "    keep-binds \"Super-1\" \"Super-2\"\n" ++
        "    app \"game\" confine-cursor=#true {\n" ++
        "        only-keep-binds \"Alt_L\"\n" ++
        "    }\n" ++
        "}\n" ++
        "autostart \"foot\" \"waybar\"\n" ++
        "env QT_QPA_PLATFORMTHEME=\"qt6ct\" MOZ_ENABLE_WAYLAND=\"1\"\n" ++
        "output \"eDP-1\" {\n" ++
        "    mode \"2560x1440@165\"\n" ++
        "    position \"0x0\"\n" ++
        "    scale 1.25\n" ++
        "    transform 1\n" ++
        "    workspaces 1 2\n" ++
        "}\n" ++
        "output \"DP-1\" disable=#true workspaces=3\n";
    var config: schema.Config = .{};
    defer config.deinit();
    try parseSource(std.testing.allocator, source, &config);

    try std.testing.expectEqual(@as(i32, 4), config.gaps);
    try std.testing.expectEqual(@as(u8, 6), config.workspaces);
    try std.testing.expectEqualStrings("", config.cursor_theme);
    try std.testing.expectEqual(@as(i32, 32), config.cursor_size);
    try std.testing.expect(config.tearing);
    try std.testing.expectEqual(@as(i32, 0), config.style.border_width);
    try std.testing.expectEqual(@as(i32, 24), config.style.rounding);
    try std.testing.expectEqual(@as(u32, 0x112233ff), config.style.border_active);
    try std.testing.expect(!config.style.shadow);
    try std.testing.expectEqual(@as(i32, 0), config.style.animation_ms);
    try std.testing.expectEqual(@as(i32, 800), config.style.workspace_animation_ms);
    try std.testing.expectEqualStrings("eDP-1", config.tablet_output);
    try std.testing.expectEqual(@as(i32, 3), config.tablet_transform);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), config.style.window_curve.x1, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), config.style.window_curve.y2, 0.0001);

    try std.testing.expectEqual(@as(usize, 2), config.keep_binds.items.len);
    try std.testing.expectEqual(@as(usize, 1), config.exclusive_apps.items.len);
    try std.testing.expect(config.exclusive_apps.items[0].confine_cursor);
    try std.testing.expectEqual(@as(usize, 1), config.exclusive_apps.items[0].only_keep_binds.items.len);

    try std.testing.expectEqual(@as(usize, 2), config.exec_once.items.len);
    try std.testing.expectEqual(@as(usize, 2), config.env.items.len);
    try std.testing.expectEqual(@as(usize, 2), config.outputs.items.len);
    try std.testing.expectEqualStrings("eDP-1", config.ws_home[0]);
    try std.testing.expectEqualStrings("eDP-1", config.ws_home[1]);
    try std.testing.expectEqualStrings("DP-1", config.ws_home[2]);
    try std.testing.expectEqualStrings("disable", config.outputs.items[1].mode);
}

test "vars substitute typed values across blocks and leave unknown references intact" {
    std.testing.log_level = .err;
    const source =
        "vars osu_transform=2 accent=\"#aabbcc\"\n" ++
        "vars {\n" ++
        "    main_mon \"DP-1\"\n" ++
        "    copied_transform $osu_transform\n" ++
        "    no_shadow #false\n" ++
        "}\n" ++
        "decorations {\n" ++
        "    border active-color=$accent\n" ++
        "    shadow enabled=$no_shadow\n" ++
        "}\n" ++
        "input {\n" ++
        "    tablet output=$main_mon transform=$copied_transform\n" ++
        "}\n" ++
        "output $main_mon {\n" ++
        "    transform $osu_transform\n" ++
        "}\n" ++
        "autostart \"$unknown_var\"\n";
    var config: schema.Config = .{};
    defer config.deinit();
    try parseSource(std.testing.allocator, source, &config);

    try std.testing.expectEqual(@as(u32, 0xaabbccff), config.style.border_active);
    try std.testing.expect(!config.style.shadow);
    try std.testing.expectEqualStrings("DP-1", config.tablet_output);
    try std.testing.expectEqual(@as(i32, 2), config.tablet_transform);
    try std.testing.expectEqual(@as(usize, 1), config.outputs.items.len);
    try std.testing.expectEqualStrings("DP-1", config.outputs.items[0].name);
    try std.testing.expectEqual(@as(i32, 2), config.outputs.items[0].transform);
    try std.testing.expectEqualStrings("$unknown_var", config.exec_once.items[0]);
}

test "workspace-switch parses style and slide direction" {
    std.testing.log_level = .err;
    const source =
        "animations {\n" ++
        "    workspace-switch duration-ms=400 style=\"slide\" direction=\"vertical\"\n" ++
        "}\n";
    var config: schema.Config = .{};
    defer config.deinit();
    try parseSource(std.testing.allocator, source, &config);

    try std.testing.expectEqual(@as(i32, 400), config.style.workspace_animation_ms);
    try std.testing.expectEqual(schema.WorkspaceStyle.slide, config.style.workspace_style);
    try std.testing.expectEqual(schema.SlideDirection.vertical, config.style.workspace_direction);
}

test "autostart and env accept block syntax" {
    std.testing.log_level = .err;
    const source =
        "vars bar=\"waybar\"\n" ++
        "autostart {\n" ++
        "    $bar\n" ++
        "    \"mako\"\n" ++
        "}\n" ++
        "env {\n" ++
        "    QT_QPA_PLATFORMTHEME \"qt6ct\"\n" ++
        "    XDG_CURRENT_DESKTOP \"skoll\"\n" ++
        "}\n";
    var config: schema.Config = .{};
    defer config.deinit();
    try parseSource(std.testing.allocator, source, &config);

    try std.testing.expectEqual(@as(usize, 2), config.exec_once.items.len);
    try std.testing.expectEqualStrings("waybar", config.exec_once.items[0]);
    try std.testing.expectEqualStrings("mako", config.exec_once.items[1]);
    try std.testing.expectEqual(@as(usize, 2), config.env.items.len);
    try std.testing.expectEqualStrings("QT_QPA_PLATFORMTHEME", config.env.items[0].name);
    try std.testing.expectEqualStrings("qt6ct", config.env.items[0].value);
    try std.testing.expectEqualStrings("XDG_CURRENT_DESKTOP", config.env.items[1].name);
    try std.testing.expectEqualStrings("skoll", config.env.items[1].value);
}

test "vram-limits parses max, reserve, policy and skips invalid entries" {
    std.testing.log_level = .err;
    const source =
        "vram-limits {\n" ++
        "    app \"Palworld\" reserve=\"2G\" policy=\"spill\"\n" ++
        "    app \"Cyberpunk\" max=\"6.5GiB\"\n" ++
        "    app \"BadSize\" max=\"0G\"\n" ++
        "    app \"BadPolicy\" max=\"4G\" policy=\"crash\"\n" ++
        "}\n";
    var config: schema.Config = .{};
    defer config.deinit();
    try parseSource(std.testing.allocator, source, &config);

    try std.testing.expectEqual(@as(usize, 2), config.vram_limits.items.len);
    try std.testing.expectEqualStrings("Palworld", config.vram_limits.items[0].match);
    try std.testing.expectEqual(schema.VramLimitMode.reserve, config.vram_limits.items[0].mode);
    try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024 * 1024), config.vram_limits.items[0].bytes);
    try std.testing.expectEqual(schema.VramLimitPolicy.spill, config.vram_limits.items[0].policy);

    try std.testing.expectEqualStrings("Cyberpunk", config.vram_limits.items[1].match);
    try std.testing.expectEqual(schema.VramLimitMode.max, config.vram_limits.items[1].mode);
    try std.testing.expectEqual(@as(u64, 6656 * 1024 * 1024), config.vram_limits.items[1].bytes);
    try std.testing.expectEqual(schema.VramLimitPolicy.oom, config.vram_limits.items[1].policy);
}
