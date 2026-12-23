const std = @import("std");
const xkb = @import("xkbcommon");

pub const workspaces_max = 10;
pub const string_max = 256;

pub const mouse_button = struct {
    pub const left: u32 = 0x110;
    pub const right: u32 = 0x111;
    pub const middle: u32 = 0x112;
    pub const side: u32 = 0x113;
    pub const extra: u32 = 0x114;
    pub const forward: u32 = 0x115;
    pub const back: u32 = 0x116;
};

// Bit values match wlr_keyboard_get_modifiers / WLR_MODIFIER_*.
pub const Modifiers = packed struct(u32) {
    shift: bool = false,
    caps: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    mod2: bool = false,
    mod3: bool = false,
    logo: bool = false,
    mod5: bool = false,
    _: u24 = 0,

    pub fn merge(a: Modifiers, b: Modifiers) Modifiers {
        return @fromBackingInt(@backingInt(a) | @backingInt(b));
    }

    pub fn relevant(self: Modifiers) Modifiers {
        return .{
            .shift = self.shift,
            .ctrl = self.ctrl,
            .alt = self.alt,
            .logo = self.logo,
        };
    }

    pub fn eql(a: Modifiers, b: Modifiers) bool {
        return @backingInt(a) == @backingInt(b);
    }

    pub fn empty(self: Modifiers) bool {
        return @backingInt(self) == 0;
    }
};

pub const Action = enum {
    close_focused_window,
    quit,
    reload_config,
    focus_next_window,
    focus_workspace,
    send_to_workspace,
    fullscreen_focused_window,
    float_focused_window,
    pin,
    run_command,
};

pub const Bind = struct {
    modifiers: Modifiers = .{},
    keysym: xkb.Keysym = .NoSymbol,
    action: Action = .quit,
    arg: []const u8 = "",
    repeat: bool = false,
    tap: bool = false,

    pub fn matches(bind: *const Bind, modifiers: Modifiers, keysym: xkb.Keysym) bool {
        return bind.modifiers.eql(modifiers) and bind.keysym == keysym;
    }
};

pub const MouseAction = enum {
    swap_tile,
    resize_tile,
    focus_next_window,
    focus_previous_window,
    focus_next_workspace,
    focus_previous_workspace,
};

pub const Wheel = enum { up, down, left, right };

pub const MouseTrigger = union(enum) {
    button: u32,
    wheel: Wheel,
};

pub const MouseBind = struct {
    modifiers: Modifiers = .{},
    trigger: MouseTrigger = .{ .button = 0 },
    action: MouseAction = .swap_tile,
};

pub const MousePattern = struct {
    modifiers: Modifiers,
    trigger: MouseTrigger,
};

pub const BindPattern = struct {
    modifiers: Modifiers,
    keysym: xkb.Keysym,
};

pub const Curve = struct {
    x1: f64 = 0.05,
    y1: f64 = 0.7,
    x2: f64 = 0.1,
    y2: f64 = 1.0,
};

pub const WorkspaceStyle = enum { fade, slide };
pub const SlideDirection = enum { horizontal, vertical };

pub const Style = struct {
    border_width: i32 = 2,
    border_active: u32 = 0x16b8f3cc,
    border_inactive: u32 = 0x44444488,
    shadow: bool = true,
    shadow_color: u32 = 0x00000055,
    shadow_blur: i32 = 28,
    rounding: i32 = 10,
    animation_ms: i32 = 300,
    close_animation_ms: i32 = 200,
    geometry_animation_ms: i32 = 300,
    workspace_animation_ms: i32 = 250,
    workspace_style: WorkspaceStyle = .fade,
    workspace_direction: SlideDirection = .horizontal,
    open_scale: f32 = 0.8,
    close_scale: f32 = 0.9,
    window_curve: Curve = .{},
    geometry_curve: Curve = .{},
    workspace_curve: Curve = .{},
};

pub const ExclusiveApp = struct {
    app: []const u8 = "",
    confine_cursor: bool = false,
    extra_keep_binds: std.ArrayList(BindPattern) = .empty,
    only_keep_binds: std.ArrayList(BindPattern) = .empty,
};

