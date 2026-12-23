#!/usr/bin/env bash
set -euo pipefail

wlroots_src=$(realpath -- "$1")
scenefx_src=$(realpath -- "$2")
wlroots_patch=$(realpath -- "$3")
scenefx_patch=$(realpath -- "$4")
mkdir -p -- "$5"
prefix=$(realpath -- "$5")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

mkdir "$work/wlroots" "$work/scenefx"
cp -a "$wlroots_src/." "$work/wlroots/"
cp -a "$scenefx_src/." "$work/scenefx/"
patch --fuzz=0 -s -d "$work/wlroots" -p1 < "$wlroots_patch"
patch --fuzz=0 -s -d "$work/scenefx" -p1 < "$scenefx_patch"
cp -R "$work/scenefx/include/scenefx" "$work/wlroots/include/"

meson_logged() {
    if ! meson "$@" > "$work/meson.log" 2>&1; then
        cat "$work/meson.log" >&2
        return 1
    fi
}

common=(--prefix="$prefix" --libdir=lib --buildtype=release
        -Ddefault_library=static -Dexamples=false --wrap-mode=nofallback)
meson_logged setup "$work/wlroots-build" "$work/wlroots" "${common[@]}" \
    -Drenderers=gles2 -Dallocators=gbm -Dbackends=drm,libinput -Dlibliftoff=enabled \
    -Dxwayland=enabled -Dxcb-errors=disabled -Dcolor-management=enabled
meson_logged install -C "$work/wlroots-build"

export PKG_CONFIG_PATH="$prefix/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
meson_logged setup "$work/scenefx-build" "$work/scenefx" "${common[@]}" -Drenderers=gles2
meson_logged install -C "$work/scenefx-build"

wayland_data=$(pkg-config --variable=pkgdatadir wayland-scanner)
install -Dm644 "$wayland_data/wayland.xml" "$prefix/share/wayland.xml"
protocols_data=$(pkg-config --variable=pkgdatadir wayland-protocols)
mkdir -p "$prefix/share/wayland-protocols" "$prefix/share/wlr-protocols"
cp -RL "$protocols_data/." "$prefix/share/wayland-protocols/"
cp "$work/wlroots/protocol/"*.xml "$prefix/share/wlr-protocols/"

cd "$prefix/lib"
wlroots=libwlroots-0.20.a
scenefx=libscenefx-0.5.a
duplicates=$(nm -g --defined-only --format=posix "$wlroots" "$scenefx" \
    | awk 'NF >= 3 && $2 ~ /^[A-Zi]$/ && $2 !~ /^[CUVW]$/ {print $1}' \
    | LC_ALL=C sort | uniq -d)
if [[ -n "$duplicates" ]]; then
    printf 'Duplicate strong symbols:\n%s\n' "$duplicates" >&2
    exit 1
fi

printf '%s\n' 'create libskoll_core.a' "addlib $wlroots" "addlib $scenefx" save end | ar -M

# A normal link may skip the object that contains an unresolved or duplicate symbol.
link_flags=$(pkg-config --libs-only-L --libs-only-l scenefx-0.5)
read -r -a flags <<< "$link_flags"
system_libs=()
for flag in "${flags[@]}"; do
    case "$flag" in
        -lwlroots-0.20|-lscenefx-0.5) ;;
        *) system_libs+=("$flag") ;;
    esac
done
"${CC:-cc}" -shared -Wl,-z,defs -o "$work/core-link-check.so" \
    -Wl,--whole-archive libskoll_core.a -Wl,--no-whole-archive "${system_libs[@]}"
printf '%s\n' 'Static core: zero duplicate strong symbols; whole-archive link passed.'
