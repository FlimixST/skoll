#!/usr/bin/env bash
# Real Wayland integration test for the Zig compositor: compile the C client in
# tests/client with zig cc, then run each scenario against a throwaway headless
# compositor, one fresh instance per scenario so a crash in one cannot poison the next.
#
#   tests/wl/run.sh <zig> <skoll> [scenario...]
#
# The client is the oracle: exit 0 pass, 1 protocol error or lost compositor, 2 watchdog.
# Nothing here inspects pixels. A failing scenario is reported, never dropped.
#
#   zig build test-wl                       # every scenario the C client supports
#   tests/wl/run.sh "$(command -v zig)" zig-out/bin/skoll popup
#   SKOLL_WL_TIMEOUT=60 zig build test-wl
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WLR_PROTO=${WLR_PROTOCOLS:-$ROOT/zig-out/share/wlr-protocols}

if [ "${1:-}" = "--wlr-protocols" ]; then
    if [ $# -lt 2 ]; then
        echo "usage: $0 [--wlr-protocols <dir>] <zig> <skoll-binary> [scenario...]" >&2
        exit 1
    fi
    WLR_PROTO=$2
    shift 2
fi

if [ $# -lt 2 ]; then
    echo "usage: $0 [--wlr-protocols <dir>] <zig> <skoll-binary> [scenario...]" >&2
    exit 1
fi
ZIG=$1
SKOLL=$2
shift 2
SCENARIOS=("$@")
[ ${#SCENARIOS[@]} -gt 0 ] || SCENARIOS=(popup layer-popup resize fullscreen dnd grab subsurface scale
    destroy-parent hotplug workspace foreign dialog icon toplevel-drag toplevel-tag bell tearing
    fixes pixels xx-hotkey focus-grab ipc keybind evil ws-fade rule-geom cross-drag
    empty-drag drag-insert cursor-output ws-binding confine output-config shortcuts-inhibit)
TIMEOUT=${SKOLL_WL_TIMEOUT:-20}

for tool in wayland-scanner pkg-config; do
    command -v "$tool" >/dev/null || { echo "missing $tool"; exit 1; }
done
[ -x "$ZIG" ] || { echo "missing zig at $ZIG"; exit 1; }
[ -x "$SKOLL" ] || { echo "missing skoll at $SKOLL"; exit 1; }

WP=$(pkg-config --variable=pkgdatadir wayland-protocols)
if [ -z "$WP" ]; then
    echo "wayland-protocols pkgdatadir not found"
    exit 1
fi

OUT=${SKOLL_WL_OUT:-$(mktemp -d /tmp/skoll-wl.XXXXXX)}
PROTO=$OUT/proto
mkdir -p "$PROTO"

scan() {
    local name=$1 xml=$2
    if [ ! -f "$xml" ]; then
        echo "missing protocol xml for $name: $xml" >&2
        return 1
    fi
    wayland-scanner client-header "$xml" "$PROTO/$name-client-protocol.h" || return 1
    wayland-scanner private-code  "$xml" "$PROTO/$name-protocol.c"        || return 1
}

# Names and XMLs match the C++ build's wl_client_proto list (CMakeLists.txt).
scan xdg-shell              "$WP/stable/xdg-shell/xdg-shell.xml" || exit 1
scan viewporter             "$WP/stable/viewporter/viewporter.xml" || exit 1
scan xdg-decoration-unstable-v1 "$WP/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml" || exit 1
scan fractional-scale-v1    "$WP/staging/fractional-scale/fractional-scale-v1.xml" || exit 1
scan ext-workspace-v1       "$WP/staging/ext-workspace/ext-workspace-v1.xml" || exit 1
scan xdg-dialog-v1          "$WP/staging/xdg-dialog/xdg-dialog-v1.xml" || exit 1
scan xdg-toplevel-icon-v1   "$WP/staging/xdg-toplevel-icon/xdg-toplevel-icon-v1.xml" || exit 1
scan xdg-foreign-unstable-v1 "$WP/unstable/xdg-foreign/xdg-foreign-unstable-v1.xml" || exit 1
scan xdg-foreign-unstable-v2 "$WP/unstable/xdg-foreign/xdg-foreign-unstable-v2.xml" || exit 1
scan xdg-toplevel-drag-v1   "$WP/staging/xdg-toplevel-drag/xdg-toplevel-drag-v1.xml" || exit 1
scan xdg-toplevel-tag-v1    "$WP/staging/xdg-toplevel-tag/xdg-toplevel-tag-v1.xml" || exit 1
scan xdg-system-bell-v1     "$WP/staging/xdg-system-bell/xdg-system-bell-v1.xml" || exit 1
scan tearing-control-v1     "$WP/staging/tearing-control/tearing-control-v1.xml" || exit 1
scan xx-hotkey-v1 "$ROOT/../protocols/xx-hotkey-v1.xml" || exit 1
scan hyprland-focus-grab-v1 "$ROOT/../protocols/hyprland-focus-grab-v1.xml" || exit 1
scan wlr-layer-shell-unstable-v1 "$WLR_PROTO/wlr-layer-shell-unstable-v1.xml" || exit 1
scan wlr-output-management-unstable-v1 "$WLR_PROTO/wlr-output-management-unstable-v1.xml" || exit 1
scan virtual-keyboard-unstable-v1 "$WLR_PROTO/virtual-keyboard-unstable-v1.xml" || exit 1
scan wlr-screencopy-unstable-v1 "$WLR_PROTO/wlr-screencopy-unstable-v1.xml" || exit 1
scan wlr-virtual-pointer-unstable-v1 "$WLR_PROTO/wlr-virtual-pointer-unstable-v1.xml" || exit 1
scan pointer-constraints-unstable-v1 "$WP/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml" || exit 1
scan keyboard-shortcuts-inhibit-unstable-v1 "$WP/unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml" || exit 1

CLIENT=$OUT/skoll-test
echo "compiling the C client with zig cc"
if ! "$ZIG" cc -UNDEBUG -O1 -g -o "$CLIENT" \
    "$ROOT/tests/client/main.c" \
    "$ROOT/tests/client/wlclient.c" \
    "$ROOT/tests/client/scenarios.c" \
    "$PROTO"/*-protocol.c \
    -I"$PROTO" -I"$ROOT/tests/client" \
    -lwayland-client -lxkbcommon -lpthread 2>"$OUT/build.log"; then
    sed 's/^/    | /' "$OUT/build.log"
    echo "client build failed"
    exit 1
fi

echo "scenarios: ${SCENARIOS[*]}   timeout=${TIMEOUT}s   out=$OUT"
echo

failed=0
declare -a results=()

for s in "${SCENARIOS[@]}"; do
    printf '%-12s ' "$s"

    # A unique runtime dir per scenario: no socket collision, and a compositor that
    # crashes on shutdown cannot leave anything for the next one to trip over.
    RT=$(mktemp -d "$OUT/rt-$s.XXXXXX")
    chmod 700 "$RT"
    CFG=$RT/config
    mkdir -p "$CFG/skoll"
    # A scenario that needs compositor config (a windowrule, a keybind) ships it
    # next to the scenario code; everything else runs on the compiled-in defaults.
    # The file is always present: an empty one parses to the defaults, an absent
    # one would make the compositor read the user's real configuration.
    conf=$ROOT/tests/config/$s.kdl
    [ -f "$conf" ] && cp "$conf" "$CFG/skoll/compositor.kdl" || : >"$CFG/skoll/compositor.kdl"

    XDG_RUNTIME_DIR=$RT XDG_CONFIG_HOME=$CFG \
        WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_HEADLESS_OUTPUTS=2 \
        "$SKOLL" >"$OUT/$s.compositor" 2>&1 &
    CPID=$!

    SOCK="" DISPLAY_NAME=""
    for _ in $(seq 60); do
        SOCK=$(grep -ao 'SKOLL_SOCKET=[^ ]*' "$OUT/$s.compositor" 2>/dev/null | tail -1 | cut -d= -f2)
        DISPLAY_NAME=$(grep -ao 'WAYLAND_DISPLAY=[^ ]*' "$OUT/$s.compositor" 2>/dev/null | tail -1 | cut -d= -f2)
        [ -n "$SOCK" ] && [ -S "$SOCK" ] && [ -n "$DISPLAY_NAME" ] && break
        kill -0 "$CPID" 2>/dev/null || break
        sleep 0.25
    done
    if [ -z "$SOCK" ] || [ ! -S "$SOCK" ] || [ -z "$DISPLAY_NAME" ]; then
        results+=("$s BOOT-FAILED")
        echo "BOOT FAILED (see $OUT/$s.compositor)"
        failed=1
        kill "$CPID" 2>/dev/null
        wait "$CPID" 2>/dev/null
        continue
    fi

    WAYLAND_DISPLAY=$DISPLAY_NAME \
    SKOLL_SOCKET=$SOCK \
    SKOLL_EVENT_SOCKET="${SOCK%.sock}.events" \
        "$CLIENT" "$s" --timeout "$TIMEOUT" >"$OUT/$s.client" 2>&1
    rc=$?

    alive=yes
    kill -0 "$CPID" 2>/dev/null || alive=no
    kill "$CPID" 2>/dev/null
    wait "$CPID" 2>/dev/null

    case $rc in
        0) if [ "$alive" = yes ]; then
               results+=("$s ok"); echo "ok"
           else
               results+=("$s COMPOSITOR-DIED"); echo "FAIL (client ok, compositor died)"; failed=1
           fi ;;
        2) results+=("$s TIMEOUT"); echo "TIMEOUT"; failed=1 ;;
        *) results+=("$s FAIL($rc)"); echo "FAIL (exit $rc)"; failed=1 ;;
    esac
    if [ "$rc" -ne 0 ] || [ "$alive" = no ]; then
        sed 's/^/    | /' "$OUT/$s.client" | tail -15
    fi
done

echo
printf '%s\n' "${results[@]}" | column -t
if [ "$failed" -eq 0 ]; then
    echo "all scenarios passed"
    rm -rf "$OUT"
else
    echo "artifacts in $OUT"
fi
exit "$failed"