pub const EnvVar = struct {
    name: [:0]const u8 = "",
    value: [:0]const u8 = "",
};

pub const VramLimitMode = enum { max, reserve };
pub const VramLimitPolicy = enum { oom, spill };

pub const VramLimit = struct {
    match: []const u8 = "",
    mode: VramLimitMode = .max,
    bytes: u64 = 0,
    policy: VramLimitPolicy = .oom,
};

pub const WindowRule = struct {
    app_id: [:0]const u8 = "",
    title: [:0]const u8 = "",
    tag: [:0]const u8 = "",
    floating: bool = false,
    centered: bool = false,
    skip_focus: bool = false,
    pinned: bool = false,
    width: i32 = 0,
    height: i32 = 0,
    x: i32 = -1,
    y: i32 = -1,
};

pub const OutputCfg = struct {
    name: []const u8 = "",
    mode: []const u8 = "preferred",
    position: []const u8 = "auto",
    scale: f32 = 0,
    transform: i32 = -1,
};

pub const RuleResult = struct {
    floating: bool = false,
    centered: bool = false,
    skip_focus: bool = false,
    pinned: bool = false,
    width: i32 = 0,
    height: i32 = 0,
    x: i32 = -1,
    y: i32 = -1,
};

pub const FixedString = struct {
    bytes: [string_max]u8 = @splat(0),
    len: usize = 0,

    pub fn set(string: *FixedString, value: []const u8) !void {
        if (value.len >= string.bytes.len) return error.StringTooLong;
        @memcpy(string.bytes[0..value.len], value);
        string.len = value.len;
        @memset(string.bytes[value.len..], 0);
    }

    pub fn slice(string: *const FixedString) []const u8 {
        return string.bytes[0..string.len];
    }
};

pub fn parseByteSize(raw: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return null;

    var split: usize = 0;
    while (split < trimmed.len) : (split += 1) {
        const ch = trimmed[split];
        if (!std.ascii.isDigit(ch) and ch != '.') break;
    }
    if (split == 0) return null;

    const number_text = trimmed[0..split];
    const unit_text = std.mem.trim(u8, trimmed[split..], " \t");
    const multiplier: u64 = if (unit_text.len == 0 or std.ascii.eqlIgnoreCase(unit_text, "b"))
        1
    else if (std.ascii.eqlIgnoreCase(unit_text, "k") or
        std.ascii.eqlIgnoreCase(unit_text, "kb") or
        std.ascii.eqlIgnoreCase(unit_text, "kib"))
        1024
    else if (std.ascii.eqlIgnoreCase(unit_text, "m") or
        std.ascii.eqlIgnoreCase(unit_text, "mb") or
        std.ascii.eqlIgnoreCase(unit_text, "mib"))
        1024 * 1024
    else if (std.ascii.eqlIgnoreCase(unit_text, "g") or
        std.ascii.eqlIgnoreCase(unit_text, "gb") or
        std.ascii.eqlIgnoreCase(unit_text, "gib"))
        1024 * 1024 * 1024
    else
        return null;

    if (std.mem.findScalar(u8, number_text, '.') == null) {
        const whole = std.fmt.parseInt(u64, number_text, 10) catch return null;
        if (whole == 0) return null;
        return std.math.mul(u64, whole, multiplier) catch return null;
    }

    const parsed = std.fmt.parseFloat(f64, number_text) catch return null;
    if (!std.math.isFinite(parsed) or parsed <= 0) return null;
    const scaled = parsed * @as(f64, @floatFromInt(multiplier));
    const max_bytes: f64 = @floatFromInt(std.math.maxInt(u64) / 2);
    if (!std.math.isFinite(scaled) or scaled < 1 or scaled > max_bytes) return null;
    return @intFromFloat(scaled);
}

pub fn parsePair(text: []const u8, delimiter: u8) ?[2]i32 {
    const split = std.mem.findScalar(u8, text, delimiter) orelse return null;
    const first = std.fmt.parseInt(i32, std.mem.trim(u8, text[0..split], " \t"), 10) catch return null;
    const second = std.fmt.parseInt(i32, std.mem.trim(u8, text[split + 1 ..], " \t"), 10) catch return null;
    return .{ first, second };
}

