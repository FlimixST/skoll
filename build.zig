const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.graph.host;
    const optimize = b.standardOptimizeOption(.{});
    const wlroots_src = b.dependency("wlroots_src", .{}).path(".");
    const scenefx_src = b.dependency("scenefx_src", .{}).path(".");

    const native = b.addSystemCommand(&.{"bash"});
    native.addFileArg(b.path("deps/build-static.sh"));
    native.addDirectoryArg2(wlroots_src, .{ .make_absolute = true });
    native.addDirectoryArg2(scenefx_src, .{ .make_absolute = true });
    native.addFileArg(b.path("deps/wlroots-scene.patch"));
    native.addFileArg(b.path("deps/scenefx-static.patch"));
    const prefix = native.addOutputDirectoryArg2("skoll-native", .{ .make_absolute = true });
    const archive = prefix.path(b, "lib/libskoll_core.a");

    const deps = b.step("deps", "Build and check the static wlroots/SceneFX archive");
    deps.dependOn(&b.addInstallLibFile(archive, "libskoll_core.a").step);

    const translator = b.dependency("translate_c", .{ .optimize = .fast });
    const scene: Translator = .init(translator, .{
        .name = "scene_fx",
        .c_source_file = b.path("src/ffi/scene_fx.h"),
        .target = target,
        .optimize = optimize,
        .func_bodies = false,
        .link_system_libs = &.{
            .{ .name = "pixman-1", .options = .{ .use_pkg_config = .force } },
            .{ .name = "libdrm", .options = .{ .use_pkg_config = .force } },
        },
    });
    scene.addIncludePath(prefix.path(b, "include/wlroots-0.20"));
    scene.addIncludePath(prefix.path(b, "include/scenefx-0.5"));

    const regex: Translator = .init(translator, .{
        .name = "regex",
        .c_source_file = b.path("src/ffi/regex.h"),
        .target = target,
        .optimize = optimize,
        .func_bodies = false,
    });

    const vulkan: Translator = .init(translator, .{
        .name = "vulkan",
        .c_source_file = b.path("src/vram_layer/vulkan.h"),
        .target = target,
        .optimize = optimize,
        .func_bodies = false,
    });

    const wayland_dep = b.dependency("wayland", .{});
    const scanner = b.addExecutable(.{
        .name = "zig-wayland-scanner",
        .root_module = b.createModule(.{
            .root_source_file = wayland_dep.path("src/scanner.zig"),
            .target = target,
        }),
    });
    const generate = b.addRunArtifact(scanner);
    generate.addArg("-o");
    const wayland_source = generate.addOutputFileArg("wayland.zig");

    const wp_dir = prefix.path(b, "share/wayland-protocols");
    const wlr_proto_dir = prefix.path(b, "share/wlr-protocols");

    generate.addArg("-i");
    generate.addFileArg(prefix.path(b, "share/wayland.xml"));

    const system_protocols = [_][]const u8{
        "stable/xdg-shell/xdg-shell.xml",
        "staging/xdg-toplevel-drag/xdg-toplevel-drag-v1.xml",
        "staging/cursor-shape/cursor-shape-v1.xml",
        "staging/tearing-control/tearing-control-v1.xml",
        "staging/ext-workspace/ext-workspace-v1.xml",
        "unstable/pointer-constraints/pointer-constraints-unstable-v1.xml",
        "unstable/tablet/tablet-unstable-v2.xml",
        "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml",
    };
    for (system_protocols) |rel| {
        generate.addArg("-i");
        generate.addFileArg(wp_dir.path(b, rel));
    }

    const wlr_protocols = [_][]const u8{
        "wlr-layer-shell-unstable-v1.xml",
        "virtual-keyboard-unstable-v1.xml",
    };
    for (wlr_protocols) |name| {
        generate.addArg("-i");
        generate.addFileArg(wlr_proto_dir.path(b, name));
    }

    const custom_protocols = [_][]const u8{
        "protocols/xx-hotkey-v1.xml",
        "protocols/hyprland-focus-grab-v1.xml",
    };
    for (custom_protocols) |path| {
        generate.addArg("-i");
        generate.addFileArg(b.path(path));
    }

    const globals = [_][2][]const u8{
        .{ "wl_output", "4" },
        .{ "wl_compositor", "6" },
        .{ "wl_seat", "9" },
        .{ "wl_data_device_manager", "3" },
        .{ "xdg_wm_base", "6" },
        .{ "xdg_toplevel_drag_manager_v1", "1" },
        .{ "wp_cursor_shape_manager_v1", "1" },
        .{ "wp_tearing_control_manager_v1", "1" },
        .{ "ext_workspace_manager_v1", "1" },
        .{ "zwp_pointer_constraints_v1", "1" },
        .{ "zwp_tablet_manager_v2", "1" },
        .{ "zxdg_decoration_manager_v1", "1" },
        .{ "zwlr_layer_shell_v1", "4" },
        .{ "zwp_virtual_keyboard_manager_v1", "1" },
        .{ "xx_hotkey_manager_v1", "1" },
        .{ "hyprland_focus_grab_manager_v1", "1" },
    };
    for (globals) |global| {
        generate.addArgs(&.{ "-g", global[0], global[1] });
    }
    const wayland = b.createModule(.{ .root_source_file = wayland_source });

    // zig-kdl's build script uses b.args, which Zig 0.17 removed.
    const fetch_kdl = b.addSystemCommand(&.{"bash"});
    fetch_kdl.addFileArg(b.path("deps/fetch-kdl.sh"));
    fetch_kdl.addFileArg(b.path("deps/zig-kdl.patch"));
    const kdl_dir = fetch_kdl.addOutputDirectoryArg2("zig-kdl", .{});
    const kdl = b.createModule(.{ .root_source_file = kdl_dir.path(b, "src/root.zig") });

    const wlroots = b.dependency("wlroots", .{
        .target = target,
        .optimize = optimize,
    }).module("wlroots");
    // The stock binding's config headers would also pull in a system wlroots.
    wlroots.addImport("c", scene.mod);
    wlroots.addImport("wayland", wayland);
    wlroots.addImport("pixman", b.dependency("pixman", .{}).module("pixman"));
    wlroots.addImport("xkbcommon", b.dependency("xkbcommon", .{}).module("xkbcommon"));

    const xkbcommon = b.dependency("xkbcommon", .{}).module("xkbcommon");
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "scene_fx", .module = scene.mod },
        .{ .name = "regex", .module = regex.mod },
        .{ .name = "wayland", .module = wayland },
        .{ .name = "wlroots", .module = wlroots },
        .{ .name = "xkbcommon", .module = xkbcommon },
        .{ .name = "kdl", .module = kdl },
    };
    const compositor = b.addExecutable(.{
        .name = "skoll",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    const system_libs = [_][]const u8{
        "wayland-server", "wayland-client", "xkbcommon",  "egl",             "gbm",
        "glesv2",         "lcms2",          "xcb",        "xcb-ewmh",        "xcb-icccm",
        "xcb-composite",  "xcb-render",     "xcb-res",    "xcb-xfixes",      "libinput",
        "libseat",        "libudev",        "libliftoff", "libdisplay-info",
    };
    compositor.root_module.addObjectFile(archive);
    for (system_libs) |name| {
        compositor.root_module.linkSystemLibrary(name, .{ .use_pkg_config = .force });
    }
    b.installArtifact(compositor);

    const vram_layer = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "skoll_vram_layer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vram_layer/layer.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "vulkan", .module = vulkan.mod },
            },
        }),
    });
    b.installArtifact(vram_layer);

    b.installDirectory(.{
        .source_dir = wlr_proto_dir,
        .install_dir = .prefix,
        .install_subdir = "share/wlr-protocols",
    });

    b.step("wm", "Run the Skoll compositor").dependOn(&b.addRunArtifact(compositor).step);

    // Real Wayland integration: compile the C client in tests/client and drive it
    // against a throwaway headless compositor. Scenario failures are reported, not dropped.
    const wl_test = b.addSystemCommand(&.{"bash"});
    wl_test.addFileArg(b.path("tests/wl/run.sh"));
    wl_test.addArg("--wlr-protocols");
    wl_test.addDirectoryArg2(wlr_proto_dir, .{ .make_absolute = true });
    wl_test.addArg(b.graph.zig_exe);
    wl_test.addFileArg(compositor.getEmittedBin());
    wl_test.setName("test-wl run tests/wl/run.sh");
    const wl_test_step = b.step("test-wl", "Run every C Wayland client scenario headless");
    wl_test_step.dependOn(&wl_test.step);

    const lifetime_tests = b.addTest(.{
        .root_module = compositor.root_module,
        .filters = &.{"lifetime:"},
    });
    b.step("test-lifetimes", "Test compositor resource lifetimes")
        .dependOn(&b.addRunArtifact(lifetime_tests).step);

    const config_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/config/unit_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "kdl", .module = kdl },
                .{ .name = "xkbcommon", .module = xkbcommon },
                .{ .name = "regex", .module = regex.mod },
            },
        }),
    });
    config_tests.root_module.linkSystemLibrary("xkbcommon", .{ .use_pkg_config = .force });
    const wm_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/unit_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "xkbcommon", .module = xkbcommon },
        },
    }) });
    wm_tests.root_module.linkSystemLibrary("xkbcommon", .{ .use_pkg_config = .force });
    const test_step = b.step("test", "Run the KDL and WM unit tests");
    test_step.dependOn(&b.addRunArtifact(config_tests).step);
    test_step.dependOn(&b.addRunArtifact(wm_tests).step);
}
