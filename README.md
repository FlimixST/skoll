# skoll

A tiling Wayland compositor written in Zig on top of wlroots and SceneFX.

> **Very early stage.** `skoll` is experimental and under active development. Expect bugs, rough edges, and breaking changes: configuration syntax, IPC contracts, and internal protocols can change without notice. See [TODO.md](TODO.md) for known issues.

## Why I built this

I started trying to move off Hyprland back in July after getting tired of random crashes, high RAM/VRAM overhead, and a mountain of features I never used while still having to hack around missing pieces. Along the way I tried a bunch of alternatives: Niri, fht, writing a compositor from scratch, rewriting Umbriel for my own setup, and building a custom WM on top of River. Nothing quite clicked until I ran into [zackb/fenriz](https://github.com/zackb/fenriz), which turned out to be the exact base I needed.

I took `fenriz` as a starting point and rewrote it in Zig, pulling in ideas from Hyprland and Umbriel, and then built out the pieces I actually missed in daily use: exclusive input for games, proper mouse bindings, per-process Vulkan VRAM limits, KDL 2 config with hot reload, SceneFX effects/animations, and a JSON IPC paired directly with my own desktop shell ([`hati`](https://github.com/FlimixST/hati)).

### Why Zig, wlroots, and SceneFX

Writing a Wayland compositor means dealing with C libraries and low-level Wayland lifetimes all day. Zig keeps that compact: talking to `wlroots` and `scenefx` directly without a heavy binding layer stays clean, `ReleaseSafe` catches memory and lifetime bugs early, and static builds keep the compositor self-contained.

On the rendering side, `wlroots` handles DRM/KMS, input, outputs, and XWayland, while `scenefx` provides rounded corners, borders, drop shadows, and animations without maintaining a custom OpenGL compositor renderer from scratch.

## Features

- BSP tiling with workspaces, floating windows, fullscreen, and drag-and-drop window reordering
- Exclusive input mode for games and fullscreen apps, plus configurable mouse bindings
- SceneFX rounded corners, borders, drop shadows, and cubic-bezier window/workspace animations
- KDL 2 configuration (`~/.config/skoll/compositor.kdl`) with automatic hot reload on save
- Wayland protocols: `xdg-shell`, `wlr-layer-shell-unstable-v1`, `ext-workspace-v1`, `xdg-toplevel-drag-v1`, `cursor-shape-v1`, `tearing-control-v1`, `pointer-constraints-unstable-v1`, `tablet-unstable-v2`, `xdg-decoration-unstable-v1`, `virtual-keyboard-unstable-v1`, `xx-hotkey-v1`, `hyprland-focus-grab-v1`, and XWayland
- JSON-over-Unix-socket IPC (`SKOLL_SOCKET`, `SKOLL_EVENT_SOCKET`) designed to pair with the `hati` desktop shell
- Optional per-process Vulkan VRAM limiter layer (`libskoll_vram_layer.so`)

## Requirements

- **Zig 0.17.1**
- Build tools for static `wlroots` / `scenefx`: `bash`, `meson`, `ninja`, `pkg-config`, `ar`
- System libraries (`pkg-config`):
  - `wayland-server`, `wayland-client`, `wayland-protocols`, `xkbcommon`, `pixman-1`, `libdrm`
  - `egl`, `gbm`, `glesv2`, `lcms2`
  - `xcb`, `xcb-ewmh`, `xcb-icccm`, `xcb-composite`, `xcb-render`, `xcb-res`, `xcb-xfixes`
  - `libinput`, `libseat`, `libudev`, `libliftoff`, `libdisplay-info`

## Building and running

```sh
zig build -Doptimize=ReleaseSafe
```

Copy the example config and start the compositor:

```sh
mkdir -p ~/.config/skoll
cp compositor.kdl ~/.config/skoll/compositor.kdl
./zig-out/bin/skoll
```

## Testing

```sh
zig build test --summary all
zig build test-lifetimes
zig build test-wl
```

## Credits

- [zackb/fenriz](https://github.com/zackb/fenriz) - original project used as the starting point
- [Hyprland](https://github.com/hyprwm/Hyprland)
- [Umbriel](https://github.com/noctalia-dev/umbriel)

## License

MIT. See [LICENSE](LICENSE).