pub fn parsePattern(raw: []const u8) !BindPattern {
    const name = std.mem.trim(u8, raw, " \t\r\n");
    if (name.len == 0) return error.InvalidPattern;
    var modifiers: Modifiers = .{};
    var rest = name;
    while (std.mem.findScalar(u8, rest, '-')) |dash| {
        if (dash == 0) return error.InvalidPattern;
        const bits = modifier_tokens.get(rest[0..dash]) orelse return error.InvalidPattern;
        modifiers = modifiers.merge(bits);
        rest = rest[dash + 1 ..];
    }
    if (rest.len == 0) return error.InvalidPattern;
    return .{ .modifiers = modifiers, .keysym = try keysymFromName(rest) };
}

fn kebabName(comptime raw: []const u8) []const u8 {
    comptime {
        var out: [raw.len]u8 = undefined;
        for (raw, &out) |ch, *dst| dst.* = if (ch == '_') '-' else ch;
        const final = out;
        return &final;
    }
}

fn KebabEnum(comptime E: type) type {
    const field_names = @typeInfo(E).@"enum".field_names;
    const tags = std.meta.tags(E);
    const map = comptime blk: {
        var kvs: [field_names.len]struct { []const u8, E } = undefined;
        for (tags, field_names, 0..) |tag, raw, i| kvs[i] = .{ kebabName(raw), tag };
        break :blk std.StaticStringMap(E).initComptime(kvs);
    };
    return struct {
        pub fn fromName(name: []const u8) ?E {
            return map.get(name);
        }
    };
}

const action_names = KebabEnum(Action);
const mouse_action_names = KebabEnum(MouseAction);

pub const actionFromName = action_names.fromName;
pub const mouseActionFromName = mouse_action_names.fromName;

const modifier_tokens = std.StaticStringMapWithEql(Modifiers, std.ascii.eqlIgnoreCase).initComptime(
    [_]struct { []const u8, Modifiers }{
        .{ "super", .{ .logo = true } },
        .{ "logo", .{ .logo = true } },
        .{ "mod4", .{ .logo = true } },
        .{ "meta", .{ .logo = true } },
        .{ "m", .{ .logo = true } },
        .{ "shift", .{ .shift = true } },
        .{ "s", .{ .shift = true } },
        .{ "ctrl", .{ .ctrl = true } },
        .{ "control", .{ .ctrl = true } },
        .{ "c", .{ .ctrl = true } },
        .{ "alt", .{ .alt = true } },
        .{ "mod1", .{ .alt = true } },
        .{ "a", .{ .alt = true } },
        // AltGr is a level shift, not a modifier bit.
        .{ "altgr", .{} },
    },
);

const mouse_triggers = std.StaticStringMapWithEql(MouseTrigger, std.ascii.eqlIgnoreCase).initComptime(
    [_]struct { []const u8, MouseTrigger }{
        .{ "left", .{ .button = mouse_button.left } },
        .{ "right", .{ .button = mouse_button.right } },
        .{ "middle", .{ .button = mouse_button.middle } },
        .{ "forward", .{ .button = mouse_button.extra } },
        .{ "extra", .{ .button = mouse_button.extra } },
        .{ "back", .{ .button = mouse_button.side } },
        .{ "backwards", .{ .button = mouse_button.side } },
        .{ "side", .{ .button = mouse_button.side } },
        .{ "wheelup", .{ .wheel = .up } },
        .{ "scrollup", .{ .wheel = .up } },
        .{ "wheeldown", .{ .wheel = .down } },
        .{ "scrolldown", .{ .wheel = .down } },
        .{ "wheelleft", .{ .wheel = .left } },
        .{ "scrollleft", .{ .wheel = .left } },
        .{ "wheelright", .{ .wheel = .right } },
        .{ "scrollright", .{ .wheel = .right } },
    },
);

pub fn parseMousePattern(raw: []const u8) !MousePattern {
    const name = std.mem.trim(u8, raw, " \t\r\n");
    if (name.len == 0) return error.InvalidPattern;
    var modifiers: Modifiers = .{};
    var rest = name;
    while (std.mem.findScalar(u8, rest, '-')) |dash| {
        if (dash == 0) return error.InvalidPattern;
        const bits = modifier_tokens.get(rest[0..dash]) orelse return error.InvalidPattern;
        modifiers = modifiers.merge(bits);
        rest = rest[dash + 1 ..];
    }
    const trigger = mouse_triggers.get(rest) orelse return error.InvalidButton;
    return .{ .modifiers = modifiers, .trigger = trigger };
}

fn keysymFromName(name: []const u8) !xkb.Keysym {
    var buffer: [64:0]u8 = @splat(0);
    if (name.len >= buffer.len) return error.InvalidKey;
    @memcpy(buffer[0..name.len], name);
    buffer[name.len] = 0;
    const keysym = xkb.Keysym.fromName(
        buffer[0..name.len :0].ptr,
        xkb.Keysym.Flags.case_insensitive,
    );
    if (keysym != .NoSymbol) return keysym;
    if (name.len == 1 and name[0] < 0x100) return @fromBackingInt(@intCast(name[0]));
    return error.InvalidKey;
}

pub const Value = union(enum) {
    integer: i32,
    float: f32,
    boolean: bool,
    string: []const u8,
    color: u32,
};

pub const Kind = enum { integer, float, boolean, color, string, scale };

pub const Setting = enum {
    gaps,
    workspaces,
    focus_follows_pointer,
    scale,
    border_width,
    rounding,
    border_active,
    border_inactive,
    shadow,
    shadow_color,
    shadow_blur,
    animation,
    close_animation,
    open_scale,
    close_scale,
    geometry_animation,
    workspace_animation,
    sensitivity,
    accel_profile,
    repeat_delay,
    repeat_rate,
    keyboard_layout,
    keyboard_options,
    tablet_output,
    tablet_transform,
    cursor,
    cursor_size,
    tearing,
};

pub const Key = struct {
    path: []const []const u8,
    property: []const u8,
};

pub const SettingInfo = struct {
    setting: Setting,
    key: Key,
    kind: Kind,
};

const SettingSpec = struct {
    info: SettingInfo,
    style: bool = false,
    field: []const u8,
    min: f32 = 0,
    max: f32 = 0,
};

const setting_specs = [_]SettingSpec{
    .{
        .info = .{ .setting = .gaps, .key = .{ .path = &.{"general"}, .property = "gaps" }, .kind = .integer },
        .field = "gaps",
        .min = 0,
        .max = 500,
    },
    .{
        .info = .{ .setting = .workspaces, .key = .{ .path = &.{"general"}, .property = "workspaces" }, .kind = .integer },
        .field = "workspaces",
        .min = 1,
        .max = workspaces_max,
    },
    .{
        .info = .{ .setting = .focus_follows_pointer, .key = .{ .path = &.{"general"}, .property = "focus-follows-pointer" }, .kind = .boolean },
        .field = "focus_follows_pointer",
    },
    .{
        .info = .{ .setting = .scale, .key = .{ .path = &.{"general"}, .property = "scale" }, .kind = .scale },
        .field = "scale",
        .min = 0.25,
        .max = 10,
    },
    .{
        .info = .{ .setting = .border_width, .key = .{ .path = &.{ "decorations", "border" }, .property = "width" }, .kind = .integer },
        .style = true,
        .field = "border_width",
        .min = 0,
        .max = 100,
    },
    .{
        .info = .{ .setting = .rounding, .key = .{ .path = &.{ "decorations", "border" }, .property = "radius" }, .kind = .integer },
        .style = true,
        .field = "rounding",
        .min = 0,
        .max = 200,
    },
    .{
        .info = .{ .setting = .border_active, .key = .{ .path = &.{ "decorations", "border" }, .property = "active-color" }, .kind = .color },
        .style = true,
        .field = "border_active",
    },
    .{
        .info = .{ .setting = .border_inactive, .key = .{ .path = &.{ "decorations", "border" }, .property = "inactive-color" }, .kind = .color },
        .style = true,
        .field = "border_inactive",
    },
    .{
        .info = .{ .setting = .shadow, .key = .{ .path = &.{ "decorations", "shadow" }, .property = "enabled" }, .kind = .boolean },
        .style = true,
        .field = "shadow",
    },
    .{
        .info = .{ .setting = .shadow_color, .key = .{ .path = &.{ "decorations", "shadow" }, .property = "color" }, .kind = .color },
        .style = true,
        .field = "shadow_color",
    },
    .{
        .info = .{ .setting = .shadow_blur, .key = .{ .path = &.{ "decorations", "shadow" }, .property = "blur" }, .kind = .integer },
        .style = true,
        .field = "shadow_blur",
        .min = 0,
        .max = 200,
    },
    .{
        .info = .{ .setting = .animation, .key = .{ .path = &.{ "animations", "window-open-close" }, .property = "duration-ms" }, .kind = .integer },
        .style = true,
        .field = "animation_ms",
        .min = 0,
        .max = 5000,
    },
    .{
        .info = .{ .setting = .close_animation, .key = .{ .path = &.{ "animations", "window-open-close" }, .property = "close-duration-ms" }, .kind = .integer },
        .style = true,
        .field = "close_animation_ms",
        .min = 0,
        .max = 5000,
    },
    .{
        .info = .{ .setting = .open_scale, .key = .{ .path = &.{ "animations", "window-open-close" }, .property = "open-scale" }, .kind = .float },
        .style = true,
        .field = "open_scale",
        .min = 0.1,
        .max = 1,
    },
    .{
        .info = .{ .setting = .close_scale, .key = .{ .path = &.{ "animations", "window-open-close" }, .property = "close-scale" }, .kind = .float },
        .style = true,
        .field = "close_scale",
        .min = 0.1,
        .max = 1,
    },
    .{
        .info = .{ .setting = .geometry_animation, .key = .{ .path = &.{ "animations", "window-geometry" }, .property = "duration-ms" }, .kind = .integer },
        .style = true,
        .field = "geometry_animation_ms",
        .min = 0,
        .max = 5000,
    },
    .{
        .info = .{ .setting = .workspace_animation, .key = .{ .path = &.{ "animations", "workspace-switch" }, .property = "duration-ms" }, .kind = .integer },
        .style = true,
        .field = "workspace_animation_ms",
        .min = 0,
        .max = 5000,
    },
    .{
        .info = .{ .setting = .sensitivity, .key = .{ .path = &.{ "input", "mouse" }, .property = "sensitivity" }, .kind = .float },
        .field = "sensitivity",
        .min = -1,
        .max = 1,
    },
    .{
        .info = .{ .setting = .accel_profile, .key = .{ .path = &.{ "input", "mouse" }, .property = "accel-profile" }, .kind = .string },
        .field = "accel_profile",
    },
    .{
        .info = .{ .setting = .repeat_delay, .key = .{ .path = &.{ "input", "keyboard" }, .property = "repeat-delay" }, .kind = .integer },
        .field = "repeat_delay",
        .min = 0,
        .max = 10000,
    },
    .{
        .info = .{ .setting = .repeat_rate, .key = .{ .path = &.{ "input", "keyboard" }, .property = "repeat-rate" }, .kind = .integer },
        .field = "repeat_rate",
        .min = 1,
        .max = 1000,
    },
    .{
        .info = .{ .setting = .keyboard_layout, .key = .{ .path = &.{ "input", "keyboard" }, .property = "layout" }, .kind = .string },
        .field = "keyboard_layout",
    },
    .{
        .info = .{ .setting = .keyboard_options, .key = .{ .path = &.{ "input", "keyboard" }, .property = "options" }, .kind = .string },
        .field = "keyboard_options",
    },
    .{
        .info = .{ .setting = .tablet_output, .key = .{ .path = &.{ "input", "tablet" }, .property = "output" }, .kind = .string },
        .field = "tablet_output",
    },
    .{
        .info = .{ .setting = .tablet_transform, .key = .{ .path = &.{ "input", "tablet" }, .property = "transform" }, .kind = .integer },
        .field = "tablet_transform",
        .min = 0,
        .max = 7,
    },
    .{
        .info = .{ .setting = .cursor, .key = .{ .path = &.{"cursor"}, .property = "name" }, .kind = .string },
        .field = "cursor_theme",
    },
    .{
        .info = .{ .setting = .cursor_size, .key = .{ .path = &.{"cursor"}, .property = "size" }, .kind = .integer },
        .field = "cursor_size",
        .min = 0,
        .max = 256,
    },
    .{
        .info = .{ .setting = .tearing, .key = .{ .path = &.{"decorations"}, .property = "tearing" }, .kind = .boolean },
        .field = "tearing",
    },
};

pub const settings: [setting_specs.len]SettingInfo = blk: {
    std.debug.assert(setting_specs.len == @typeInfo(Setting).@"enum".field_names.len);
    var seen = std.enums.EnumArray(Setting, bool).initFill(false);
    var out: [setting_specs.len]SettingInfo = undefined;
    for (setting_specs, &out) |spec, *dst| {
        std.debug.assert(!seen.get(spec.info.setting));
        seen.set(spec.info.setting, true);
        dst.* = spec.info;
    }
    break :blk out;
};

fn specFor(comptime tag: Setting) SettingSpec {
    for (setting_specs) |spec| {
        if (spec.info.setting == tag) return spec;
    }
    unreachable;
}

fn numeric(value: Value) ?f32 {
    return switch (value) {
        .integer => |inner| @floatFromInt(inner),
        .float => |inner| inner,
        else => null,
    };
}

fn intValue(value: Value) ?i32 {
    return switch (value) {
        .integer => |inner| inner,
        .float => |inner| if (std.math.isFinite(inner)) @intFromFloat(inner) else null,
        else => null,
    };
}

fn boolValue(value: Value) ?bool {
    return switch (value) {
        .boolean => |inner| inner,
        else => null,
    };
}

pub fn parseColor(text: []const u8) ?u32 {
    var hex = std.mem.trim(u8, text, " \t");
    if (hex.len > 0 and hex[0] == '#') hex = hex[1..];
    var buffer: [8]u8 = undefined;
    if (hex.len == 6) {
        @memcpy(buffer[0..6], hex);
        buffer[6] = 'f';
        buffer[7] = 'f';
        hex = &buffer;
    }
    if (hex.len != 8) return null;
    return std.fmt.parseInt(u32, hex, 16) catch null;
}

pub const Config = struct {
    arena: ?std.heap.ArenaAllocator = null,
    gaps: i32 = 8,
    workspaces: u8 = workspaces_max,
    focus_follows_pointer: bool = true,
    scale: f32 = 0,
    style: Style = .{},
    tearing: bool = false,
    sensitivity: f32 = 0,
    accel_profile: [:0]const u8 = "",
    repeat_delay: i32 = 250,
    repeat_rate: i32 = 15,
    keyboard_layout: [:0]const u8 = "us",
    keyboard_options: [:0]const u8 = "",
    tablet_output: [:0]const u8 = "",
    tablet_transform: i32 = 0,
    cursor_theme: [:0]const u8 = "",
    cursor_size: i32 = 0,
    binds: std.ArrayList(Bind) = .empty,
    mouse_binds: std.ArrayList(MouseBind) = .empty,
    keep_binds: std.ArrayList(BindPattern) = .empty,
    exclusive_apps: std.ArrayList(ExclusiveApp) = .empty,
    exec_once: std.ArrayList([]const u8) = .empty,
    env: std.ArrayList(EnvVar) = .empty,
    vram_limits: std.ArrayList(VramLimit) = .empty,
    rules: std.ArrayList(WindowRule) = .empty,
    outputs: std.ArrayList(OutputCfg) = .empty,
    ws_home: [workspaces_max][]const u8 = @splat(""),
    path: ?[]const u8 = null,

    pub fn allocator(config: *Config, gpa: std.mem.Allocator) std.mem.Allocator {
        if (config.arena == null) config.arena = std.heap.ArenaAllocator.init(gpa);
        return config.arena.?.allocator();
    }

    pub fn deinit(config: *Config) void {
        if (config.arena) |*arena| arena.deinit();
        config.arena = null;
        config.path = null;
    }

    pub fn dupe(config: *Config, gpa: std.mem.Allocator, text: []const u8) ![]const u8 {
        if (text.len == 0) return "";
        return config.allocator(gpa).dupe(u8, text);
    }

    pub fn dupeZ(config: *Config, gpa: std.mem.Allocator, text: []const u8) ![:0]const u8 {
        if (text.len == 0) return "";
        return config.allocator(gpa).dupeSentinel(u8, text, 0);
    }

    pub fn mouseAction(
        config: *const Config,
        modifiers: Modifiers,
        trigger: MouseTrigger,
    ) ?MouseAction {
        const held = modifiers.relevant();
        const normalized = normalizeMouseTrigger(trigger);
        for (config.mouse_binds.items) |bind| {
            if (bind.modifiers.eql(held) and std.meta.eql(bind.trigger, normalized)) {
                return bind.action;
            }
        }
        return null;
    }

    pub fn apply(config: *Config, gpa: std.mem.Allocator, setting: Setting, value: Value) !void {
        switch (setting) {
            inline else => |tag| {
                const spec = comptime specFor(tag);
                if (spec.style) {
                    try applySpecField(&config.style, gpa, config, spec, value);
                } else {
                    try applySpecField(config, gpa, config, spec, value);
                }
            },
        }
    }
};

// Most Linux mice report thumb buttons as BTN_SIDE/BTN_EXTRA instead of BTN_BACK/BTN_FORWARD.
fn normalizeMouseTrigger(trigger: MouseTrigger) MouseTrigger {
    return switch (trigger) {
        .button => |code| switch (code) {
            mouse_button.back => .{ .button = mouse_button.side },
            mouse_button.forward => .{ .button = mouse_button.extra },
            else => trigger,
        },
        .wheel => trigger,
    };
}

fn applySpecField(
    target: anytype,
    gpa: std.mem.Allocator,
    config: *Config,
    comptime spec: SettingSpec,
    value: Value,
) !void {
    switch (spec.info.kind) {
        .integer => {
            const min: i32 = @intFromFloat(spec.min);
            const max: i32 = @intFromFloat(spec.max);
            const num = intValue(value) orelse return error.TypeMismatch;
            @field(target, spec.field) = @intCast(std.math.clamp(num, min, max));
        },
        .float => {
            const num = numeric(value) orelse return error.TypeMismatch;
            @field(target, spec.field) = std.math.clamp(num, spec.min, spec.max);
        },
        .boolean => @field(target, spec.field) = boolValue(value) orelse return error.TypeMismatch,
        .color => @field(target, spec.field) = colorValue(value) orelse return error.TypeMismatch,
        .string => {
            const text = switch (value) {
                .string => |inner| inner,
                else => return error.TypeMismatch,
            };
            @field(target, spec.field) = try config.dupeZ(gpa, text);
        },
        .scale => switch (value) {
            .string => |text| {
                if (std.mem.eql(u8, text, "auto")) {
                    config.scale = 0;
                } else {
                    const parsed = std.fmt.parseFloat(f32, text) catch return error.TypeMismatch;
                    config.scale = std.math.clamp(parsed, spec.min, spec.max);
                }
            },
            else => {
                const num = numeric(value) orelse return error.TypeMismatch;
                config.scale = std.math.clamp(num, spec.min, spec.max);
            },
        },
    }
}

fn colorValue(value: Value) ?u32 {
    return switch (value) {
        .color => |inner| inner,
        .string => |text| parseColor(text),
        else => null,
    };
}

pub fn exclusiveAppFor(config: *const Config, app_id: []const u8) ?*const ExclusiveApp {
    for (config.exclusive_apps.items) |*app| {
        if (std.ascii.eqlIgnoreCase(app.app, app_id)) return app;
    }
    return null;
}

fn patternKeeps(patterns: []const BindPattern, modifiers: Modifiers, keysym: xkb.Keysym) bool {
    for (patterns) |pattern| {
        if (pattern.modifiers.eql(modifiers) and pattern.keysym == keysym) return true;
    }
    return false;
}

pub fn exclusiveKeeps(
    config: *const Config,
    app: ?*const ExclusiveApp,
    modifiers: Modifiers,
    keysym: xkb.Keysym,
) bool {
    if (app) |entry| {
        if (entry.only_keep_binds.items.len > 0) {
            return patternKeeps(entry.only_keep_binds.items, modifiers, keysym);
        }
        if (patternKeeps(config.keep_binds.items, modifiers, keysym)) return true;
        return patternKeeps(entry.extra_keep_binds.items, modifiers, keysym);
    }
    return patternKeeps(config.keep_binds.items, modifiers, keysym);
}

test "settings apply values and clamp bounds" {
    const gpa = std.testing.allocator;
    var config: Config = .{};
    defer config.deinit();
    try config.apply(gpa, .gaps, .{ .integer = 9999 });
    try std.testing.expectEqual(@as(i32, 500), config.gaps);
    try config.apply(gpa, .workspaces, .{ .integer = 3 });
    try std.testing.expectEqual(@as(u8, 3), config.workspaces);
    try config.apply(gpa, .focus_follows_pointer, .{ .boolean = false });
    try std.testing.expect(!config.focus_follows_pointer);
    try config.apply(gpa, .keyboard_layout, .{ .string = "us,ru" });
    try std.testing.expectEqualStrings("us,ru", config.keyboard_layout);
}

test "keybind pattern resolves modifiers and keysym" {
    const pattern = try parsePattern("Super-Shift-q");
    try std.testing.expectEqual(Modifiers{ .logo = true, .shift = true }, pattern.modifiers);
    try std.testing.expectEqual(xkb.Keysym.q, pattern.keysym);

    const number = try parsePattern("Super-1");
    try std.testing.expectEqual(Modifiers{ .logo = true }, number.modifiers);
    try std.testing.expectEqual(@as(xkb.Keysym, @fromBackingInt(@intCast('1'))), number.keysym);

    const tab = try parsePattern("Super-Tab");
    try std.testing.expectEqual(xkb.Keysym.Tab, tab.keysym);
    _ = try parsePattern("XF86AudioRaiseVolume");

    try std.testing.expectError(error.InvalidPattern, parsePattern("Hyper-q"));
    try std.testing.expectError(error.InvalidKey, parsePattern("Super-NotAKey"));
}

test "keybind matches exact modifiers and keysym" {
    const bind: Bind = .{
        .modifiers = .{ .logo = true },
        .keysym = xkb.Keysym.q,
        .action = .quit,
    };
    try std.testing.expect(bind.matches(.{ .logo = true }, xkb.Keysym.q));
    try std.testing.expect(!bind.matches(.{ .logo = true, .shift = true }, xkb.Keysym.q));
    try std.testing.expect(!bind.matches(.{ .logo = true }, xkb.Keysym.p));
}

test "keybind action names" {
    try std.testing.expectEqual(Action.quit, actionFromName("quit").?);
    try std.testing.expectEqual(
        Action.close_focused_window,
        actionFromName("close-focused-window").?,
    );
    try std.testing.expectEqual(Action.focus_workspace, actionFromName("focus-workspace").?);
    try std.testing.expectEqual(Action.run_command, actionFromName("run-command").?);
    try std.testing.expectEqual(
        Action.fullscreen_focused_window,
        actionFromName("fullscreen-focused-window").?,
    );
    try std.testing.expectEqual(Action.float_focused_window, actionFromName("float-focused-window").?);
    try std.testing.expectEqual(Action.pin, actionFromName("pin").?);
}

test "byte sizes parse integer and fractional units" {
    try std.testing.expectEqual(@as(?u64, 6 * 1024 * 1024 * 1024), parseByteSize("6G"));
    try std.testing.expectEqual(@as(?u64, 1536 * 1024 * 1024), parseByteSize("1.5GiB"));
    try std.testing.expectEqual(@as(?u64, 512 * 1024 * 1024), parseByteSize("512m"));
    try std.testing.expectEqual(@as(?u64, 4096), parseByteSize("4K"));
    try std.testing.expectEqual(@as(?u64, 1024), parseByteSize("1024"));
    try std.testing.expectEqual(@as(?u64, null), parseByteSize("0G"));
    try std.testing.expectEqual(@as(?u64, null), parseByteSize("-2G"));
    try std.testing.expectEqual(@as(?u64, null), parseByteSize("2T"));
    try std.testing.expectEqual(@as(?u64, null), parseByteSize(""));
}
