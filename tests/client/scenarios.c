// One function per subcommand. Everything here maps real surfaces and paints real pixels,
// so the tiling tree, the scene graph and the SSD path are all live while it runs.
//
// Two flavours of rudeness live side by side:
//   - legal but obnoxious runs inline, and a protocol error is a FAILURE (a compositor must
//     not kill a client for anything the spec permits);
//   - an outright violation runs under wlc_abuse(), where the child is expected to die and
//     the assertion is only that the compositor is still serving afterwards.
#define _GNU_SOURCE
#include "scenarios.h"

#include "ext-workspace-v1-client-protocol.h"
#include "tearing-control-v1-client-protocol.h"
#include "wlr-output-management-unstable-v1-client-protocol.h"
#include "xdg-dialog-v1-client-protocol.h"
#include "xdg-foreign-unstable-v1-client-protocol.h"
#include "xdg-foreign-unstable-v2-client-protocol.h"
#include "xdg-system-bell-v1-client-protocol.h"
#include "xdg-toplevel-drag-v1-client-protocol.h"
#include "xdg-toplevel-icon-v1-client-protocol.h"
#include "xdg-toplevel-tag-v1-client-protocol.h"

#include <linux/input-event-codes.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#define RED 0xffcc3333u
#define GREEN 0xff33cc55u
#define BLUE 0xff3355ccu
#define GREY 0xff808080u

// --- helpers --------------------------------------------------------------------------

static void unmap(struct win* w) {
    wl_surface_attach(w->surface, NULL, 0, 0);
    wl_surface_commit(w->surface);
}

// After a null-buffer commit the surface is unconfigured again, so a remap has to redo the
// whole initial-commit / configure / ack dance. Skipping that is unconfigured_buffer.
static void remap(struct win* w, uint32_t argb) {
    w->configured = false;
    w->acked = false;
    wl_surface_commit(w->surface);
    wlc_map(w, argb);
}

static int connect_unix(const char* path) {
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return -1;
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s", path);
    if (connect(fd, (struct sockaddr*)&addr, sizeof addr) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

// Resolve the state socket the way skollctl does. Returns false when there is none.
static bool ipc_path(char* out, size_t n) {
    const char* sock = getenv("SKOLL_SOCKET");
    if (sock) {
        snprintf(out, n, "%s", sock);
        return true;
    }
    const char* xdg = getenv("XDG_RUNTIME_DIR");
    const char* disp = getenv("WAYLAND_DISPLAY");
    if (!xdg || !disp)
        return false;
    snprintf(out, n, "%s/skoll-%s.sock", xdg, disp);
    return true;
}

// Talk to the compositor's own control socket, the same one skollctl uses. Lets a
// scenario drive output churn without the runner having to coordinate.
static int ipc_connect(void) {
    char path[256];
    if (!ipc_path(path, sizeof path))
        return -1;
    return connect_unix(path);
}

// The read-only event feed. Nothing arrives until something happens, so connect before
// provoking the event you want to observe.
static int ipc_event_connect(void) {
    char path[256];
    const char* sock = getenv("SKOLL_EVENT_SOCKET");
    if (sock)
        snprintf(path, sizeof path, "%s", sock);
    else {
        if (!ipc_path(path, sizeof path))
            return -1;
        // Same name as the state socket with .events in place of .sock.
        size_t len = strlen(path);
        if (len > 5 && !strcmp(path + len - 5, ".sock"))
            path[len - 5] = 0;
        snprintf(path + strlen(path), sizeof path - strlen(path), ".events");
    }
    return connect_unix(path);
}

static void ipc_send(const char* line) {
    int fd = ipc_connect();
    if (fd < 0)
        return;
    dprintf(fd, "%s\n", line);
    close(fd);
}

// Same command, delivered in pieces with a pause between them, which is all a stream socket
// promises. `skollctl` happens to write each command as one buffer, so the compositor was
// only ever exercised on the easy case.
static void ipc_send_split(const char* line, size_t at) {
    int fd = ipc_connect();
    if (fd < 0)
        return;
    const size_t len = strlen(line);
    if (at > len)
        at = len;
    (void)!write(fd, line, at);
    usleep(120 * 1000); // long enough that the compositor certainly read the first half
    (void)!write(fd, line + at, len - at);
    (void)!write(fd, "\n", 1); // and the newline in a write of its own
    usleep(120 * 1000);
    close(fd);
}

// Collect everything the event feed has to say, stopping once it goes quiet for `ms`.
// Bounded so a compositor that never publishes fails the assertion instead of hanging.
static void ipc_event_drain(int fd, char* buf, size_t n, int ms) {
    size_t used = 0;
    struct pollfd p = {.fd = fd, .events = POLLIN};
    while (used + 1 < n && poll(&p, 1, ms) > 0) {
        ssize_t got = read(fd, buf + used, n - 1 - used);
        if (got <= 0)
            break;
        used += (size_t)got;
    }
    buf[used] = 0;
}

static int count_substr(const char* hay, const char* needle) {
    int n = 0;
    for (const char* p = hay; (p = strstr(p, needle)); p += strlen(needle))
        n++;
    return n;
}

// Every connection is greeted with a state snapshot, so one read is a complete query.
static bool ipc_snapshot(char* buf, size_t n) {
    int fd = ipc_connect();
    if (fd < 0)
        return false;
    ssize_t got = read(fd, buf, n - 1);
    close(fd);
    if (got <= 0)
        return false;
    buf[got] = 0;
    return true;
}

// --- popup ----------------------------------------------------------------------------

static void s_popup(struct wlc* c) {
    wlc_phase("mapping popup parent");
    struct win* t = wlc_toplevel(c, 500, 400, "skoll-test popup");
    wlc_map(t, BLUE);

    wlc_phase("mapping grabbing popup");
    struct win* p1 = wlc_popup(t, 60, 60, 220, 160, true);
    wlc_map(p1, GREEN);

    wlc_phase("mapping nested popup");
    struct win* p2 = wlc_popup(p1, 30, 30, 160, 110, false);
    wlc_map(p2, RED);

    wlc_hold_point(c);

    // A popup anchored far off the right/bottom edge has to be flipped or slid back on
    // screen. The unconstrain box is in the parent's *surface* coordinates, so a CSD
    // shadow margin getting counted twice shows up here as a popup that never appears.
    wlc_phase("mapping off-screen-anchored popup");
    struct win* p3 = wlc_popup(t, 6000, 6000, 200, 150, false);
    wlc_map(p3, GREY);
    wlc_destroy(p3);
    wlc_roundtrip(c);

    if (xdg_popup_get_version(p1->popup) >= 3) {
        wlc_phase("repositioning popup");
        for (int i = 0; i < 8; i++) {
            struct xdg_positioner* pos = xdg_wm_base_create_positioner(c->wm_base);
            xdg_positioner_set_size(pos, 220, 160);
            xdg_positioner_set_anchor_rect(pos, 40 + i * 30, 40 + i * 20, 1, 1);
            xdg_positioner_set_anchor(pos, XDG_POSITIONER_ANCHOR_TOP_LEFT);
            xdg_positioner_set_gravity(pos, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
            xdg_popup_reposition(p1->popup, pos, 1000 + i);
            xdg_positioner_destroy(pos);
            wlc_roundtrip(c);
            wlc_paint(p1, GREEN);
        }
    }

    wlc_phase("unmap/remap nested popup");
    for (int i = 0; i < 5; i++) {
        wlc_destroy(p2);
        wlc_roundtrip(c);
        p2 = wlc_popup(p1, 30, 30, 160, 110, false);
        wlc_map(p2, RED);
    }

    // Topmost first: the other order is not_the_topmost_popup, exercised under `grab`.
    wlc_destroy(p2);
    wlc_destroy(p1);
    wlc_destroy(t);
    wlc_roundtrip(c);
}

// --- layer-popup ----------------------------------------------------------------------

// A popup must land entirely inside its root layer surface, which here is the whole
// output. x/y are the popup's own configured position already translated into the
// root's coordinate space by the caller.
static void expect_on_screen(struct win* p, int x, int y, struct win* root, const char* what) {
    wlc_log("%s configured at %d,%d %dx%d inside %dx%d", what, x, y, p->width, p->height, root->width, root->height);
    if (x < 0 || y < 0 || x + p->width > root->width || y + p->height > root->height)
        wlc_die("%s not unconstrained: %d,%d %dx%d spills out of %dx%d",
                what,
                x,
                y,
                p->width,
                p->height,
                root->width,
                root->height);
}

static void s_layer_popup(struct wlc* c) {
    if (!c->layer_shell)
        wlc_die("compositor has no zwlr_layer_shell_v1");

    // Two layer surfaces can be alive at once. When one commits, reconfiguring the whole
    // list must not touch another that has not committed yet: wlroots asserts
    // surface->initialized. The shell creates its bar, background and frames together.
    wlc_phase("one layer commits while another is uninitialized");
    struct win* pending = wlc_layer_ex(c, "skoll-test-layer-pending", ZWLR_LAYER_SHELL_V1_LAYER_TOP, false);
    struct win* live = wlc_layer(c, "skoll-test-layer-live", ZWLR_LAYER_SHELL_V1_LAYER_TOP);
    wlc_map(live, GREEN);
    wl_surface_commit(pending->surface);
    wlc_map(pending, RED);
    if (pending->width <= 0 || pending->height <= 0)
        wlc_die("the deferred layer surface never got a configure");
    wlc_destroy(live);
    wlc_destroy(pending);
    wlc_roundtrip(c);

    wlc_phase("mapping full-output layer surface");
    struct win* l = wlc_layer(c, "skoll-test-layer", ZWLR_LAYER_SHELL_V1_LAYER_TOP);
    wlc_map(l, BLUE);
    if (l->width <= 0 || l->height <= 0)
        wlc_die("layer surface never got an output-sized configure"); // 0x0 + all anchors owes us one

    // The state feed lists it so a shell can find its bar by namespace.
    char snap[16384];
    if (ipc_snapshot(snap, sizeof snap)) {
        if (!strstr(snap, "\"namespace\":\"skoll-test-layer\""))
            wlc_die("the layer surface is missing from the feed's layers[]");
        if (!strstr(snap, "\"mapped\":true"))
            wlc_die("the layer surface is reported unmapped in the feed");
    }

    // The desktop's right-click menu: a popup on a layer surface, anchored where the
    // pointer was. Anchored near the bottom-right corner it does not fit, and the
    // compositor has to slide/flip it back on screen — layer-shell roots are a
    // different coordinate space from toplevel ones and were once skipped entirely.
    wlc_phase("mapping corner-anchored layer popup");
    struct win* p1 = wlc_popup(l, l->width - 10, l->height - 10, 220, 160, false);
    wlc_map(p1, GREEN);
    expect_on_screen(p1, p1->cfg_x, p1->cfg_y, l, "layer popup");

    // A submenu off that popup comes back through the xdg-shell new_popup path and has
    // to resolve to the same layer-surface root. Its configure is relative to its parent
    // popup, so add the parent's position to get back into root coords.
    wlc_phase("mapping nested layer popup");
    struct win* p2 = wlc_popup(p1, 200, 140, 180, 200, false);
    wlc_map(p2, RED);
    expect_on_screen(p2, p1->cfg_x + p2->cfg_x, p1->cfg_y + p2->cfg_y, l, "nested layer popup");

    wlc_hold_point(c);

    wlc_destroy(p2);
    wlc_destroy(p1);
    wlc_destroy(l);
    wlc_roundtrip(c);
}

// --- resize ---------------------------------------------------------------------------

static void s_resize(struct wlc* c) {
    wlc_phase("mapping resize victim");
    struct win* t = wlc_toplevel(c, 400, 300, "skoll-test resize");
    wlc_map(t, BLUE);
    wlc_hold_point(c);

    // A client is entitled to pick its own size; the configure is a suggestion. Sizes that
    // contradict the last configure are legal and are exactly what breaks naive clipping.
    static const int sizes[][2] = {
        {1, 1},
        {7, 3},
        {800, 600},
        {4000, 3000},
        {321, 197},
        {2, 1000},
        {1000, 2},
        {17, 17},
    };
    wlc_phase("resize storm");
    for (int pass = 0; pass < 4; pass++) {
        for (size_t i = 0; i < sizeof sizes / sizeof *sizes; i++) {
            int w = sizes[i][0], h = sizes[i][1];
            xdg_surface_set_window_geometry(t->xdg_surface, 0, 0, w, h);
            t->width = w;
            t->height = h;
            wlc_paint_size(t, RED, w, h);
            wlc_pump(c, 0);
        }
    }

    // Back to something sane, honouring whatever the compositor last asked for.
    wlc_phase("settling to the configured size");
    wlc_roundtrip(c);
    xdg_surface_set_window_geometry(
        t->xdg_surface, 0, 0, t->cfg_width ? t->cfg_width : 400, t->cfg_height ? t->cfg_height : 300);
    wlc_paint(t, GREEN);
    wlc_roundtrip(c);

    // Interactive resize with no pointer down: the compositor should decline rather than
    // enter a grab it can never leave. Starting it twice must not wedge anything either.
    wlc_phase("interactive resize requests");
    for (int i = 0; i < 3; i++) {
        xdg_toplevel_resize(t->toplevel, c->seat, c->last_serial, XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT);
        xdg_toplevel_resize(t->toplevel, c->seat, c->last_serial, XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
        wlc_roundtrip(c);
        wlc_paint(t, BLUE);
    }

    wlc_phase("min/max size churn");
    for (int i = 0; i < 10; i++) {
        xdg_toplevel_set_min_size(t->toplevel, 100 + i, 80 + i);
        xdg_toplevel_set_max_size(t->toplevel, 900 - i, 700 - i);
        wl_surface_commit(t->surface);
        wlc_pump(c, 0);
    }
    xdg_toplevel_set_min_size(t->toplevel, 0, 0);
    xdg_toplevel_set_max_size(t->toplevel, 0, 0);
    wlc_paint(t, GREEN);

    wlc_destroy(t);
    wlc_roundtrip(c);
}

// --- fullscreen -------------------------------------------------------------------------

static void s_fullscreen(struct wlc* c) {
    wlc_phase("mapping fullscreen victim");
    struct win* t = wlc_toplevel(c, 400, 300, "skoll-test fullscreen");
    wlc_map(t, BLUE);
    wlc_hold_point(c);

    wlc_phase("fullscreen toggle storm");
    for (int i = 0; i < 20; i++) {
        xdg_toplevel_set_fullscreen(t->toplevel, NULL);
        wlc_roundtrip(c);
        wlc_paint(t, RED);
        xdg_toplevel_unset_fullscreen(t->toplevel);
        wlc_roundtrip(c);
        wlc_paint(t, BLUE);
    }

    // No roundtrip in between: two state changes racing inside one configure cycle.
    wlc_phase("fullscreen without waiting for the configure");
    for (int i = 0; i < 20; i++) {
        xdg_toplevel_set_fullscreen(t->toplevel, NULL);
        xdg_toplevel_unset_fullscreen(t->toplevel);
        xdg_toplevel_set_maximized(t->toplevel);
        xdg_toplevel_set_fullscreen(t->toplevel, NULL);
        xdg_toplevel_unset_maximized(t->toplevel);
        wl_surface_commit(t->surface);
        wlc_pump(c, 0);
    }
    xdg_toplevel_unset_fullscreen(t->toplevel);
    wlc_roundtrip(c);
    wlc_paint(t, BLUE);

    wlc_phase("fullscreen per output");
    for (int i = 0; i < c->n_outputs; i++) {
        xdg_toplevel_set_fullscreen(t->toplevel, c->outputs[i]);
        wlc_roundtrip(c);
        wlc_paint(t, GREEN);
    }
    xdg_toplevel_unset_fullscreen(t->toplevel);
    wlc_roundtrip(c);
    wlc_paint(t, BLUE);

    wlc_phase("fullscreen with a live popup child");
    struct win* p = wlc_popup(t, 40, 40, 200, 140, true);
    wlc_map(p, GREEN);
    for (int i = 0; i < 5; i++) {
        xdg_toplevel_set_fullscreen(t->toplevel, NULL);
        wlc_roundtrip(c);
        wlc_paint(t, RED);
        xdg_toplevel_unset_fullscreen(t->toplevel);
        wlc_roundtrip(c);
        wlc_paint(t, BLUE);
    }
    wlc_destroy(p);
    wlc_destroy(t);
    wlc_roundtrip(c);

    // set_fullscreen before the surface has ever been configured: legal, and the compositor
    // has to remember it and apply it on the first map.
    wlc_phase("fullscreen requested before the first configure");
    struct win* early = wlc_toplevel(c, 400, 300, "skoll-test fullscreen-early");
    xdg_toplevel_set_fullscreen(early->toplevel, NULL);
    wl_surface_commit(early->surface);
    wlc_map(early, GREEN);
    if (!early->fullscreen)
        wlc_log("note: pre-map set_fullscreen did not stick");

    xdg_toplevel_unset_fullscreen(early->toplevel);
    wlc_pump(c, 150);
    wlc_destroy(early);
    wlc_roundtrip(c);

    // The true pre-initial-commit case: the request reaches the compositor before the first
    // wl_surface.commit, when the xdg_surface is not yet initialized. Telegram's photo viewer
    // does this; it used to abort the compositor in wlroots' configure assert. wlc_toplevel
    // commits up front, so use the variant that leaves the commit to us.
    wlc_phase("fullscreen requested before the initial commit");
    struct win* pre = wlc_toplevel_ex(c, 400, 300, "skoll-test fullscreen-precommit", false);
    xdg_toplevel_set_fullscreen(pre->toplevel, NULL);
    wl_surface_commit(pre->surface); // first commit, after the request
    wlc_map(pre, GREEN);
    if (!pre->fullscreen)
        wlc_log("note: pre-commit set_fullscreen did not stick");
    xdg_toplevel_unset_fullscreen(pre->toplevel);
    wlc_pump(c, 150);
    wlc_destroy(pre);
    wlc_roundtrip(c);

    // ...and the same thing on a FLOATING window, which is where it bites. A tiled window gets
    // its geometry back from arrange(); a float does not — arrange deliberately never touches a
    // float's box, so whatever un-fullscreening restores is what the window keeps.
    //
    // The geometry saved on the way in was captured before the first commit, when the window
    // had none. Restoring that zero box configures the client to 1x1 and nothing ever resizes
    // it again: the window is invisible with no way back except re-fullscreening. A splash
    // screen that opens fullscreen is exactly this shape.
    //
    // A transient child auto-floats (see apply_window_rules), and the parent has to be mapped
    // first or wlroots drops the set_parent.
    wlc_phase("un-fullscreening a FLOATING window that never had geometry to save");
    struct win* parent = wlc_toplevel(c, 400, 300, "skoll-test fullscreen-parent");
    wlc_map(parent, BLUE);
    wlc_pump(c, 100);

    struct win* child = wlc_toplevel(c, 400, 300, "skoll-test fullscreen-child");
    xdg_toplevel_set_parent(child->toplevel, parent->toplevel);
    xdg_toplevel_set_fullscreen(child->toplevel, NULL);
    wl_surface_commit(child->surface);
    wlc_map(child, GREEN);
    wlc_pump(c, 150);

    xdg_toplevel_unset_fullscreen(child->toplevel);
    wl_surface_commit(child->surface);
    wlc_pump(c, 300);
    if (child->cfg_width <= 1 || child->cfg_height <= 1)
        wlc_die("restored to a degenerate %dx%d: the pre-map fullscreen had no geometry to save, "
                "and a float never gets one back",
                child->cfg_width,
                child->cfg_height);
    wlc_log("float restored to %dx%d", child->cfg_width, child->cfg_height);

    wlc_destroy(child);
    wlc_destroy(parent);
    wlc_roundtrip(c);
}

// --- dnd ------------------------------------------------------------------------------

static void src_target(void* d, struct wl_data_source* s, const char* mime) {
    (void)d;
    (void)s;
    wlc_log("data source target %s", mime ?: "(none)");
}
static void src_send(void* d, struct wl_data_source* s, const char* mime, int32_t fd) {
    (void)d;
    (void)s;
    (void)mime;
    const char payload[] = "skoll-test";
    ssize_t r = write(fd, payload, sizeof payload - 1);
    (void)r;
    close(fd);
}
static void src_cancelled(void* d, struct wl_data_source* s) {
    (void)d;
    (void)s;
    wlc_log("data source cancelled");
}
static void src_noop(void* d, struct wl_data_source* s) {
    (void)d;
    (void)s;
}
static void src_action(void* d, struct wl_data_source* s, uint32_t a) {
    (void)d;
    (void)s;
    (void)a;
}
static const struct wl_data_source_listener source_listener = {
    .target = src_target,
    .send = src_send,
    .cancelled = src_cancelled,
    .dnd_drop_performed = src_noop,
    .dnd_finished = src_noop,
    .action = src_action,
};

static void s_dnd(struct wlc* c) {
    if (!c->data_device) {
        wlc_log("no wl_data_device_manager; nothing to test");
        return;
    }
    wlc_phase("mapping drag source and target");
    struct win* a = wlc_toplevel(c, 400, 300, "skoll-test dnd-source");
    wlc_map(a, BLUE);
    struct win* b = wlc_toplevel(c, 400, 300, "skoll-test dnd-target");
    wlc_map(b, GREEN);
    wlc_hold_point(c);

    for (int round = 0; round < 5; round++) {
        wlc_phase("drag round %d: start", round);
        struct wl_data_source* src = wl_data_device_manager_create_data_source(c->ddm);
        wl_data_source_add_listener(src, &source_listener, NULL);
        wl_data_source_offer(src, "text/plain;charset=utf-8");
        wl_data_source_offer(src, "text/plain");
        if (wl_data_source_get_version(src) >= 3)
            wl_data_source_set_actions(src,
                                       WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY | WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE);

        struct wl_surface* icon = wl_compositor_create_surface(c->compositor);
        wl_surface_attach(icon, wlc_buffer(c, 64, 64, RED), 0, 0);
        wl_surface_damage_buffer(icon, 0, 0, 64, 64);
        wl_surface_commit(icon);

        wl_data_device_start_drag(c->data_device, src, a->surface, icon, c->last_serial);
        wlc_roundtrip(c);
        wlc_pump(c, 60);

        // Tear the drag down a different way each round; the icon surface and the seat grab
        // outlive the source unless someone is keeping track.
        switch (round % 3) {
        case 0:
            wlc_phase("drag round %d: destroy source mid-drag", round);
            wl_data_source_destroy(src);
            wlc_roundtrip(c);
            wl_surface_destroy(icon);
            break;
        case 1:
            wlc_phase("drag round %d: destroy icon mid-drag", round);
            wl_surface_destroy(icon);
            wlc_roundtrip(c);
            wl_data_source_destroy(src);
            break;
        default:
            wlc_phase("drag round %d: drop the selection instead", round);
            wl_data_device_set_selection(c->data_device, src, c->last_serial);
            wlc_roundtrip(c);
            wl_data_device_set_selection(c->data_device, NULL, c->last_serial);
            wl_data_source_destroy(src);
            wl_surface_destroy(icon);
            break;
        }
        wlc_roundtrip(c);
        wlc_paint(a, BLUE);
        wlc_paint(b, GREEN);
    }

    wlc_destroy(b);
    wlc_destroy(a);
    wlc_roundtrip(c);
}

// --- grab -----------------------------------------------------------------------------

static void abuse_destroy_middle_popup(struct wlc* c) {
    struct win* t = wlc_toplevel(c, 400, 300, "abuse not-topmost");
    wlc_map(t, BLUE);
    struct win* p1 = wlc_popup(t, 40, 40, 200, 150, true);
    wlc_map(p1, GREEN);
    struct win* p2 = wlc_popup(p1, 20, 20, 150, 100, false);
    wlc_map(p2, RED);
    // xdg_popup.destroy on a non-topmost popup: not_the_topmost_popup.
    xdg_popup_destroy(p1->popup);
    p1->popup = NULL;
}

static void abuse_grab_bogus_serial(struct wlc* c) {
    struct win* t = wlc_toplevel(c, 400, 300, "abuse bogus grab");
    wlc_map(t, BLUE);
    struct win* p = wlc_popup(t, 40, 40, 200, 150, false);
    xdg_popup_grab(p->popup, c->seat, 0xdeadbeef);
    wlc_roundtrip(c);
    wlc_map(p, GREEN);
}

static void abuse_grab_after_map(struct wlc* c) {
    struct win* t = wlc_toplevel(c, 400, 300, "abuse late grab");
    wlc_map(t, BLUE);
    struct win* p = wlc_popup(t, 40, 40, 200, 150, false);
    wlc_map(p, GREEN);
    // xdg_popup.grab after the popup is mapped: invalid_grab.
    xdg_popup_grab(p->popup, c->seat, c->last_serial);
}

static void s_grab(struct wlc* c) {
    wlc_phase("mapping grab parent");
    struct win* t = wlc_toplevel(c, 500, 400, "skoll-test grab");
    wlc_map(t, BLUE);

    wlc_phase("nested grabbing popups");
    struct win* p1 = wlc_popup(t, 50, 50, 220, 160, true);
    wlc_map(p1, GREEN);
    struct win* p2 = wlc_popup(p1, 25, 25, 170, 120, true);
    wlc_map(p2, RED);
    struct win* p3 = wlc_popup(p2, 15, 15, 120, 90, true);
    wlc_map(p3, GREY);
    wlc_hold_point(c);

    // Unwind the grab stack top-down, remapping each level as we go, so the compositor has
    // to hand the grab back one layer at a time rather than dropping the whole chain.
    wlc_phase("unwinding the grab stack");
    for (int i = 0; i < 5; i++) {
        wlc_destroy(p3);
        wlc_roundtrip(c);
        p3 = wlc_popup(p2, 15, 15, 120, 90, true);
        wlc_map(p3, GREY);
    }
    wlc_destroy(p3);
    wlc_destroy(p2);
    wlc_destroy(p1);
    wlc_roundtrip(c);

    // A popup that never gets its grab, dismissed by the client rather than the compositor.
    wlc_phase("ungrabbed popup churn");
    for (int i = 0; i < 10; i++) {
        struct win* p = wlc_popup(t, 30, 30, 150, 110, i % 2 == 0);
        wlc_map(p, i % 2 ? GREEN : RED);
        wlc_destroy(p);
        wlc_roundtrip(c);
    }

    wlc_destroy(t);
    wlc_roundtrip(c);

    wlc_abuse(c, "destroy a non-topmost popup", abuse_destroy_middle_popup);
    wlc_abuse(c, "grab with a serial that was never issued", abuse_grab_bogus_serial);
    wlc_abuse(c, "grab after the popup is mapped", abuse_grab_after_map);
}

// --- subsurface -------------------------------------------------------------------------

struct sub {
    struct wl_surface* surface;
    struct wl_subsurface* sub;
};

static struct sub make_sub(struct wlc* c, struct wl_surface* parent, int x, int y, int w, int h, uint32_t argb) {
    struct sub s;
    s.surface = wl_compositor_create_surface(c->compositor);
    s.sub = wl_subcompositor_get_subsurface(c->subcompositor, s.surface, parent);
    wl_subsurface_set_position(s.sub, x, y);
    wl_surface_attach(s.surface, wlc_buffer(c, w, h, argb), 0, 0);
    wl_surface_damage_buffer(s.surface, 0, 0, w, h);
    wl_surface_commit(s.surface);
    return s;
}

static void s_subsurface(struct wlc* c) {
    if (!c->subcompositor)
        wlc_die("no wl_subcompositor");

    wlc_phase("mapping subsurface parent");
    struct win* t = wlc_toplevel(c, 500, 400, "skoll-test subsurface");
    wlc_map(t, BLUE);

    wlc_phase("three levels of subsurface");
    struct sub a = make_sub(c, t->surface, 20, 20, 300, 240, GREEN);
    struct sub b = make_sub(c, a.surface, 20, 20, 200, 160, RED);
    struct sub d = make_sub(c, b.surface, 20, 20, 120, 90, GREY);
    wl_surface_commit(t->surface);
    wlc_roundtrip(c);
    wlc_hold_point(c);

    wlc_phase("sync/desync churn");
    for (int i = 0; i < 20; i++) {
        wl_subsurface_set_sync(a.sub);
        wl_subsurface_set_desync(b.sub);
        wl_subsurface_set_sync(d.sub);
        wl_surface_attach(a.surface, wlc_buffer(c, 300, 240, i % 2 ? GREEN : RED), 0, 0);
        wl_surface_damage_buffer(a.surface, 0, 0, 300, 240);
        wl_surface_commit(a.surface);
        wl_subsurface_set_desync(a.sub);
        wl_subsurface_set_sync(b.sub);
        wl_surface_commit(t->surface);
        wlc_pump(c, 0);
    }

    wlc_phase("restacking");
    for (int i = 0; i < 20; i++) {
        wl_subsurface_place_above(a.sub, t->surface);
        wl_subsurface_place_below(b.sub, a.surface);
        wl_subsurface_place_above(b.sub, a.surface);
        wl_surface_commit(t->surface);
        wlc_pump(c, 0);
    }

    wlc_phase("moving subsurfaces off the parent");
    for (int i = 0; i < 20; i++) {
        wl_subsurface_set_position(a.sub, -400 + i * 40, -300 + i * 30);
        wl_subsurface_set_position(b.sub, 5000, 5000);
        wl_surface_commit(a.surface);
        wl_surface_commit(t->surface);
        wlc_pump(c, 0);
    }
    wl_subsurface_set_position(a.sub, 20, 20);
    wl_subsurface_set_position(b.sub, 20, 20);
    wl_surface_commit(t->surface);
    wlc_roundtrip(c);

    // Destroying the middle wl_surface leaves its child subsurface orphaned but alive.
    // Committing an orphan is legal and must not resurrect it or crash anything.
    wlc_phase("orphaning a subsurface");
    wl_subsurface_destroy(b.sub);
    wl_surface_destroy(b.surface);
    wlc_roundtrip(c);
    wl_surface_commit(d.surface);
    wl_surface_commit(t->surface);
    wlc_roundtrip(c);

    // Now pull the whole toplevel out from under the surviving subsurfaces.
    wlc_phase("destroying the parent with live subsurfaces");
    wlc_destroy(t);
    wlc_roundtrip(c);
    wl_surface_commit(a.surface);
    wl_surface_commit(d.surface);
    wlc_roundtrip(c);

    wl_subsurface_destroy(d.sub);
    wl_surface_destroy(d.surface);
    wl_subsurface_destroy(a.sub);
    wl_surface_destroy(a.surface);
    wlc_roundtrip(c);
}

// --- scale ----------------------------------------------------------------------------

static void frac_preferred(void* data, struct wp_fractional_scale_v1* f, uint32_t scale) {
    (void)f;
    *(uint32_t*)data = scale;
    wlc_log("preferred fractional scale %u/120", scale);
}
static const struct wp_fractional_scale_v1_listener frac_listener = {.preferred_scale = frac_preferred};

static void abuse_bad_buffer_scale(struct wlc* c) {
    struct win* t = wlc_toplevel(c, 400, 300, "abuse buffer scale");
    wlc_map(t, BLUE);
    // 301 is not divisible by 3: wl_surface.invalid_size.
    wl_surface_set_buffer_scale(t->surface, 3);
    wl_surface_attach(t->surface, wlc_buffer(c, 400, 301, RED), 0, 0);
    wl_surface_commit(t->surface);
}

static void abuse_viewport_out_of_bounds(struct wlc* c) {
    if (!c->viewporter)
        return;
    struct win* t = wlc_toplevel(c, 400, 300, "abuse viewport");
    wlc_map(t, BLUE);
    struct wp_viewport* vp = wp_viewporter_get_viewport(c->viewporter, t->surface);
    // A source rectangle larger than the buffer: wp_viewport.out_of_buffer.
    wp_viewport_set_source(
        vp, wl_fixed_from_int(0), wl_fixed_from_int(0), wl_fixed_from_int(9000), wl_fixed_from_int(9000));
    wp_viewport_set_destination(vp, 400, 300);
    wl_surface_attach(t->surface, wlc_buffer(c, 400, 300, RED), 0, 0);
    wl_surface_commit(t->surface);
}

static void s_scale(struct wlc* c) {
    wlc_phase("mapping scale victim");
    struct win* t = wlc_toplevel(c, 400, 300, "skoll-test scale");
    wlc_map(t, BLUE);

    uint32_t preferred = 0;
    struct wp_fractional_scale_v1* frac = NULL;
    if (c->frac_scale) {
        frac = wp_fractional_scale_manager_v1_get_fractional_scale(c->frac_scale, t->surface);
        wp_fractional_scale_v1_add_listener(frac, &frac_listener, &preferred);
        wlc_roundtrip(c);
    }
    wlc_hold_point(c);

    // Integer buffer scales, changed between commits. The buffer has to keep matching the
    // scale or it's invalid_size, so both move together.
    wlc_phase("integer buffer-scale churn");
    for (int i = 0; i < 20; i++) {
        int s = 1 + (i % 3);
        wl_surface_set_buffer_scale(t->surface, s);
        wl_surface_attach(t->surface, wlc_buffer(c, 400 * s, 300 * s, i % 2 ? GREEN : RED), 0, 0);
        wl_surface_damage_buffer(t->surface, 0, 0, 400 * s, 300 * s);
        wl_surface_commit(t->surface);
        wlc_pump(c, 0);
    }
    wl_surface_set_buffer_scale(t->surface, 1);
    wlc_paint(t, BLUE);
    wlc_roundtrip(c);

    // Fractional scale via viewport: a buffer sized for the preferred scale, scaled down to
    // the logical size by wp_viewport. This is the path a real fractional-scale client uses.
    if (c->viewporter) {
        wlc_phase("fractional scale via viewport");
        struct wp_viewport* vp = wp_viewporter_get_viewport(c->viewporter, t->surface);
        for (int i = 0; i < 12; i++) {
            uint32_t num = preferred ? preferred : 120 + i * 15; // 120 = scale 1.0
            int bw = (400 * (int)num + 60) / 120, bh = (300 * (int)num + 60) / 120;
            wl_surface_set_buffer_scale(t->surface, 1);
            wl_surface_attach(t->surface, wlc_buffer(c, bw, bh, GREEN), 0, 0);
            wp_viewport_set_source(
                vp, wl_fixed_from_int(0), wl_fixed_from_int(0), wl_fixed_from_int(bw), wl_fixed_from_int(bh));
            wp_viewport_set_destination(vp, 400, 300);
            wl_surface_damage_buffer(t->surface, 0, 0, bw, bh);
            wl_surface_commit(t->surface);
            wlc_pump(c, 0);
        }
        // Cropping: source rect strictly inside the buffer, stretched back to full size.
        wlc_phase("viewport crop and stretch");
        for (int i = 0; i < 12; i++) {
            wl_surface_attach(t->surface, wlc_buffer(c, 400, 300, RED), 0, 0);
            wp_viewport_set_source(vp,
                                   wl_fixed_from_int(10 + i),
                                   wl_fixed_from_int(10 + i),
                                   wl_fixed_from_int(100),
                                   wl_fixed_from_int(80));
            wp_viewport_set_destination(vp, 400 + i, 300 + i);
            wl_surface_damage_buffer(t->surface, 0, 0, 400, 300);
            wl_surface_commit(t->surface);
            wlc_pump(c, 0);
        }
        wp_viewport_set_source(
            vp, wl_fixed_from_int(-1), wl_fixed_from_int(-1), wl_fixed_from_int(-1), wl_fixed_from_int(-1));
        wp_viewport_set_destination(vp, -1, -1);
        wp_viewport_destroy(vp);
        wlc_paint(t, BLUE);
        wlc_roundtrip(c);
    }

    if (frac)
        wp_fractional_scale_v1_destroy(frac);
    wlc_destroy(t);
    wlc_roundtrip(c);

    wlc_abuse(c, "buffer size not divisible by the buffer scale", abuse_bad_buffer_scale);
    wlc_abuse(c, "viewport source rect outside the buffer", abuse_viewport_out_of_bounds);
}

// --- destroy-parent ---------------------------------------------------------------------

static void abuse_xdg_surface_before_role(struct wlc* c) {
    struct win* t = wlc_toplevel(c, 400, 300, "abuse defunct role");
    wlc_map(t, BLUE);
    // xdg_surface.destroy before xdg_toplevel.destroy: defunct_role_object.
    xdg_surface_destroy(t->xdg_surface);
    t->xdg_surface = NULL;
}

// Tear the toplevel down completely
static void kill_parent(struct win* t) {
    if (t->deco)
        zxdg_toplevel_decoration_v1_destroy(t->deco);
    xdg_toplevel_destroy(t->toplevel);
    xdg_surface_destroy(t->xdg_surface);
    wl_surface_destroy(t->surface);
    free(t);
}

static void s_destroy_parent(struct wlc* c) {
    for (int round = 0; round < 5; round++) {
        wlc_phase("round %d: parent -> popup -> popup", round);
        struct win* t = wlc_toplevel(c, 500, 400, "skoll-test destroy-parent");
        wlc_map(t, BLUE);
        struct win* p1 = wlc_popup(t, 50, 50, 220, 160, true);
        wlc_map(p1, GREEN);
        struct win* p2 = wlc_popup(p1, 25, 25, 170, 120, false);
        wlc_map(p2, RED);
        if (round == 0)
            wlc_hold_point(c);

        wlc_phase("round %d: destroying the parent under a live nested popup", round);
        kill_parent(t);
        wlc_roundtrip(c);

        // The popups are still ours to clean up, topmost first.
        wlc_phase("round %d: cleaning up the orphaned popups", round);
        wlc_destroy(p2);
        wlc_destroy(p1);
        wlc_roundtrip(c);
    }

    // Same shape, but the parent is only unmapped rather than destroyed, then brought back.
    wlc_phase("unmap the parent under live popups, then remap");
    struct win* t = wlc_toplevel(c, 500, 400, "skoll-test destroy-parent unmap");
    wlc_map(t, BLUE);
    struct win* p1 = wlc_popup(t, 50, 50, 220, 160, true);
    wlc_map(p1, GREEN);
    struct win* p2 = wlc_popup(p1, 25, 25, 170, 120, false);
    wlc_map(p2, RED);
    unmap(t);
    wlc_roundtrip(c);
    wlc_destroy(p2);
    wlc_destroy(p1);
    remap(t, BLUE);
    wlc_destroy(t);
    wlc_roundtrip(c);

    // And the reverse order: kill the nested popup's own parent popup first, legally, by
    // destroying the topmost then the middle, while the toplevel stays put.
    wlc_phase("collapsing the popup chain from the top with the parent alive");
    struct win* t2 = wlc_toplevel(c, 500, 400, "skoll-test destroy-parent chain");
    wlc_map(t2, BLUE);
    for (int i = 0; i < 5; i++) {
        struct win* a = wlc_popup(t2, 40, 40, 200, 150, true);
        wlc_map(a, GREEN);
        struct win* b = wlc_popup(a, 20, 20, 150, 110, false);
        wlc_map(b, RED);
        struct win* d = wlc_popup(b, 10, 10, 100, 80, false);
        wlc_map(d, GREY);
        wlc_destroy(d);
        wlc_destroy(b);
        wlc_destroy(a);
        wlc_roundtrip(c);
    }
    wlc_destroy(t2);
    wlc_roundtrip(c);

    wlc_abuse(c, "destroy xdg_surface before its role object", abuse_xdg_surface_before_role);
}

// --- hotplug ----------------------------------------------------------------------------

// Drives output churn over the control socket while surfaces stay mapped. The wl_surface
// enter/leave bookkeeping in wlclient.c is the assertion: a double enter or a leave for an
// output we were never on aborts the run.
static void s_hotplug(struct wlc* c) {
    wlc_phase("mapping windows for output churn");
    struct win* a = wlc_toplevel(c, 400, 300, "skoll-test hotplug-a");
    wlc_map(a, BLUE);
    struct win* b = wlc_toplevel(c, 400, 300, "skoll-test hotplug-b");
    wlc_map(b, GREEN);
    wlc_hold_point(c);

    char snap[8192];
    char names[8][64];
    int n_names = 0;
    if (ipc_snapshot(snap, sizeof snap)) {
        // Output names come out of the snapshot so this works on both the headless
        // (HEADLESS-n) and nested wayland (WL-n) backends without hardcoding either.
        for (const char* p = strstr(snap, "\"outputs\""); p && n_names < 8;) {
            p = strstr(p, "\"name\":\"");
            if (!p)
                break;
            p += 8;
            const char* end = strchr(p, '"');
            if (!end || end - p >= 64)
                break;
            snprintf(names[n_names], sizeof names[0], "%.*s", (int)(end - p), p);
            n_names++;
            p = end;
        }
    }
    if (!n_names) {
        wlc_log("no control socket or no outputs in the snapshot; nothing to toggle");
        wlc_pump(c, 500);
        wlc_destroy(b);
        wlc_destroy(a);
        wlc_roundtrip(c);
        return;
    }
    wlc_log("outputs: %d, first %s", n_names, names[0]);

    char cmd[192];
    for (int cycle = 0; cycle < 4; cycle++) {
        // Never disable the last output; that isn't hotplug, that's a headless compositor.
        for (int i = 1; i < n_names; i++) {
            wlc_phase("cycle %d: disabling %s", cycle, names[i]);
            snprintf(cmd, sizeof cmd, "{\"cmd\":\"output\",\"name\":\"%s\",\"enabled\":false}", names[i]);
            ipc_send(cmd);
            wlc_pump(c, 250);
            wlc_paint(a, RED);
            wlc_paint(b, GREY);

            wlc_phase("cycle %d: re-enabling %s", cycle, names[i]);
            snprintf(cmd, sizeof cmd, "{\"cmd\":\"output\",\"name\":\"%s\",\"enabled\":true}", names[i]);
            ipc_send(cmd);
            wlc_pump(c, 250);
            wlc_paint(a, BLUE);
            wlc_paint(b, GREEN);
        }

        wlc_phase("cycle %d: workspace churn across outputs", cycle);
        for (int ws = 1; ws <= 3; ws++) {
            snprintf(cmd, sizeof cmd, "{\"cmd\":\"workspace\",\"n\":%d}", ws);
            ipc_send(cmd);
            wlc_pump(c, 120);
        }
        ipc_send("{\"cmd\":\"workspace\",\"n\":1}");
        wlc_pump(c, 200);
    }

    if (a->n_entered == 0 && b->n_entered == 0)
        wlc_die("neither surface is on any output after the churn settled");

    wlc_destroy(b);
    wlc_destroy(a);
    wlc_roundtrip(c);
}

// --- evil -------------------------------------------------------------------------------

static void abuse_ack_unknown_serial(struct wlc* c) {
    struct win* t = wlc_toplevel(c, 400, 300, "abuse ack");
    wlc_wait_configure(t);
    // A serial that was never sent in a configure: xdg_surface.invalid_serial.
    xdg_surface_ack_configure(t->xdg_surface, 0x7fffffff);
}

static void abuse_double_ack(struct wlc* c) {
    struct win* t = wlc_toplevel(c, 400, 300, "abuse double ack");
    wlc_map(t, BLUE);
    uint32_t first = t->last_configure_serial;
    xdg_toplevel_set_maximized(t->toplevel);
    wl_surface_commit(t->surface);
    wlc_roundtrip(c);
    // Acking the newer configure retires the older one; going back to it is invalid_serial.
    wlc_ack(t, t->last_configure_serial);
    xdg_surface_ack_configure(t->xdg_surface, first);
}

static void abuse_buffer_before_configure(struct wlc* c) {
    struct win* t = wlc_toplevel(c, 400, 300, "abuse unconfigured");
    // Attach before the first configure has been acked: xdg_surface.unconfigured_buffer.
    wl_surface_attach(t->surface, wlc_buffer(c, 400, 300, RED), 0, 0);
    wl_surface_commit(t->surface);
}

static void abuse_zero_window_geometry(struct wlc* c) {
    struct win* t = wlc_toplevel(c, 400, 300, "abuse geometry");
    wlc_map(t, BLUE);
    // Zero width/height window geometry: xdg_surface.invalid_size.
    xdg_surface_set_window_geometry(t->xdg_surface, 0, 0, 0, 0);
    wl_surface_commit(t->surface);
}

static void s_evil(struct wlc* c) {
    wlc_phase("mapping the racer");
    struct win* t = wlc_toplevel(c, 400, 300, "skoll-test evil");
    wlc_map(t, BLUE);
    wlc_hold_point(c);

    // Let configures pile up unacked, then ack a *stale* one. Acking the second-newest
    // serial is legal while it is still pending, and leaves the newest one outstanding —
    // the race a slow real client hits. Acking a serial that an earlier ack already
    // superseded is NOT legal (it's invalid_serial), hence the monotonic guard; the
    // illegal version lives in abuse_double_ack below.
    wlc_phase("acking stale serials while configures pile up");
    uint32_t acked_up_to = t->last_configure_serial;
    for (int i = 0; i < 40; i++) {
        xdg_toplevel_set_maximized(t->toplevel);
        wl_surface_commit(t->surface);
        xdg_toplevel_unset_maximized(t->toplevel);
        wl_surface_commit(t->surface);
        wl_display_flush(c->display);
        wlc_pump(c, 5); // give the configures a moment to arrive, but never block
        uint32_t stale = t->prev_configure_serial;
        if (stale > acked_up_to && stale != t->last_configure_serial) {
            xdg_surface_ack_configure(t->xdg_surface, stale);
            acked_up_to = stale;
            t->acked = true;
        }
        // Several commits between configures, none of them acked.
        wlc_paint_noack(t, i % 2 ? RED : GREEN);
        wlc_paint_noack(t, GREY);
        wlc_paint_noack(t, BLUE);
    }
    wlc_roundtrip(c);
    if (t->last_configure_serial > acked_up_to)
        wlc_ack(t, t->last_configure_serial);
    wlc_paint(t, BLUE);
    wlc_roundtrip(c);

    // Resize on every frame callback, with a buffer that contradicts the last configure.
    wlc_phase("self-resizing on every frame");
    for (int i = 0; i < 60; i++) {
        int w = 200 + (i * 37) % 600, h = 150 + (i * 53) % 400;
        xdg_surface_set_window_geometry(t->xdg_surface, 0, 0, w, h);
        t->width = w;
        t->height = h;
        wlc_paint_size(t, i % 2 ? GREEN : RED, w, h);
        wlc_pump(c, 0);
    }
    wlc_roundtrip(c);

    // Unmap with a null buffer and bring it straight back, repeatedly. The compositor has
    // to fully retract the view each time or the tiling tree grows phantom leaves.
    wlc_phase("null-buffer unmap/remap churn");
    for (int i = 0; i < 15; i++) {
        unmap(t);
        wlc_roundtrip(c);
        remap(t, i % 2 ? GREEN : BLUE);
    }

    // Toggle floating between unmaps, so the view crosses the tiling/floating boundary
    // while it's being torn down and rebuilt.
    wlc_phase("float/tile churn across unmaps");
    for (int i = 0; i < 10; i++) {
        ipc_send("{\"cmd\":\"dispatch\",\"action\":\"float-focused-window\"}");
        wlc_pump(c, 40);
        unmap(t);
        wlc_roundtrip(c);
        remap(t, RED);
    }
    wlc_destroy(t);
    wlc_roundtrip(c);

    // Destroy and recreate the whole role object as fast as the socket allows.
    wlc_phase("destroy/recreate the toplevel in a tight loop");
    for (int i = 0; i < 40; i++) {
        struct win* w = wlc_toplevel(c, 300 + i, 200 + i, "skoll-test evil churn");
        wlc_map(w, i % 2 ? RED : GREEN);
        if (i % 3 == 0) {
            struct win* p = wlc_popup(w, 20, 20, 120, 90, true);
            wl_surface_commit(p->surface);
            // Destroy the popup before it was ever configured or painted.
            wlc_destroy(p);
        }
        wlc_destroy(w);
    }
    wlc_roundtrip(c);

    // Create surfaces and drop them without ever committing, then flush all at once.
    wlc_phase("create and abandon surfaces without committing");
    for (int i = 0; i < 40; i++) {
        struct wl_surface* s = wl_compositor_create_surface(c->compositor);
        struct xdg_surface* xs = xdg_wm_base_get_xdg_surface(c->wm_base, s);
        struct xdg_toplevel* tl = xdg_surface_get_toplevel(xs);
        xdg_toplevel_destroy(tl);
        xdg_surface_destroy(xs);
        wl_surface_destroy(s);
    }
    wlc_roundtrip(c);

    wlc_abuse(c, "ack a serial that was never sent", abuse_ack_unknown_serial);
    wlc_abuse(c, "ack a serial an earlier ack already retired", abuse_double_ack);
    wlc_abuse(c, "attach a buffer before the first configure", abuse_buffer_before_configure);
    wlc_abuse(c, "zero-sized window geometry", abuse_zero_window_geometry);
}

// --- table ------------------------------------------------------------------------------

// --- workspace ------------------------------------------------------------------------
//
// ext-workspace-v1: what a bar binds to list workspaces and click one to switch. The oracle
// runs both ways — the protocol's view has to agree with the control socket, an `activate`
// request has to actually move the compositor, and a switch made behind the protocol's back
// (over the socket, as a keybind would) has to come back out as a state event.

#define WS_MAX_TEST 40

static struct ws_entry {
    struct ext_workspace_handle_v1* handle;
    char name[32];
    uint32_t state;
    uint32_t caps;
    bool removed;
} ws_list[WS_MAX_TEST];

static struct ext_workspace_manager_v1* ws_manager;
static int n_ws;
static int ws_groups;
static int ws_dones;

static struct ws_entry* ws_of(struct ext_workspace_handle_v1* h) {
    for (int i = 0; i < n_ws; i++)
        if (ws_list[i].handle == h)
            return &ws_list[i];
    wlc_die("state for an ext_workspace_handle_v1 we were never told about");
    return NULL;
}

static struct ws_entry* ws_named(const char* name) {
    for (int i = 0; i < n_ws; i++)
        if (!ws_list[i].removed && !strcmp(ws_list[i].name, name))
            return &ws_list[i];
    return NULL;
}

static void ws_h_id(void* d, struct ext_workspace_handle_v1* h, const char* id) {
    (void)d;
    (void)h;
    (void)id;
}
static void ws_h_name(void* d, struct ext_workspace_handle_v1* h, const char* name) {
    (void)d;
    snprintf(ws_of(h)->name, sizeof ws_list[0].name, "%s", name);
}
static void ws_h_coordinates(void* d, struct ext_workspace_handle_v1* h, struct wl_array* coords) {
    (void)d;
    (void)h;
    (void)coords;
}
static void ws_h_state(void* d, struct ext_workspace_handle_v1* h, uint32_t state) {
    (void)d;
    struct ws_entry* e = ws_of(h);
    e->state = state;
    wlc_log("workspace %s state=%u", e->name, state);
}
static void ws_h_capabilities(void* d, struct ext_workspace_handle_v1* h, uint32_t caps) {
    (void)d;
    ws_of(h)->caps = caps;
}
static void ws_h_removed(void* d, struct ext_workspace_handle_v1* h) {
    (void)d;
    ws_of(h)->removed = true;
}
static const struct ext_workspace_handle_v1_listener ws_handle_listener = {
    .id = ws_h_id,
    .name = ws_h_name,
    .coordinates = ws_h_coordinates,
    .state = ws_h_state,
    .capabilities = ws_h_capabilities,
    .removed = ws_h_removed,
};

static uint32_t ws_group_caps;
static void ws_g_capabilities(void* d, struct ext_workspace_group_handle_v1* g, uint32_t caps) {
    (void)d;
    (void)g;
    ws_group_caps = caps;
    wlc_log("workspace group caps=%u", caps);
}
static void ws_g_output_enter(void* d, struct ext_workspace_group_handle_v1* g, struct wl_output* o) {
    (void)d;
    (void)g;
    (void)o;
}
static void ws_g_output_leave(void* d, struct ext_workspace_group_handle_v1* g, struct wl_output* o) {
    (void)d;
    (void)g;
    (void)o;
}
static void ws_g_enter(void* d, struct ext_workspace_group_handle_v1* g, struct ext_workspace_handle_v1* w) {
    (void)d;
    (void)g;
    (void)w;
}
static void ws_g_leave(void* d, struct ext_workspace_group_handle_v1* g, struct ext_workspace_handle_v1* w) {
    (void)d;
    (void)g;
    (void)w;
}
static void ws_g_removed(void* d, struct ext_workspace_group_handle_v1* g) {
    (void)d;
    (void)g;
    ws_groups--;
}
static const struct ext_workspace_group_handle_v1_listener ws_group_listener = {
    .capabilities = ws_g_capabilities,
    .output_enter = ws_g_output_enter,
    .output_leave = ws_g_output_leave,
    .workspace_enter = ws_g_enter,
    .workspace_leave = ws_g_leave,
    .removed = ws_g_removed,
};

static void ws_m_group(void* d, struct ext_workspace_manager_v1* m, struct ext_workspace_group_handle_v1* g) {
    (void)d;
    (void)m;
    ws_groups++;
    ext_workspace_group_handle_v1_add_listener(g, &ws_group_listener, NULL);
}
static void ws_m_workspace(void* d, struct ext_workspace_manager_v1* m, struct ext_workspace_handle_v1* w) {
    (void)d;
    (void)m;
    if (n_ws == WS_MAX_TEST)
        wlc_die("more than %d workspaces advertised", WS_MAX_TEST);
    ws_list[n_ws++] = (struct ws_entry){.handle = w};
    ext_workspace_handle_v1_add_listener(w, &ws_handle_listener, NULL);
}
static void ws_m_done(void* d, struct ext_workspace_manager_v1* m) {
    (void)d;
    (void)m;
    ws_dones++;
}
static void ws_m_finished(void* d, struct ext_workspace_manager_v1* m) {
    (void)d;
    (void)m;
    wlc_die("compositor sent finished without being asked to stop");
}
static const struct ext_workspace_manager_v1_listener ws_manager_listener = {
    .workspace_group = ws_m_group,
    .workspace = ws_m_workspace,
    .done = ws_m_done,
    .finished = ws_m_finished,
};

static void ws_registry_global(void* d, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    (void)d;
    (void)ver;
    if (strcmp(iface, ext_workspace_manager_v1_interface.name))
        return;
    ws_manager = wl_registry_bind(reg, name, &ext_workspace_manager_v1_interface, 1);
    // The handles and their initial state follow immediately on bind, so the listener has
    // to go on here rather than after the roundtrip that would already have drained them.
    ext_workspace_manager_v1_add_listener(ws_manager, &ws_manager_listener, NULL);
}
static void ws_registry_remove(void* d, struct wl_registry* reg, uint32_t name) {
    (void)d;
    (void)reg;
    (void)name;
}
static const struct wl_registry_listener ws_registry_listener = {
    .global = ws_registry_global,
    .global_remove = ws_registry_remove,
};

// The compositor's own idea of the active workspace, as a bar would read it off the socket.
static int ws_ipc_active(void) {
    char snap[8192];
    if (!ipc_snapshot(snap, sizeof snap))
        return 0;
    const char* p = strstr(snap, "\"workspaces\":{\"active\":");
    return p ? atoi(p + 23) : 0;
}

static const char* ws_want_active;
static bool ws_is_active(void* arg) {
    (void)arg;
    struct ws_entry* e = ws_named(ws_want_active);
    return e && (e->state & EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE);
}

static void s_workspace(struct wlc* c) {
    ws_manager = NULL;
    n_ws = ws_groups = ws_dones = 0;
    ws_group_caps = 0;

    wlc_phase("binding ext_workspace_manager_v1");
    struct wl_registry* reg = wl_display_get_registry(c->display);
    wl_registry_add_listener(reg, &ws_registry_listener, NULL);
    wlc_roundtrip(c); // globals, and the bind above
    if (!ws_manager)
        wlc_die("compositor does not advertise ext_workspace_manager_v1");
    wlc_roundtrip(c); // the workspaces, their state, and the closing done

    if (!ws_dones)
        wlc_die("no done event after the initial workspace burst");
    if (n_ws < 3)
        wlc_die("expected at least 3 workspaces, got %d", n_ws);
    if (ws_groups < 1)
        wlc_die("workspaces advertised with no workspace group");
    if (ws_group_caps & EXT_WORKSPACE_GROUP_HANDLE_V1_GROUP_CAPABILITIES_CREATE_WORKSPACE)
        wlc_die("group claims create_workspace; the set is fixed at `workspaces = N`");

    // A bar needs a name to render and the activate cap to be clickable at all.
    int active_seen = 0;
    for (int i = 0; i < n_ws; i++) {
        char want[32];
        snprintf(want, sizeof want, "%d", i + 1);
        if (strcmp(ws_list[i].name, want))
            wlc_die("workspace %d is named \"%s\", expected \"%s\"", i, ws_list[i].name, want);
        if (!(ws_list[i].caps & EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_ACTIVATE))
            wlc_die("workspace %s can't be activated; a bar could not click it", ws_list[i].name);
        if (ws_list[i].state & EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE)
            active_seen++;
    }
    if (!active_seen)
        wlc_die("no workspace is active");
    wlc_log("%d workspaces, %d group(s), %d active", n_ws, ws_groups, active_seen);

    // An empty workspace nobody is on is hidden, so a bar lists only the ones worth drawing.
    // Nothing of ours is mapped yet, so everything but the shown ones should be hidden.
    int hidden = 0;
    for (int i = 0; i < n_ws; i++) {
        bool is_hidden = ws_list[i].state & EXT_WORKSPACE_HANDLE_V1_STATE_HIDDEN;
        if (is_hidden && (ws_list[i].state & EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE))
            wlc_die("workspace %s is active and hidden at once", ws_list[i].name);
        hidden += is_hidden;
    }
    if (n_ws > active_seen && !hidden)
        wlc_die("%d workspaces, %d shown, none hidden — a bar would list every empty one", n_ws, active_seen);
    wlc_log("%d hidden", hidden);

    // A window so the switch has something to lay out and the tiling path runs too.
    struct win* w = wlc_toplevel(c, 400, 300, "skoll-test workspace");
    wlc_map(w, BLUE);
    wlc_hold_point(c);

    // Client -> compositor: this is the click.
    wlc_phase("activating workspace 3");
    ext_workspace_handle_v1_activate(ws_named("3")->handle);
    ext_workspace_manager_v1_commit(ws_manager);
    ws_want_active = "3";
    wlc_until(c, ws_is_active, NULL);
    if (ws_ipc_active() != 3)
        wlc_die("protocol says workspace 3 is active, the control socket says %d", ws_ipc_active());
    // Our toplevel is still on workspace 1. Holding a window is enough to stay listed, even
    // once no screen is showing it — occupancy, not visibility, is what `hidden` tracks.
    if (ws_named("1")->state & EXT_WORKSPACE_HANDLE_V1_STATE_HIDDEN)
        wlc_die("workspace 1 is hidden with a mapped window on it");

    // Compositor -> client: the same switch made the way a keybind makes it.
    wlc_phase("switching back to workspace 1 over the control socket");
    ipc_send("{\"cmd\":\"workspace\",\"n\":1}");
    ws_want_active = "1";
    wlc_until(c, ws_is_active, NULL);
    if (ws_ipc_active() != 1)
        wlc_die("protocol says workspace 1 is active, the control socket says %d", ws_ipc_active());

    // One workspace is shown per screen, so the count can't drift as they're switched —
    // a workspace that never has its active bit cleared would show up here.
    int still_active = 0;
    for (int i = 0; i < n_ws; i++)
        if (ws_list[i].state & EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE)
            still_active++;
    if (still_active != active_seen)
        wlc_die("%d workspaces active after switching, %d before", still_active, active_seen);

    // Requests we never advertise a capability for must be ignored, not fatal.
    wlc_phase("sending requests the compositor has no capability for");
    ext_workspace_handle_v1_deactivate(ws_named("1")->handle);
    ext_workspace_handle_v1_remove(ws_named("2")->handle);
    ext_workspace_manager_v1_commit(ws_manager);
    wlc_pump(c, 300);
    if (!ws_named("2"))
        wlc_die("workspace 2 was removed despite no remove capability");

    wlc_destroy(w);
    wlc_roundtrip(c);
}

// --- foreign ----------------------------------------------------------------------------
//
// xdg-foreign: one client exports a toplevel handle, another imports it and declares its own
// window a child. This is how a portal's file chooser is parented to the app that opened it.
// The oracle is not "the global exists" — it is that the parent relationship reaches the
// compositor's window rules, which float anything with a parent. Read back over the control
// socket, since a client cannot see its own tiling state.

static struct zxdg_exporter_v2* fe_exporter;
static struct zxdg_importer_v2* fe_importer;
static struct zxdg_exporter_v1* fe_exporter_v1;
static struct zxdg_importer_v1* fe_importer_v1;
static char fe_handle[256];

static void fe_handle_cb(void* d, struct zxdg_exported_v2* e, const char* handle) {
    (void)d;
    (void)e;
    snprintf(fe_handle, sizeof fe_handle, "%s", handle);
    wlc_log("exported handle: %s", handle);
}
static const struct zxdg_exported_v2_listener fe_exported_listener = {.handle = fe_handle_cb};

static void fe_destroyed(void* d, struct zxdg_imported_v2* i) {
    (void)d;
    (void)i;
    wlc_log("imported handle was revoked");
}
static const struct zxdg_imported_v2_listener fe_imported_listener = {.destroyed = fe_destroyed};

static void fe_registry_global(void* d, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    (void)d;
    (void)ver;
    if (!strcmp(iface, zxdg_exporter_v2_interface.name))
        fe_exporter = wl_registry_bind(reg, name, &zxdg_exporter_v2_interface, 1);
    else if (!strcmp(iface, zxdg_importer_v2_interface.name))
        fe_importer = wl_registry_bind(reg, name, &zxdg_importer_v2_interface, 1);
    else if (!strcmp(iface, zxdg_exporter_v1_interface.name))
        fe_exporter_v1 = wl_registry_bind(reg, name, &zxdg_exporter_v1_interface, 1);
    else if (!strcmp(iface, zxdg_importer_v1_interface.name))
        fe_importer_v1 = wl_registry_bind(reg, name, &zxdg_importer_v1_interface, 1);
}
static void fe_registry_remove(void* d, struct wl_registry* reg, uint32_t name) {
    (void)d;
    (void)reg;
    (void)name;
}
static const struct wl_registry_listener fe_registry_listener = {
    .global = fe_registry_global,
    .global_remove = fe_registry_remove,
};

static bool fe_have_handle(void* arg) {
    (void)arg;
    return fe_handle[0] != 0;
}

// Is the window with this title floating, per the compositor's own state feed?
static bool fe_is_floating(const char* title) {
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no control socket; cannot tell whether the child floated");
    const char* p = strstr(snap, title);
    if (!p)
        wlc_die("window \"%s\" is not in the state snapshot", title);
    // Fields run appId, title, workspace, floating: read the first `floating` after the title.
    const char* f = strstr(p, "\"floating\":");
    return f && !strncmp(f + 11, "true", 4);
}

static void s_foreign(struct wlc* c) {
    fe_exporter = NULL;
    fe_importer = NULL;
    fe_exporter_v1 = NULL;
    fe_importer_v1 = NULL;
    fe_handle[0] = 0;

    wlc_phase("binding xdg-foreign");
    struct wl_registry* reg = wl_display_get_registry(c->display);
    wl_registry_add_listener(reg, &fe_registry_listener, NULL);
    wlc_roundtrip(c);
    if (!fe_exporter || !fe_importer)
        wlc_die("compositor does not advertise zxdg_exporter_v2 / zxdg_importer_v2");
    if (!fe_exporter_v1 || !fe_importer_v1)
        wlc_die("compositor does not advertise the v1 pair (toolkits still bind it)");

    // The parent has to be mapped before it can be exported: wlroots drops a set_parent
    // against a surface that has no role yet, and the whole point here is the parent link.
    wlc_phase("mapping the exporting toplevel");
    struct win* parent = wlc_toplevel(c, 600, 400, "skoll-test foreign-parent");
    wlc_map(parent, BLUE);

    wlc_phase("exporting it");
    struct zxdg_exported_v2* exported = zxdg_exporter_v2_export_toplevel(fe_exporter, parent->surface);
    zxdg_exported_v2_add_listener(exported, &fe_exported_listener, NULL);
    wlc_until(c, fe_have_handle, NULL);

    wlc_phase("importing the handle and parenting a second toplevel to it");
    struct zxdg_imported_v2* imported = zxdg_importer_v2_import_toplevel(fe_importer, fe_handle);
    zxdg_imported_v2_add_listener(imported, &fe_imported_listener, NULL);

    // set_parent_of before the child's first buffer: window rules run when it maps, and a
    // parent arriving afterwards would not retroactively float it.
    struct win* child = wlc_toplevel(c, 300, 200, "skoll-test foreign-child");
    zxdg_imported_v2_set_parent_of(imported, child->surface);
    wlc_roundtrip(c);
    wlc_map(child, GREEN);
    wlc_roundtrip(c);
    wlc_hold_point(c);

    if (!fe_is_floating("skoll-test foreign-child"))
        wlc_die("the imported child tiled; the parent link never reached the window rules");
    // Control: the same client, same app_id, no parent — proves the float above came from
    // xdg-foreign and not from some blanket rule about this test's windows.
    if (fe_is_floating("skoll-test foreign-parent"))
        wlc_die("the exporting parent floated too; the float is not coming from the parent link");
    wlc_log("child floated, parent tiled");

    // Revoking the export must not take the child or the compositor with it.
    wlc_phase("destroying the export under a live import");
    zxdg_exported_v2_destroy(exported);
    wlc_roundtrip(c);
    wlc_pump(c, 200);

    zxdg_imported_v2_destroy(imported);
    wlc_destroy(child);
    wlc_destroy(parent);
    wlc_roundtrip(c);
}

// --- dialog -----------------------------------------------------------------------------
//
// xdg-dialog-v1. The dialog hint alone changes nothing — the protocol has no effect without
// a parent toplevel, and a parented window already floats. `modal` is the new information:
// focus must not leave a modal dialog for its parent. The oracle is the compositor's own
// activeWindow, driven by asking it to cycle focus over the control socket, and the control
// is unset_modal on the same window — one bit, everything else held still.

static struct xdg_wm_dialog_v1* fd_wm_dialog;

static void fd_registry_global(void* d, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    (void)d;
    (void)ver;
    if (!strcmp(iface, xdg_wm_dialog_v1_interface.name))
        fd_wm_dialog = wl_registry_bind(reg, name, &xdg_wm_dialog_v1_interface, 1);
}
static void fd_registry_remove(void* d, struct wl_registry* reg, uint32_t name) {
    (void)d;
    (void)reg;
    (void)name;
}
static const struct wl_registry_listener fd_registry_listener = {
    .global = fd_registry_global,
    .global_remove = fd_registry_remove,
};

// The focused window's title, per the compositor. Empty when nothing is focused.
static void fd_active_title(char* out, size_t n) {
    char snap[16384];
    out[0] = 0;
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no control socket; cannot tell what is focused");
    const char* p = strstr(snap, "\"activeWindow\":");
    if (!p)
        return;
    const char* t = strstr(p, "\"title\":\"");
    if (!t)
        return; // activeWindow: null
    t += 9;
    const char* end = strchr(t, '"');
    if (!end || (size_t)(end - t) >= n)
        return;
    snprintf(out, n, "%.*s", (int)(end - t), t);
}

// Index of a window title in the control socket's `windows` array, which is published in
// stacking order (bottom first). -1 when it isn't listed.
static int fd_stack_index(const char* snap, const char* title) {
    const char* w = strstr(snap, "\"windows\":[");
    const char* end = w ? strstr(w, "\"activeWindow\"") : NULL;
    if (!w || !end)
        return -1;
    char pat[256];
    snprintf(pat, sizeof pat, "\"title\":\"%s\"", title);
    int idx = 0;
    for (const char* p = w; (p = strstr(p, "\"title\":\"")) && p < end; p++, idx++)
        if (!strncmp(p, pat, strlen(pat)))
            return idx;
    return -1;
}

static void s_dialog(struct wlc* c) {
    fd_wm_dialog = NULL;

    wlc_phase("binding xdg_wm_dialog_v1");
    struct wl_registry* reg = wl_display_get_registry(c->display);
    wl_registry_add_listener(reg, &fd_registry_listener, NULL);
    wlc_roundtrip(c);
    if (!fd_wm_dialog)
        wlc_die("compositor does not advertise xdg_wm_dialog_v1");

    // The parent must be mapped before set_parent: wlroots drops a parent that has no role yet.
    wlc_phase("mapping the parent");
    struct win* parent = wlc_toplevel(c, 600, 400, "skoll-test dialog-parent");
    wlc_map(parent, BLUE);

    wlc_phase("mapping a modal dialog on it");
    struct win* dlg = wlc_toplevel(c, 300, 200, "skoll-test dialog-modal");
    xdg_toplevel_set_parent(dlg->toplevel, parent->toplevel);
    struct xdg_dialog_v1* dialog = xdg_wm_dialog_v1_get_xdg_dialog(fd_wm_dialog, dlg->toplevel);
    xdg_dialog_v1_set_modal(dialog);
    wlc_map(dlg, GREEN);
    wlc_roundtrip(c);

    char title[256];
    fd_active_title(title, sizeof title);
    if (strcmp(title, "skoll-test dialog-modal"))
        wlc_die("the modal dialog did not take focus when it mapped (focused: \"%s\")", title);

    // Cycling focus must never land on the parent while the dialog is modal. Twice: with two
    // windows a single cycle could sit still for the wrong reason.
    wlc_phase("cycling focus with the dialog modal");
    for (int i = 0; i < 4; i++) {
        ipc_send("{\"cmd\":\"dispatch\",\"action\":\"focus-next-window\"}");
        wlc_pump(c, 150);
        fd_active_title(title, sizeof title);
        if (strcmp(title, "skoll-test dialog-modal"))
            wlc_die("focus reached \"%s\" on cycle %d; a modal dialog must hold it", title, i);
    }

    // Same two windows, same stacking — drop only the modal bit and focus must move again.
    wlc_phase("unsetting modal; focus must reach the parent now");
    xdg_dialog_v1_unset_modal(dialog);
    wlc_roundtrip(c);
    bool reached_parent = false;
    for (int i = 0; i < 4 && !reached_parent; i++) {
        ipc_send("{\"cmd\":\"dispatch\",\"action\":\"focus-next-window\"}");
        wlc_pump(c, 150);
        fd_active_title(title, sizeof title);
        reached_parent = !strcmp(title, "skoll-test dialog-parent");
    }
    if (!reached_parent)
        wlc_die("focus never reached the parent after unset_modal; the test proves nothing");
    wlc_log("modal held focus, unset_modal released it");

    // A dialog must never fall behind the window that spawned it, not even when the parent is
    // the one being focused. Float the parent first: only floats restack.
    wlc_phase("focusing a floating parent must not bury its dialog");
    ipc_send("{\"cmd\":\"dispatch\",\"action\":\"float-focused-window\"}"); // the parent is focused here
    wlc_pump(c, 150);
    for (int i = 0; i < 4; i++) {
        ipc_send("{\"cmd\":\"dispatch\",\"action\":\"focus-next-window\"}");
        wlc_pump(c, 150);
        fd_active_title(title, sizeof title);
        if (!strcmp(title, "skoll-test dialog-parent"))
            break;
    }
    if (strcmp(title, "skoll-test dialog-parent"))
        wlc_die("focus never came back to the floating parent (focused: \"%s\")", title);
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no control socket; cannot tell how the windows are stacked");
    const int parent_at = fd_stack_index(snap, "skoll-test dialog-parent");
    const int dialog_at = fd_stack_index(snap, "skoll-test dialog-modal");
    if (parent_at < 0 || dialog_at < 0)
        wlc_die("both windows must be listed (parent %d, dialog %d)", parent_at, dialog_at);
    if (dialog_at < parent_at)
        wlc_die("the parent was raised over its dialog (parent %d, dialog %d)", parent_at, dialog_at);
    wlc_log("the dialog stayed above its parent");

    wlc_hold_point(c);

    // Destroying the dialog object must unapply the hint, not strand focus.
    xdg_dialog_v1_destroy(dialog);
    wlc_roundtrip(c);
    wlc_destroy(dlg);
    wlc_destroy(parent);
    wlc_roundtrip(c);
}

// --- icon -------------------------------------------------------------------------------
//
// xdg-toplevel-icon-v1. skoll keeps the icon *name* — an XDG icon-theme name, the thing a
// bar can actually resolve — and publishes it on the control socket. Pixel buffers are
// dropped, so this checks the name round-trips, that a buffer-only icon reports no name
// rather than a stale one, and that unsetting clears it.

static struct xdg_toplevel_icon_manager_v1* fi_manager;

static void fi_registry_global(void* d, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    (void)d;
    (void)ver;
    if (!strcmp(iface, xdg_toplevel_icon_manager_v1_interface.name))
        fi_manager = wl_registry_bind(reg, name, &xdg_toplevel_icon_manager_v1_interface, 1);
}
static void fi_registry_remove(void* d, struct wl_registry* reg, uint32_t name) {
    (void)d;
    (void)reg;
    (void)name;
}
static const struct wl_registry_listener fi_registry_listener = {
    .global = fi_registry_global,
    .global_remove = fi_registry_remove,
};

// The `icon` the compositor publishes for the window with this title.
static void fi_icon_of(const char* title, char* out, size_t n) {
    char snap[16384];
    out[0] = 0;
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no control socket; cannot read the published icon");
    const char* p = strstr(snap, title);
    if (!p)
        wlc_die("window \"%s\" is not in the state snapshot", title);
    const char* i = strstr(p, "\"icon\":\"");
    if (!i)
        wlc_die("no icon field in the snapshot; the feed never grew one");
    i += 8;
    const char* end = strchr(i, '"');
    if (!end || (size_t)(end - i) >= n)
        return;
    snprintf(out, n, "%.*s", (int)(end - i), i);
}

static void s_icon(struct wlc* c) {
    fi_manager = NULL;

    wlc_phase("binding xdg_toplevel_icon_manager_v1");
    struct wl_registry* reg = wl_display_get_registry(c->display);
    wl_registry_add_listener(reg, &fi_registry_listener, NULL);
    wlc_roundtrip(c);
    if (!fi_manager)
        wlc_die("compositor does not advertise xdg_toplevel_icon_manager_v1");

    struct win* w = wlc_toplevel(c, 400, 300, "skoll-test icon-window");
    wlc_map(w, BLUE);

    char icon[256];
    fi_icon_of("skoll-test icon-window", icon, sizeof icon);
    if (icon[0])
        wlc_die("a window that set no icon reports \"%s\"", icon);

    // Nothing in the protocol says the icon has to wait for the window to map, and a toolkit
    // that sets it up front is doing the normal thing.
    wlc_phase("setting an icon before the window maps");
    struct win* early = wlc_toplevel(c, 300, 200, "skoll-test icon-early");
    struct xdg_toplevel_icon_v1* early_icon = xdg_toplevel_icon_manager_v1_create_icon(fi_manager);
    xdg_toplevel_icon_v1_set_name(early_icon, "web-browser");
    xdg_toplevel_icon_manager_v1_set_icon(fi_manager, early->toplevel, early_icon);
    wlc_map(early, GREEN);
    wlc_pump(c, 150);
    fi_icon_of("skoll-test icon-early", icon, sizeof icon);
    if (strcmp(icon, "web-browser"))
        wlc_die("icon set before map did not reach the feed (got \"%s\")", icon);
    xdg_toplevel_icon_v1_destroy(early_icon);
    wlc_destroy(early);
    wlc_roundtrip(c);

    wlc_phase("setting an icon name");
    struct xdg_toplevel_icon_v1* named = xdg_toplevel_icon_manager_v1_create_icon(fi_manager);
    xdg_toplevel_icon_v1_set_name(named, "text-editor");
    xdg_toplevel_icon_manager_v1_set_icon(fi_manager, w->toplevel, named);
    wlc_roundtrip(c);
    wlc_pump(c, 150);
    fi_icon_of("skoll-test icon-window", icon, sizeof icon);
    if (strcmp(icon, "text-editor"))
        wlc_die("icon name did not reach the feed (got \"%s\")", icon);

    // An icon carrying only pixels has no name to publish. Reporting the previous name here
    // would be worse than reporting none — the bar would draw the wrong app.
    wlc_phase("replacing it with a buffer-only icon");
    struct xdg_toplevel_icon_v1* pixels = xdg_toplevel_icon_manager_v1_create_icon(fi_manager);
    struct wl_buffer* buf = wlc_buffer(c, 64, 64, GREEN);
    xdg_toplevel_icon_v1_add_buffer(pixels, buf, 1);
    xdg_toplevel_icon_manager_v1_set_icon(fi_manager, w->toplevel, pixels);
    wlc_roundtrip(c);
    wlc_pump(c, 150);
    fi_icon_of("skoll-test icon-window", icon, sizeof icon);
    if (icon[0])
        wlc_die("buffer-only icon left \"%s\" published; a stale name is a wrong icon", icon);

    wlc_phase("unsetting the icon");
    xdg_toplevel_icon_manager_v1_set_icon(fi_manager, w->toplevel, NULL);
    wlc_roundtrip(c);
    wlc_pump(c, 150);
    fi_icon_of("skoll-test icon-window", icon, sizeof icon);
    if (icon[0])
        wlc_die("icon survived being unset: \"%s\"", icon);
    wlc_log("name published, buffer-only and unset both cleared");

    wlc_hold_point(c);

    // The icon objects outlive the toplevel here on purpose: destroying them after the
    // window is the ordering a client shutting down produces.
    wlc_destroy(w);
    wlc_roundtrip(c);
    xdg_toplevel_icon_v1_destroy(named);
    xdg_toplevel_icon_v1_destroy(pixels);
    wl_buffer_destroy(buf);
    wlc_roundtrip(c);
}

// --- toplevel-drag --------------------------------------------------------------------

static struct xdg_toplevel_drag_manager_v1* td_manager;

static void td_registry_global(void* d, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    (void)d;
    (void)ver;
    if (!strcmp(iface, xdg_toplevel_drag_manager_v1_interface.name))
        td_manager = wl_registry_bind(reg, name, &xdg_toplevel_drag_manager_v1_interface, 1);
}
static void td_registry_remove(void* d, struct wl_registry* reg, uint32_t name) {
    (void)d;
    (void)reg;
    (void)name;
}
static const struct wl_registry_listener td_registry_listener = {
    .global = td_registry_global,
    .global_remove = td_registry_remove,
};

// Drag focus, i.e. which of our surfaces the compositor considers the drop target. The drag
// is our own, so we receive our own dnd events and can see the target it picks.
static struct wl_surface* td_dnd_surface;

static void td_dd_offer(void* d, struct wl_data_device* dd, struct wl_data_offer* o) {
    (void)d;
    (void)dd;
    (void)o;
}
static struct wl_data_offer* td_offer;

static void td_dd_enter(void* d,
                        struct wl_data_device* dd,
                        uint32_t serial,
                        struct wl_surface* s,
                        wl_fixed_t x,
                        wl_fixed_t y,
                        struct wl_data_offer* o) {
    (void)d;
    (void)dd;
    (void)x;
    (void)y;
    td_dnd_surface = s;
    td_offer = o;
    // Accepting, and then never finishing, is what leaves the drop pending — so the seat drag
    // outlives the button release. That is the window in which a client destroys its
    // xdg_toplevel_drag object, and the compositor still has to put the window back.
    if (o) {
        wl_data_offer_accept(o, serial, "text/plain");
        if (wl_data_offer_get_version(o) >= 3)
            wl_data_offer_set_actions(
                o, WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE, WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE);
    }
}
static void td_dd_leave(void* d, struct wl_data_device* dd) {
    (void)d;
    (void)dd;
    td_dnd_surface = NULL;
}
static void td_dd_motion(void* d, struct wl_data_device* dd, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)d;
    (void)dd;
    (void)t;
    (void)x;
    (void)y;
}
static void td_dd_drop(void* d, struct wl_data_device* dd) {
    (void)d;
    (void)dd;
}
static void td_dd_selection(void* d, struct wl_data_device* dd, struct wl_data_offer* o) {
    (void)d;
    (void)dd;
    (void)o;
}
static const struct wl_data_device_listener td_dd_listener = {
    .data_offer = td_dd_offer,
    .enter = td_dd_enter,
    .leave = td_dd_leave,
    .motion = td_dd_motion,
    .drop = td_dd_drop,
    .selection = td_dd_selection,
};


// One tear-off: press on `parent`, start a drag, attach a fresh toplevel at offset 20,30,
// map it, and walk the cursor to the drop point. Leaves the button held.
struct td_run {
    struct win* tab;
    struct xdg_toplevel_drag_v1* drag;
    struct wl_data_source* src;
};

static struct td_run td_tear_off(struct wlc* c, struct win* parent, const char* title, int px, int py, int dx, int dy) {
    wlc_pointer_to(c, px, py);
    wlc_pump(c, 60);
    if (c->enter_surface != parent->surface)
        wlc_die("injected pointer is not over the window to tear from; no drag can start here");
    wlc_pointer_button(c, BTN_LEFT, true);
    wlc_pump(c, 60);

    struct td_run r = {0};
    r.src = wl_data_device_manager_create_data_source(c->ddm);
    wl_data_source_add_listener(r.src, &source_listener, NULL);
    wl_data_source_offer(r.src, "text/plain");
    if (wl_data_source_get_version(r.src) >= 3)
        wl_data_source_set_actions(r.src, WL_DATA_DEVICE_MANAGER_DND_ACTION_MOVE);
    r.drag = xdg_toplevel_drag_manager_v1_get_xdg_toplevel_drag(td_manager, r.src);
    wl_data_device_start_drag(c->data_device, r.src, parent->surface, NULL, c->last_serial);
    wlc_roundtrip(c);

    // The torn-off tab: attached before it maps, which is the order the protocol describes.
    r.tab = wlc_toplevel(c, 200, 150, title);
    xdg_toplevel_drag_v1_attach(r.drag, r.tab->toplevel, 20, 30);
    wlc_map(r.tab, GREEN);
    wlc_pointer_to(c, dx, dy);
    wlc_pump(c, 100);
    return r;
}

static void td_drop(struct wlc* c, struct td_run* r) {
    wlc_pointer_button(c, BTN_LEFT, false);
    // Destroyed immediately, which is what the protocol tells a client to do once the drop is
    // performed — and that can land while the seat drag is still alive. Waiting first would let
    // the seat drag die first and quietly test the easy ordering instead.
    xdg_toplevel_drag_v1_destroy(r->drag);
    wlc_roundtrip(c);
    wlc_pump(c, 150);
    wl_data_source_destroy(r->src);
    wlc_roundtrip(c);
}

static void s_toplevel_drag(struct wlc* c) {
    td_manager = NULL;
    td_dnd_surface = NULL;

    wlc_phase("binding xdg_toplevel_drag_manager_v1");
    struct wl_registry* reg = wl_display_get_registry(c->display);
    wl_registry_add_listener(reg, &td_registry_listener, NULL);
    wlc_roundtrip(c);
    if (!td_manager)
        wlc_die("compositor does not advertise xdg_toplevel_drag_manager_v1");
    if (!c->data_device)
        wlc_die("no wl_data_device_manager; a toplevel drag rides on a normal drag");
    wl_data_device_add_listener(c->data_device, &td_dd_listener, NULL);

    // --- torn off a tiled window: the tab joins the layout on drop ---
    wlc_phase("tearing a tab off a tiled window");
    struct win* parent = wlc_toplevel(c, 400, 300, "skoll-test drag-parent");
    wlc_map(parent, BLUE);
    struct td_run t1 = td_tear_off(c, parent, "skoll-test drag-tab", 200, 200, 400, 300);

    if (!fe_is_floating("skoll-test drag-tab"))
        wlc_die("the attached window tiled mid-drag; it cannot follow the cursor from the layout");
    // Control: same client, same app_id, not attached — proves the float comes from the drag.
    if (fe_is_floating("skoll-test drag-parent"))
        wlc_die("the parent floated too; the float is not coming from the toplevel drag");
    // The dragged window sits under the cursor, so it would swallow every drop target if the
    // compositor let it. Reattaching a tab depends on the window behind it staying reachable.
    if (td_dnd_surface == t1.tab->surface)
        wlc_die("the dragged window became the drop target; it must not take part in that");
    if (td_dnd_surface != parent->surface)
        wlc_die("drop target is neither window; the drag lost its focus entirely");
    wlc_hold_point(c);

    wlc_phase("dropping the tab torn off a tiled window");
    td_drop(c, &t1);
    if (fe_is_floating("skoll-test drag-tab"))
        wlc_die("a tab torn off a tiled window stayed floating; it should land the way its parent lives");
    wlc_log("tab torn off a tiled window joined the layout");

    wlc_destroy(t1.tab);
    wlc_destroy(parent);
    wlc_roundtrip(c);

    // --- torn off a floating window: the tab stays floating, where it was dropped ---
    if (c->out_w <= 0 || c->out_h <= 0)
        wlc_die("no output mode; cannot aim the pointer at a window the compositor centered");
    wlc_phase("tearing a tab off a floating window");
    struct win* fparent = wlc_toplevel(c, 400, 300, "skoll-test drag-float-parent");
    // Pinned to one size: skoll auto-floats such a window and centers it, so the middle of
    // the output is inside it without this test having to know where it was put.
    xdg_toplevel_set_min_size(fparent->toplevel, 400, 300);
    xdg_toplevel_set_max_size(fparent->toplevel, 400, 300);
    wlc_map(fparent, GREY);
    if (!fe_is_floating("skoll-test drag-float-parent"))
        wlc_die("the fixed-size parent did not float; this half of the test proves nothing");

    struct td_run t2 = td_tear_off(c, fparent, "skoll-test drag-float-tab", c->out_w / 2, c->out_h / 2, 200, 200);
    wlc_hold_point(c);
    wlc_phase("dropping the tab torn off a floating window");
    td_drop(c, &t2);
    if (!fe_is_floating("skoll-test drag-float-tab"))
        wlc_die("a tab torn off a floating window tiled; it should stay floating like its parent");

    // The window is never told where it is, so ask the compositor by walking the pointer one
    // pixel: the enter coordinates say exactly where the window ended up. It was dropped with
    // the cursor at 200,200 holding it at offset 20,30, so 201,201 lands 21,31 into it.
    c->enter_surface = NULL;
    wlc_pointer_to(c, 201, 201);
    wlc_pump(c, 100);
    if (c->enter_surface != t2.tab->surface)
        wlc_die("the pointer is not over the dragged window after the drop; it never followed");
    if (c->enter_sx != 21 || c->enter_sy != 31)
        wlc_die("dragged window is %d,%d from the cursor; expected the 20,30 offset it asked for",
                c->enter_sx,
                c->enter_sy);
    wlc_log("window tracked the cursor to its requested offset and stayed there");

    wlc_destroy(t2.tab);
    wlc_destroy(fparent);
    wlc_roundtrip(c);
}

// --- toplevel-tag ---------------------------------------------------------------------

static struct xdg_toplevel_tag_manager_v1* tg_manager;

static void tg_registry_global(void* d, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    (void)d;
    (void)ver;
    if (!strcmp(iface, xdg_toplevel_tag_manager_v1_interface.name))
        tg_manager = wl_registry_bind(reg, name, &xdg_toplevel_tag_manager_v1_interface, 1);
    else if (!strcmp(iface, xdg_toplevel_icon_manager_v1_interface.name))
        fi_manager = wl_registry_bind(reg, name, &xdg_toplevel_icon_manager_v1_interface, 1);
}
static void tg_registry_remove(void* d, struct wl_registry* reg, uint32_t name) {
    (void)d;
    (void)reg;
    (void)name;
}
static const struct wl_registry_listener tg_registry_listener = {
    .global = tg_registry_global,
    .global_remove = tg_registry_remove,
};

// The `tag` the compositor publishes for the window with this title.
static void tg_tag_of(const char* title, char* out, size_t n) {
    char snap[16384];
    out[0] = 0;
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no control socket; cannot read the published tag");
    const char* p = strstr(snap, title);
    if (!p)
        wlc_die("window \"%s\" is not in the state snapshot", title);
    const char* t = strstr(p, "\"tag\":\"");
    if (!t)
        wlc_die("no tag field in the snapshot; the feed never grew one");
    t += 7;
    const char* end = strchr(t, '"');
    if (!end || (size_t)(end - t) >= n)
        return;
    snprintf(out, n, "%.*s", (int)(end - t), t);
}

static void s_toplevel_tag(struct wlc* c) {
    tg_manager = NULL;

    wlc_phase("binding xdg_toplevel_tag_manager_v1");
    struct wl_registry* reg = wl_display_get_registry(c->display);
    wl_registry_add_listener(reg, &tg_registry_listener, NULL);
    wlc_roundtrip(c);
    if (!tg_manager)
        wlc_die("compositor does not advertise xdg_toplevel_tag_manager_v1");

    char tag[256];

    // The case the protocol actually asks for: the tag is set as part of the initial commit,
    // before the window maps. A compositor that only looks at mapped windows drops it here.
    wlc_phase("tagging a window before it maps");
    struct win* w = wlc_toplevel(c, 400, 300, "skoll-test tag-window");
    xdg_toplevel_tag_manager_v1_set_toplevel_tag(tg_manager, w->toplevel, "settings");
    wlc_map(w, BLUE);
    tg_tag_of("skoll-test tag-window", tag, sizeof tag);
    if (strcmp(tag, "settings"))
        wlc_die("tag set before map did not reach the feed (got \"%s\")", tag);
    // tests/config/toplevel-tag.kdl floats anything tagged `settings`. This is the only check
    // that the tag reaches the window rules at all — and, since that rule lives nowhere but the
    // test config, that this instance is reading it instead of the user's.
    if (!fe_is_floating("skoll-test tag-window"))
        wlc_die("the `tag=^settings$` window rule did not apply; the tag never reached the rules");

    // Control: same client, same app_id, never tagged — proves the tag above is this window's
    // own and not something the feed prints for everything.
    struct win* plain = wlc_toplevel(c, 400, 300, "skoll-test tag-untagged");
    wlc_map(plain, GREEN);
    tg_tag_of("skoll-test tag-untagged", tag, sizeof tag);
    if (tag[0])
        wlc_die("a window that set no tag reports \"%s\"", tag);
    // Control for the rule above: same client, same app_id, no tag — so it tiles.
    if (fe_is_floating("skoll-test tag-untagged"))
        wlc_die("an untagged window floated too; the rule is not keyed on the tag");

    // The protocol allows retagging at any time, "for example if the purpose of the toplevel
    // changes". Window rules already ran, but the feed has to follow.
    wlc_phase("retagging a mapped window");
    xdg_toplevel_tag_manager_v1_set_toplevel_tag(tg_manager, w->toplevel, "composer");
    wlc_roundtrip(c);
    wlc_pump(c, 100);
    tg_tag_of("skoll-test tag-window", tag, sizeof tag);
    if (strcmp(tag, "composer"))
        wlc_die("retagging a mapped window did not reach the feed (got \"%s\")", tag);

    // Tag and icon are two protocols kept in one per-window record, so setting one must not
    // disturb the other.
    wlc_phase("giving the same window an icon as well as a tag");
    if (!fi_manager)
        wlc_die("compositor does not advertise xdg_toplevel_icon_manager_v1");
    struct xdg_toplevel_icon_v1* ic = xdg_toplevel_icon_manager_v1_create_icon(fi_manager);
    xdg_toplevel_icon_v1_set_name(ic, "mail-client");
    xdg_toplevel_icon_manager_v1_set_icon(fi_manager, w->toplevel, ic);
    wlc_roundtrip(c);
    wlc_pump(c, 150);
    char icon[256];
    fi_icon_of("skoll-test tag-window", icon, sizeof icon);
    if (strcmp(icon, "mail-client"))
        wlc_die("icon on a tagged window did not reach the feed (got \"%s\")", icon);
    tg_tag_of("skoll-test tag-window", tag, sizeof tag);
    if (strcmp(tag, "composer"))
        wlc_die("setting an icon clobbered the tag (now \"%s\")", tag);
    // ...and the other way round: retag now that an icon is set, and the icon must survive it.
    xdg_toplevel_tag_manager_v1_set_toplevel_tag(tg_manager, w->toplevel, "inbox");
    wlc_roundtrip(c);
    wlc_pump(c, 150);
    fi_icon_of("skoll-test tag-window", icon, sizeof icon);
    if (strcmp(icon, "mail-client"))
        wlc_die("setting a tag clobbered the icon (now \"%s\")", icon);
    tg_tag_of("skoll-test tag-window", tag, sizeof tag);
    if (strcmp(tag, "inbox"))
        wlc_die("retagging a window that has an icon did not take (got \"%s\")", tag);
    xdg_toplevel_icon_v1_destroy(ic);
    wlc_roundtrip(c);

    // A description is legal and skoll ignores it; it must not upset anything.
    xdg_toplevel_tag_manager_v1_set_toplevel_description(tg_manager, w->toplevel, "E-mail composer");
    wlc_roundtrip(c);
    wlc_hold_point(c);

    // The tag outlives nothing: closing the window has to take its entry with it.
    wlc_phase("destroying a tagged window");
    wlc_destroy(w);
    wlc_roundtrip(c);
    wlc_pump(c, 100);

    // A fresh window that sets no tag must not inherit the dead one's entry.
    struct win* after = wlc_toplevel(c, 300, 200, "skoll-test tag-after");
    wlc_map(after, RED);
    tg_tag_of("skoll-test tag-after", tag, sizeof tag);
    if (tag[0])
        wlc_die("a new untagged window picked up \"%s\" from the destroyed one", tag);

    wlc_destroy(after);
    wlc_destroy(plain);
    xdg_toplevel_tag_manager_v1_destroy(tg_manager);
    wlc_roundtrip(c);
}

// --- bell / fixes ---------------------------------------------------------------------

static struct xdg_system_bell_v1* sm_bell;
static struct wl_fixes* sm_fixes;

static void sm_registry_global(void* d, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    (void)d;
    (void)ver;
    if (!strcmp(iface, xdg_system_bell_v1_interface.name))
        sm_bell = wl_registry_bind(reg, name, &xdg_system_bell_v1_interface, 1);
    else if (!strcmp(iface, wl_fixes_interface.name))
        sm_fixes = wl_registry_bind(reg, name, &wl_fixes_interface, 1);
}
static void sm_registry_remove(void* d, struct wl_registry* reg, uint32_t name) {
    (void)d;
    (void)reg;
    (void)name;
}
static const struct wl_registry_listener sm_registry_listener = {
    .global = sm_registry_global,
    .global_remove = sm_registry_remove,
};

static void sm_bind(struct wlc* c) {
    sm_bell = NULL;
    sm_fixes = NULL;
    struct wl_registry* reg = wl_display_get_registry(c->display);
    wl_registry_add_listener(reg, &sm_registry_listener, NULL);
    wlc_roundtrip(c);
}

// Whether the compositor is flagging this window as wanting attention.
static bool sm_is_urgent(const char* title) {
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no control socket; cannot read the urgent flag");
    const char* p = strstr(snap, title);
    if (!p)
        wlc_die("window \"%s\" is not in the state snapshot", title);
    const char* u = strstr(p, "\"urgent\":");
    if (!u)
        wlc_die("no urgent field in the snapshot; the feed never grew one");
    return !strncmp(u + 9, "true", 4);
}

// Ring, let the compositor settle, and return what the event feed reported. `ev` may be -1
// when there is no event socket, in which case the checks are skipped rather than failed.
static void sm_ring(struct wlc* c, int ev, struct wl_surface* surface, char* out, size_t n) {
    out[0] = 0;
    xdg_system_bell_v1_ring(sm_bell, surface);
    wlc_roundtrip(c);
    wlc_pump(c, 150);
    if (ev >= 0)
        ipc_event_drain(ev, out, n, 200);
}

static void s_bell(struct wlc* c) {
    sm_bind(c);
    if (!sm_bell)
        wlc_die("compositor does not advertise xdg_system_bell_v1");

    // Two tiled windows: both on screen, the second one focused because it mapped last.
    struct win* bg = wlc_toplevel(c, 400, 300, "skoll-test bell-window");
    wlc_map(bg, BLUE);
    struct win* fg = wlc_toplevel(c, 400, 300, "skoll-test bell-focused");
    wlc_map(fg, GREEN);
    wlc_pump(c, 100);

    if (sm_is_urgent("skoll-test bell-window"))
        wlc_die("a window nobody rang is already urgent");

    // The event feed carries no backlog, so subscribe before ringing anything.
    int ev = ipc_event_connect();
    if (ev < 0)
        wlc_log("no event socket; checking the urgent flag only");
    char feed[8192];

    // The bell's whole point is the window you are NOT typing into: it is on screen, so an
    // xdg-activation request would be ignored, but a bell there is exactly what to flag.
    wlc_phase("ringing the bell on the unfocused window");
    sm_ring(c, ev, bg->surface, feed, sizeof feed);
    if (!sm_is_urgent("skoll-test bell-window"))
        wlc_die("ringing the bell on an unfocused window did not flag it");
    // Control: the bell is attributed to one window, not sprayed across the client.
    if (sm_is_urgent("skoll-test bell-focused"))
        wlc_die("the bell flagged the focused window too; it is not attributed to a surface");
    if (ev >= 0) {
        if (count_substr(feed, "\"event\":\"bell\"") != 1)
            wlc_die("expected exactly one bell event, got: %s", feed);
        if (!strstr(feed, "skoll-test bell-window"))
            wlc_die("the bell event does not name the window that rang: %s", feed);
    }

    // A bell in the window you are already looking at has nothing to demand of the urgent
    // flag, but it is still a bell: the event has to fire where the flag cannot.
    wlc_phase("ringing the bell on the focused window");
    sm_ring(c, ev, fg->surface, feed, sizeof feed);
    if (sm_is_urgent("skoll-test bell-focused"))
        wlc_die("the focused window was flagged urgent; focus is what clears that flag");
    if (ev >= 0 && count_substr(feed, "\"event\":\"bell\"") != 1)
        wlc_die("a bell on the focused window published no event; urgent is not the only channel: %s", feed);

    // Two rings with nothing else changing. The state feed suppresses identical snapshots, so
    // this is exactly the case an event channel exists to carry.
    wlc_phase("ringing the same window twice");
    xdg_system_bell_v1_ring(sm_bell, bg->surface);
    sm_ring(c, ev, bg->surface, feed, sizeof feed);
    if (ev >= 0 && count_substr(feed, "\"event\":\"bell\"") != 2)
        wlc_die("two rings did not produce two events; they were deduplicated: %s", feed);

    // A surfaceless bell is legal ("not tied to a particular window") and must not upset it.
    wlc_phase("ringing a surfaceless bell");
    sm_ring(c, ev, NULL, feed, sizeof feed);
    if (ev >= 0) {
        if (count_substr(feed, "\"event\":\"bell\"") != 1)
            wlc_die("a surfaceless bell published no event: %s", feed);
        if (strstr(feed, "\"appId\""))
            wlc_die("a bell tied to no surface named a window anyway: %s", feed);
    }
    wlc_hold_point(c);

    // The event feed is a separate channel: the state socket must carry state and nothing else.
    char snap[16384];
    if (ev >= 0 && ipc_snapshot(snap, sizeof snap) && strstr(snap, "\"event\""))
        wlc_die("an event leaked into the state feed: %s", snap);

    if (ev >= 0)
        close(ev);
    xdg_system_bell_v1_destroy(sm_bell);
    wlc_destroy(fg);
    wlc_destroy(bg);
    wlc_roundtrip(c);
}

static void s_fixes(struct wlc* c) {
    sm_bind(c);
    if (!sm_fixes)
        wlc_die("compositor does not advertise wl_fixes");

    // The entire point of the protocol: a registry can be destroyed. Without it libwayland
    // leaks one per bind for the life of the connection.
    wlc_phase("destroying registries through wl_fixes");
    for (int i = 0; i < 8; i++) {
        struct wl_registry* reg = wl_display_get_registry(c->display);
        wlc_roundtrip(c); // let it fill with globals before throwing it away
        wl_fixes_destroy_registry(sm_fixes, reg);
        wlc_roundtrip(c);
    }

    // Still serving afterwards: bind a fresh registry and map a window through it.
    struct win* w = wlc_toplevel(c, 300, 200, "skoll-test fixes-window");
    wlc_map(w, GREEN);
    wlc_pump(c, 100);
    if (sm_is_urgent("skoll-test fixes-window"))
        wlc_die("unexpected state for a freshly mapped window");
    wlc_hold_point(c);

    wl_fixes_destroy(sm_fixes);
    wlc_destroy(w);
    wlc_roundtrip(c);
}

// --- tearing --------------------------------------------------------------------------

// Runs with tests/config/tearing.kdl, so `decorations tearing=#true` and the compositor's policy gate
// is genuinely open — without that config the whole feature is off and every assertion below
// would be vacuous.
//
// The headless backend silently IGNORES wlr_output_state.tearing_page_flip (only the DRM
// backend reads it), so nothing here can observe a tear, and the "backend rejected the async
// flip, re-commit without it" fallback in output_handle_frame is NOT exercised — that branch
// only runs on real hardware missing DRM_CAP_ATOMIC_ASYNC_PAGE_FLIP. What this does cover is
// the half that a bad policy gate would break on every machine: a fullscreen surface holding
// an async hint must keep being composited and must keep getting frame callbacks.

static struct wp_tearing_control_manager_v1* tc_manager;

static void tc_registry_global(void* d, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    (void)d;
    (void)ver;
    if (!strcmp(iface, wp_tearing_control_manager_v1_interface.name))
        tc_manager = wl_registry_bind(reg, name, &wp_tearing_control_manager_v1_interface, 1);
}
static void tc_registry_remove(void* d, struct wl_registry* reg, uint32_t name) {
    (void)d;
    (void)reg;
    (void)name;
}
static const struct wl_registry_listener tc_registry_listener = {
    .global = tc_registry_global,
    .global_remove = tc_registry_remove,
};

static int tc_frames;

static void tc_frame_done(void* d, struct wl_callback* cb, uint32_t t) {
    (void)d;
    (void)t;
    tc_frames++;
    wl_callback_destroy(cb);
}
static const struct wl_callback_listener tc_frame_listener = {.done = tc_frame_done};

// Paint and ask for a frame callback, the way a game's swap loop does. Frame callbacks are
// what stop arriving if the output stops committing, which is the failure this scenario hunts.
static void tc_swap(struct win* w, uint32_t argb) {
    struct wl_callback* cb = wl_surface_frame(w->surface);
    wl_callback_add_listener(cb, &tc_frame_listener, NULL);
    wlc_paint(w, argb);
}

// Drive `n` swaps and insist the compositor answered at least one of them.
static void tc_drive(struct wlc* c, struct win* w, int n, const char* what) {
    tc_frames = 0;
    for (int i = 0; i < n; i++) {
        tc_swap(w, i % 2 ? BLUE : GREEN);
        wlc_pump(c, 40);
    }
    if (tc_frames == 0)
        wlc_die("no frame callbacks came back while %s: the output stopped committing", what);
    wlc_log("%s: %d frame callbacks over %d swaps", what, tc_frames, n);
}

static void s_tearing(struct wlc* c) {
    tc_manager = NULL;
    struct wl_registry* reg = wl_display_get_registry(c->display);
    wl_registry_add_listener(reg, &tc_registry_listener, NULL);
    wlc_roundtrip(c);
    if (!tc_manager)
        wlc_die("compositor does not advertise wp_tearing_control_manager_v1");

    wlc_phase("mapping a fullscreen window that wants to tear");
    struct win* w = wlc_toplevel(c, 400, 300, "skoll-test tearing");
    wlc_map(w, BLUE);
    struct wp_tearing_control_v1* tc = wp_tearing_control_manager_v1_get_tearing_control(tc_manager, w->surface);
    wp_tearing_control_v1_set_presentation_hint(tc, WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC);
    xdg_toplevel_set_fullscreen(w->toplevel, NULL);
    wlc_roundtrip(c);
    tc_drive(c, w, 10, "fullscreen with an async hint");
    wlc_hold_point(c);

    // Windowed with the same hint: the policy gate must refuse to tear, but must not refuse
    // to draw. A gate that confuses "may not tear" with "may not commit" dies here.
    wlc_phase("same hint, windowed");
    xdg_toplevel_unset_fullscreen(w->toplevel);
    wlc_roundtrip(c);
    tc_drive(c, w, 10, "windowed with an async hint");

    wlc_phase("walking the hint while fullscreen");
    xdg_toplevel_set_fullscreen(w->toplevel, NULL);
    wlc_roundtrip(c);
    for (int i = 0; i < 10; i++) {
        wp_tearing_control_v1_set_presentation_hint(
            tc, i % 2 ? WP_TEARING_CONTROL_V1_PRESENTATION_HINT_VSYNC : WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC);
        tc_swap(w, RED);
        wlc_pump(c, 30);
    }
    // A hint set but never committed must not be latched: the compositor reads committed state.
    wp_tearing_control_v1_set_presentation_hint(tc, WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC);
    wlc_roundtrip(c);
    tc_drive(c, w, 5, "after an uncommitted hint");

    // Destroying the controller reverts the surface to vsync per the spec; the surface must
    // outlive it and keep drawing.
    wlc_phase("destroying the controller under a live fullscreen surface");
    wp_tearing_control_v1_destroy(tc);
    wlc_roundtrip(c);
    tc_drive(c, w, 5, "after the controller was destroyed");

    // The other order: a controller outliving its surface. The compositor's per-surface addon
    // has to come down with the surface without leaving the manager pointing at freed memory.
    wlc_phase("destroying the surface under a live controller");
    struct win* v = wlc_toplevel(c, 300, 200, "skoll-test tearing-orphan");
    wlc_map(v, GREEN);
    struct wp_tearing_control_v1* orphan = wp_tearing_control_manager_v1_get_tearing_control(tc_manager, v->surface);
    wp_tearing_control_v1_set_presentation_hint(orphan, WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC);
    xdg_toplevel_set_fullscreen(v->toplevel, NULL);
    wlc_roundtrip(c);
    wlc_destroy(v);
    wlc_roundtrip(c);
    wp_tearing_control_v1_destroy(orphan);
    wlc_roundtrip(c);

    // The original window is still fullscreen and still the compositor's tearing candidate;
    // it must have survived a sibling's teardown.
    tc_drive(c, w, 5, "after a sibling tearing surface went away");

    wp_tearing_control_manager_v1_destroy(tc_manager);
    wlc_destroy(w);
    wlc_roundtrip(c);
}

// --- pixels ---------------------------------------------------------------------------
// Everything else in this file asserts that a protocol was accepted. This one asserts what
// the compositor actually drew, by taking a screenshot and reading it back — the only way to
// catch geometry and rounded corners going wrong.

static void s_pixels(struct wlc* c) {
    if (c->out_w <= 0 || c->out_h <= 0)
        wlc_die("no output mode; nothing to compute expected coordinates from");
    const int W = c->out_w, H = c->out_h;

    wlc_phase("mapping a window that fills the output");
    struct win* bg = wlc_toplevel(c, W, H, "skoll-test pixels-bg");
    wlc_map(bg, RED);
    wlc_pump(c, 200);

    struct wlc_shot* shot = wlc_capture(c, 0);
    if (shot->width != W || shot->height != H)
        wlc_die("screenshot is %dx%d, the output is %dx%d", shot->width, shot->height, W, H);

    // The oracle's own self-test: with no gaps and no border the window IS the output, so its
    // colour has to be at the centre. If this fails the screenshot is not what we think it is
    // and nothing below means anything.
    const uint32_t centre = wlc_pixel(shot, W / 2, H / 2);
    if (!wlc_color_near(centre, RED, 4))
        wlc_die("centre of a full-screen window is %s, expected %s", wlc_color_str(centre), wlc_color_str(RED));

    // Rounded corners cut the window away, so the very corner shows the desktop behind it.
    // A window drawn square would report its own colour here.
    const uint32_t corner = wlc_pixel(shot, 1, 1);
    if (wlc_color_near(corner, RED, 24))
        wlc_die("pixel 1,1 is %s — the window's own colour, so its corner was not rounded", wlc_color_str(corner));
    // ...and just inside the curve it is the window again, which is what stops the check above
    // passing for a window that simply is not there.
    const uint32_t inside = wlc_pixel(shot, 40, 40);
    if (!wlc_color_near(inside, RED, 4))
        wlc_die("pixel 40,40 is %s, expected the window colour %s just inside the corner radius",
                wlc_color_str(inside),
                wlc_color_str(RED));
    wlc_shot_free(shot);
    wlc_log("full-screen window, centre and rounded corner all where they should be");
}

// --- xx-hotkey -------------------------------------------------------------------
// xx-hotkey-v1: a client binds XF86Tools (0x1008ff81) directly with the compositor, receives
// `bound`, and then `triggered` on key press and `released` on key release.

struct hk_state {
    bool bound;
    bool denied;
    bool triggered;
    bool released;
};

static void hk_bound(void* d, struct xx_hotkey_v1* hk) {
    (void)hk;
    ((struct hk_state*)d)->bound = true;
}

static void hk_denied(void* d, struct xx_hotkey_v1* hk, uint32_t reason, const char* msg) {
    (void)hk;
    (void)reason;
    (void)msg;
    ((struct hk_state*)d)->denied = true;
}

static void hk_revoked(void* d, struct xx_hotkey_v1* hk, const char* msg) {
    (void)d;
    (void)hk;
    (void)msg;
}

static void hk_triggered(void* d, struct xx_hotkey_v1* hk, uint32_t serial, uint32_t time) {
    (void)hk;
    (void)serial;
    (void)time;
    ((struct hk_state*)d)->triggered = true;
}

static void hk_released(void* d, struct xx_hotkey_v1* hk, uint32_t serial, uint32_t time) {
    (void)hk;
    (void)serial;
    (void)time;
    ((struct hk_state*)d)->released = true;
}

static const struct xx_hotkey_v1_listener hk_listener = {
    .bound = hk_bound,
    .denied = hk_denied,
    .revoked = hk_revoked,
    .triggered = hk_triggered,
    .released = hk_released,
};

static void s_xx_hotkey(struct wlc* c) {
    if (!c->hotkey_manager)
        wlc_die("compositor does not advertise xx_hotkey_manager_v1");
    wlc_keyboard_init(c);

    struct hk_state st = {0};
    xx_hotkey_manager_v1_set_app_id(c->hotkey_manager, "skoll-test");
    struct xx_hotkey_v1* hk = xx_hotkey_manager_v1_create_hotkey(c->hotkey_manager);
    xx_hotkey_v1_add_listener(hk, &hk_listener, &st);
    xx_hotkey_v1_set_description(hk, "test hotkey");
    xx_hotkey_v1_set_key_trigger(hk, 0x1008ff81, 0); // XF86Tools
    xx_hotkey_v1_commit(hk);
    wlc_roundtrip(c);

    if (st.denied || !st.bound)
        wlc_die("xx_hotkey_v1 commit was not bound");
    if (st.triggered)
        wlc_die("hotkey fired before any key was pressed");

    wlc_phase("pressing the bound key");
    wlc_keyboard_key(c, 183, true);
    wlc_pump(c, 250);
    if (!st.triggered)
        wlc_die("the bound key did not fire xx_hotkey_v1 triggered");

    wlc_phase("releasing it");
    wlc_keyboard_key(c, 183, false);
    wlc_pump(c, 250);
    if (!st.released)
        wlc_die("the hotkey triggered but never released");

    xx_hotkey_v1_destroy(hk);
    wlc_log("xx-hotkey fired bound+triggered+released");
}

// hyprland-focus-grab-v1: a click outside the whitelisted surface clears the grab (the
// client closes its popup); a click inside leaves it.

struct fg_state {
    bool cleared;
};

static void fg_cleared(void* data, struct hyprland_focus_grab_v1* grab) {
    (void)grab;
    ((struct fg_state*)data)->cleared = true;
}

static const struct hyprland_focus_grab_v1_listener fg_listener = {
    .cleared = fg_cleared,
};

static void s_focus_grab(struct wlc* c) {
    if (!c->focus_grab)
        wlc_die("compositor does not advertise hyprland_focus_grab_manager_v1");

    wlc_keyboard_init(c);
    struct win* w = wlc_toplevel(c, 300, 200, "skoll-test grab");
    wlc_map(w, BLUE);
    wlc_roundtrip(c);

    struct fg_state st = {0};
    struct hyprland_focus_grab_v1* g = hyprland_focus_grab_manager_v1_create_grab(c->focus_grab);
    hyprland_focus_grab_v1_add_listener(g, &fg_listener, &st);
    hyprland_focus_grab_v1_add_surface(g, w->surface);
    hyprland_focus_grab_v1_commit(g);
    wlc_roundtrip(c);

    wlc_phase("clicking inside the grabbed surface");
    wlc_pointer_to(c, 149, 99); // the first virtual-pointer motion can be swallowed
    wlc_pointer_to(c, 150, 100);
    wlc_roundtrip(c);
    wlc_pointer_button(c, BTN_LEFT, true);
    wlc_roundtrip(c);
    wlc_pointer_button(c, BTN_LEFT, false);
    wlc_pump(c, 150);
    if (st.cleared)
        wlc_die("a click inside the grabbed surface cleared the grab");

    int leaves = c->kb_leaves;
    struct win* next = wlc_toplevel(c, 300, 200, "skoll-test grab successor");
    wlc_map(next, GREEN);
    wlc_pump(c, 100);
    if (c->kb_focus != w->surface || c->kb_leaves != leaves)
        wlc_die("mapping a toplevel stole keyboard focus from the grab");

    struct win* layer = wlc_layer_ex(c, "focus-owner", ZWLR_LAYER_SHELL_V1_LAYER_TOP, false);
    zwlr_layer_surface_v1_set_keyboard_interactivity(
        layer->layer, ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE);
    wl_surface_commit(layer->surface);
    wlc_wait_configure(layer);
    wlc_paint(layer, GREY);
    wlc_pump(c, 100);
    if (c->kb_focus != layer->surface || c->kb_leaves != leaves + 1)
        wlc_die("exclusive top layer did not take keyboard focus from the grab");
    ipc_send("{\"cmd\":\"dispatch\",\"action\":\"focus-next-window\"}");
    wlc_pump(c, 100);
    if (c->kb_focus != layer->surface)
        wlc_die("managed focus command stole keyboard focus from the layer");
    ipc_send("{\"cmd\":\"dispatch\",\"action\":\"focus-next-window\"}");
    wlc_pump(c, 100);
    int enters = c->kb_enters;
    wlc_destroy(layer);
    wlc_pump(c, 100);
    if (c->kb_focus != w->surface || c->kb_enters != enters + 1)
        wlc_die("keyboard focus did not return to the grab when the layer closed");

    wlc_phase("clicking outside the grabbed surface");
    wlc_pointer_to(c, 1, 1); // in the gap above the tiled window
    wlc_roundtrip(c);
    wlc_pointer_button(c, BTN_LEFT, true);
    wlc_roundtrip(c);
    wlc_pointer_button(c, BTN_LEFT, false);
    wlc_pump(c, 250);
    if (!st.cleared)
        wlc_die("a click outside the grabbed surface did not clear the grab");
    if (c->kb_focus != next->surface)
        wlc_die("clearing the grab did not restore the selected toplevel");

    wlc_phase("destroying the last committed surface after a pending removal");
    st.cleared = false;
    hyprland_focus_grab_v1_add_surface(g, w->surface);
    hyprland_focus_grab_v1_commit(g);
    hyprland_focus_grab_v1_remove_surface(g, w->surface);
    hyprland_focus_grab_v1_add_surface(g, w->surface);
    hyprland_focus_grab_v1_remove_surface(g, w->surface);
    wlc_roundtrip(c);
    if (st.cleared)
        wlc_die("a pending removal cleared the grab before commit");
    wlc_destroy(w);
    wlc_roundtrip(c);
    if (!st.cleared)
        wlc_die("destroying the last committed surface did not clear the grab");
    if (c->kb_focus != next->surface)
        wlc_die("destroying the grabbed surface did not restore keyboard focus");
    hyprland_focus_grab_v1_destroy(g);
    wlc_destroy(next);
    wlc_roundtrip(c);
}

static void inhibitor_active(void* data, struct zwp_keyboard_shortcuts_inhibitor_v1* inhibitor) {
    (void)inhibitor;
    *(bool*)data = true;
}

static void inhibitor_inactive(void* data, struct zwp_keyboard_shortcuts_inhibitor_v1* inhibitor) {
    (void)inhibitor;
    *(bool*)data = false;
}

static const struct zwp_keyboard_shortcuts_inhibitor_v1_listener inhibitor_listener = {
    .active = inhibitor_active,
    .inactive = inhibitor_inactive,
};

static void expect_float_bind_keys(struct wlc* c, int expected) {
    int before = c->kb_keys;
    wlc_keyboard_modifiers(c, 64, 0, 0, 0);
    wlc_keyboard_key(c, KEY_F, true);
    wlc_keyboard_key(c, KEY_F, false);
    wlc_keyboard_modifiers(c, 0, 0, 0, 0);
    wlc_pump(c, 80);
    if (c->kb_keys - before != expected)
        wlc_die("float bind sent %d key events, expected %d", c->kb_keys - before, expected);
}

static void s_shortcuts_inhibit(struct wlc* c) {
    if (!c->shortcuts_inhibit)
        wlc_die("no keyboard shortcuts inhibitor manager");
    wlc_keyboard_init(c);
    struct win* first = wlc_toplevel(c, 300, 200, "inhibited");
    wlc_map(first, BLUE);
    bool active = false;
    struct zwp_keyboard_shortcuts_inhibitor_v1* inhibitor =
        zwp_keyboard_shortcuts_inhibit_manager_v1_inhibit_shortcuts(c->shortcuts_inhibit, first->surface, c->seat);
    zwp_keyboard_shortcuts_inhibitor_v1_add_listener(inhibitor, &inhibitor_listener, &active);
    wlc_roundtrip(c);
    if (!active || c->kb_focus != first->surface)
        wlc_die("inhibitor did not activate for the focused surface");
    expect_float_bind_keys(c, 2);

    struct win* next = wlc_toplevel(c, 300, 200, "not inhibited");
    wlc_map(next, GREEN);
    wlc_pump(c, 80);
    if (active || c->kb_focus != next->surface)
        wlc_die("inhibitor followed keyboard focus to another surface");
    expect_float_bind_keys(c, 0);
    wlc_destroy(next);
    wlc_pump(c, 80);
    if (!active || c->kb_focus != first->surface)
        wlc_die("inhibitor did not reactivate after keyboard focus returned");
    zwp_keyboard_shortcuts_inhibitor_v1_destroy(inhibitor);
    wlc_roundtrip(c);
    expect_float_bind_keys(c, 0);
    wlc_destroy(first);
}

// --- ipc ------------------------------------------------------------------------------
// The control socket as an actual stream socket, rather than as "one write is one command".

// The value of "workspaces":{"active":N} in a fresh snapshot, or -1.
// windows[] entry for `title`: its 1-based workspace, or -1 when it isn't in the feed.
static int ipc_window_workspace(const char* title) {
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        return -1;
    char needle[128];
    snprintf(needle, sizeof needle, "\"title\":\"%s\"", title);
    const char* p = strstr(snap, needle);
    if (!p)
        return -1;
    const char* w = strstr(p, "\"workspace\":");
    return w ? atoi(w + 12) : -1;
}

static int ipc_active_workspace(void) {
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        return -1;
    // outputs[] carries an "active" too, so anchor on the workspaces object.
    const char* ws = strstr(snap, "\"workspaces\":");
    const char* p = ws ? strstr(ws, "\"active\":") : NULL;
    if (!p) {
        wlc_log("no workspaces.active in snapshot: %s", snap);
        return -1;
    }
    return atoi(p + 9);
}

// windows[] entry for `title`: its id (the ext-foreign-toplevel token), or false. The id
// field sits just before the title in the same object, so walk back from the title match.
static bool ipc_window_id(const char* title, char* out, size_t n) {
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        return false;
    char needle[128];
    snprintf(needle, sizeof needle, "\"title\":\"%s\"", title);
    const char* t = strstr(snap, needle);
    if (!t)
        return false;
    const char* p = t;
    while (p > snap && strncmp(p, "\"id\":\"", 6) != 0)
        p--;
    if (p <= snap)
        return false;
    const char* s = p + 6;
    const size_t len = strcspn(s, "\"");
    if (len == 0 || len >= n)
        return false;
    memcpy(out, s, len);
    out[len] = 0;
    return true;
}

static void s_ipc(struct wlc* c) {
    wlc_phase("half-closing each IPC feed");
    int peers[] = {ipc_connect(), ipc_event_connect()};
    for (size_t i = 0; i < sizeof peers / sizeof peers[0]; i++) {
        struct pollfd peer = {.fd = peers[i]};
        if (peer.fd < 0 || shutdown(peer.fd, SHUT_WR) < 0)
            wlc_die("cannot half-close IPC connection");
        if (poll(&peer, 1, 1000) != 1 || !(peer.revents & POLLHUP))
            wlc_die("IPC %s feed did not close after EOF", i == 0 ? "control" : "event");
        close(peer.fd);
    }

    struct win* w = wlc_toplevel(c, 300, 200, "skoll-test ipc");
    wlc_map(w, BLUE);
    wlc_pump(c, 150);
    wlc_keyboard_init(c); // give the seat a keymap so keyboard.layouts is meaningful

    // Fields a shell needs beyond the basic state: a per-window id to pair with its toplevel
    // handle, each output's transform and work area, the layer surfaces, and the active
    // keyboard layout.
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no state snapshot after the window mapped");
    const char* id = strstr(snap, "\"id\":\"");
    if (!id || id[6] == '"')
        wlc_die("windows[].id is missing or empty");
    if (!strstr(snap, "\"transform\":"))
        wlc_die("outputs[].transform is missing");
    if (!strstr(snap, "\"mode\":\""))
        wlc_die("outputs[].mode is missing");
    if (!strstr(snap, "\"usable\":{\"x\":"))
        wlc_die("outputs[].usable is missing");
    if (!strstr(snap, "\"layers\":["))
        wlc_die("layers[] is missing");
    if (!strstr(snap, "\"keyboard\":{\"layouts\":["))
        wlc_die("keyboard.layouts is missing");
    // With kb_layout = us in the test config, the feed carries the short code the shell
    // shows, not the keymap's long name ("English (US)").
    if (!strstr(snap, "\"keyboard\":{\"layouts\":[\"us\"]"))
        wlc_die("keyboard.layouts does not carry the kb_layout short code");
    if (!strstr(snap, "\"variants\":["))
        wlc_die("keyboard.variants is missing");
    // A shell ties a tray icon to the window its process opened by pid, and orders windows
    // most-recently-used by focusSeq. The window is this very client, so its pid is ours.
    const char* pid = strstr(snap, "\"pid\":");
    if (!pid || atoi(pid + 6) != (int)getpid())
        wlc_die("windows[].pid is missing or does not name this client (pid=%s)", pid ? pid : "absent");
    const char* order = strstr(snap, "\"focusSeq\":");
    if (!order || atoi(order + 11) <= 0)
        wlc_die("windows[].focusSeq is missing or zero for a focused window");

    // A specific window can be moved by id, not just the focused one: the overview drags
    // windows by id. The id is the ext-foreign-toplevel token a shell pairs with its handle.
    wlc_phase("moving a window by id");
    char token[64];
    size_t tokenLen = strcspn(id + 6, "\"");
    if (tokenLen >= sizeof token)
        tokenLen = sizeof token - 1;
    memcpy(token, id + 6, tokenLen);
    token[tokenLen] = 0;
    char cmd[256];
    snprintf(cmd, sizeof cmd, "{\"cmd\":\"move-window\",\"id\":\"%s\",\"workspace\":2}", token);
    ipc_send(cmd);
    wlc_pump(c, 250);
    if (ipc_window_workspace("skoll-test ipc") != 2)
        wlc_die("move-window did not move the window (workspace=%d)",
                ipc_window_workspace("skoll-test ipc"));
    snprintf(cmd, sizeof cmd, "{\"cmd\":\"move-window\",\"id\":\"%s\",\"workspace\":1}", token);
    ipc_send(cmd);
    wlc_pump(c, 250);

    // focus-window names one window by id and shows its workspace first, so a dock or
    // switcher click reaches a window that is not on screen.
    wlc_phase("focusing a window by id");
    snprintf(cmd, sizeof cmd, "{\"cmd\":\"move-window\",\"id\":\"%s\",\"workspace\":3}", token);
    ipc_send(cmd);
    wlc_pump(c, 250);
    snprintf(cmd, sizeof cmd, "{\"cmd\":\"focus-window\",\"id\":\"%s\"}", token);
    ipc_send(cmd);
    wlc_pump(c, 300);
    if (ipc_active_workspace() != 3)
        wlc_die("focus-window did not show the window's workspace (active=%d)", ipc_active_workspace());
    snprintf(cmd, sizeof cmd, "{\"cmd\":\"move-window\",\"id\":\"%s\",\"workspace\":1}", token);
    ipc_send(cmd);
    wlc_pump(c, 250);
    snprintf(cmd, sizeof cmd, "{\"cmd\":\"focus-window\",\"id\":\"%s\"}", token);
    ipc_send(cmd);
    wlc_pump(c, 300);
    if (ipc_active_workspace() != 1)
        wlc_die("focus-window did not return to workspace 1 (active=%d)", ipc_active_workspace());

    if (ipc_active_workspace() < 0)
        wlc_die("no control socket, or no workspaces.active in the snapshot");

    // Baseline: the ordinary one-write path still works.
    wlc_phase("workspace command in a single write");
    ipc_send("{\"cmd\":\"workspace\",\"n\":3}");
    wlc_pump(c, 250);
    if (ipc_active_workspace() != 3)
        wlc_die("a whole-line command did not take effect (active=%d)", ipc_active_workspace());

    // The same command, split. Nothing about a stream socket says a command arrives in one
    // piece; without a per-client accumulator the front half is discarded and the tail matches
    // no command at all, so this silently did nothing.
    wlc_phase("the same command split across three writes");
    ipc_send_split("{\"cmd\":\"workspace\",\"n\":1}", 9);
    wlc_pump(c, 250);
    if (ipc_active_workspace() != 1)
        wlc_die("a command split across writes was dropped (active=%d, expected 1)", ipc_active_workspace());

    // A command longer than the compositor's read buffer, for the same reason.
    wlc_phase("a command larger than one read");
    char big[8192];
    int n = snprintf(big, sizeof big, "{\"cmd\":\"dispatch\",\"action\":\"run-command\",\"arg\":\"");
    memset(big + n, 'x', 6000);
    snprintf(big + n + 6000, sizeof big - n - 6000, "\",\"cmd2\":\"workspace\"}");
    ipc_send(big); // must be parsed as ONE line and dispatched as `dispatch`, not `workspace`
    wlc_pump(c, 250);
    if (ipc_active_workspace() != 1)
        wlc_die("an oversized command changed the workspace; its tail was re-parsed as a "
                "separate command (active=%d)",
                ipc_active_workspace());

    // Many connections at once: the feed caps them, and must still serve the ones it took and
    // stay responsive rather than spinning on a backlog it refuses to drain.
    wlc_phase("opening many simultaneous connections");
    int fds[64];
    int opened = 0;
    for (int i = 0; i < 64; i++) {
        fds[i] = ipc_connect();
        if (fds[i] >= 0)
            opened++;
    }
    wlc_pump(c, 300);
    for (int i = 0; i < 64; i++)
        if (fds[i] >= 0)
            close(fds[i]);
    wlc_pump(c, 300);
    wlc_log("opened %d simultaneous connections", opened);

    // The compositor is still alive and still taking commands.
    ipc_send("{\"cmd\":\"workspace\",\"n\":2}");
    wlc_pump(c, 250);
    if (ipc_active_workspace() != 2)
        wlc_die("the control socket stopped working after a connection burst (active=%d)", ipc_active_workspace());

    ipc_send("{\"cmd\":\"workspace\",\"n\":1}");
    wlc_pump(c, 200);

    // close-window asks one window to close by id, and does not need it focused or on screen.
    wlc_phase("closing a window by id");
    struct win* victim = wlc_toplevel(c, 300, 200, "skoll-test ipc-victim");
    wlc_map(victim, RED);
    wlc_pump(c, 200);
    char vid[64];
    if (!ipc_window_id("skoll-test ipc-victim", vid, sizeof vid))
        wlc_die("the victim window is not in the feed");
    snprintf(cmd, sizeof cmd, "{\"cmd\":\"close-window\",\"id\":\"%s\"}", vid);
    ipc_send(cmd);
    wlc_pump(c, 400);
    if (!victim->closed)
        wlc_die("close-window did not ask the window to close");
    wlc_destroy(victim);
    wlc_pump(c, 200);

    wlc_destroy(w);
    wlc_roundtrip(c);
}

// --- keybind --------------------------------------------------------------------------
// Keys a bind consumed, and what happens to a held repeating bind when its keyboard vanishes.
// Both need an injected keyboard (headless has none) and a config with known binds; see
// tests/config/keybind.kdl.

// Raw evdev codes. The default keymap turns these into XF86Tools / XF86Launch5 /
// XF86Launch6 — which is what tests/config/keybind.kdl binds, not F13/F14.
#define KEY_BOUND_RAW 183   // XF86Tools:   bound to `fullscreen-focused-window`
#define KEY_REPEAT_RAW 184  // XF86Launch5: bound to a repeating run-command
#define KEY_UNBOUND_RAW 185 // XF86Launch6: deliberately not bound
#define KEY_TAP_RAW 186     // XF86Launch7: bound to a tap run-command

// windows[] entry for `title`: is it fullscreen? -1 when the window isn't in the feed.
static int ipc_window_fullscreen(const char* title) {
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        return -1;
    char needle[128];
    snprintf(needle, sizeof needle, "\"title\":\"%s\"", title);
    const char* p = strstr(snap, needle);
    if (!p)
        return -1;
    // Field order in the snapshot puts fullscreen after title, before the next window.
    const char* f = strstr(p, "\"fullscreen\":");
    return f ? (strncmp(f + 13, "true", 4) == 0) : -1;
}

// Bytes in the file the repeating bind appends to; 0 if it isn't there.
static long repeat_file_size(void) {
    struct stat st;
    return stat("/tmp/skoll-test-repeat", &st) == 0 ? (long)st.st_size : 0;
}

static void s_keybind(struct wlc* c) {
    wlc_keyboard_init(c);
    unlink("/tmp/skoll-test-repeat");

    struct win* a = wlc_toplevel(c, 300, 200, "skoll-test kb-a");
    wlc_map(a, BLUE);
    struct win* b = wlc_toplevel(c, 300, 200, "skoll-test kb-b");
    wlc_map(b, GREEN);
    wlc_pump(c, 200);
    if (c->kb_focus != b->surface)
        wlc_die("the last-mapped window does not hold the keyboard; nothing below is meaningful");
    if (ipc_window_fullscreen("skoll-test kb-b") != 0)
        wlc_die("the focused window is already fullscreen, or is missing from the feed");

    // A key a bind consumed must reach the client as NEITHER a press nor a release. Half of it
    // leaking is worse than all of it: the client sees a key go down that never comes back up
    // and holds it forever. The bind deliberately does not move focus, or the release would
    // have no focused client to reach and this would pass without proving anything.
    wlc_phase("a bound key reaches the compositor and not the client");
    const int keys_before = c->kb_keys;
    wlc_keyboard_key(c, KEY_BOUND_RAW, true);
    wlc_pump(c, 200);
    // The seat has a keyboard now, so the feed carries its layout list.
    char snap[16384];
    if (ipc_snapshot(snap, sizeof snap) && !strstr(snap, "\"keyboard\":{\"layouts\":[\""))
        wlc_die("keyboard.layouts is missing or empty in the feed");
    wlc_keyboard_key(c, KEY_BOUND_RAW, false);
    wlc_pump(c, 250);

    if (ipc_window_fullscreen("skoll-test kb-b") != 1)
        wlc_die("the bind on XF86Tools did not fire");
    if (c->kb_focus != b->surface)
        wlc_die("the bind moved keyboard focus; the key-leak check below would be vacuous");
    if (c->kb_keys != keys_before)
        wlc_die("the client received %d key event(s) for a key a bind consumed", c->kb_keys - keys_before);

    // An unbound key still reaches the client, or the check above would pass by doing nothing.
    wlc_phase("an unbound key still reaches the client");
    const int keys_mid = c->kb_keys;
    wlc_keyboard_key(c, KEY_UNBOUND_RAW, true);
    wlc_pump(c, 150);
    wlc_keyboard_key(c, KEY_UNBOUND_RAW, false);
    wlc_pump(c, 200);
    if (c->kb_keys != keys_mid + 2)
        wlc_die("an unbound key produced %d client events, expected 2", c->kb_keys - keys_mid);

    // A tap bind fires on a clean release, never on the press, and the client
    // still sees neither half of the key.
    wlc_phase("a tap bind waits for the release");
    unlink("/tmp/skoll-test-tap");
    const int keys_before_tap = c->kb_keys;
    wlc_keyboard_key(c, KEY_TAP_RAW, true);
    wlc_pump(c, 300);
    if (access("/tmp/skoll-test-tap", F_OK) == 0)
        wlc_die("a tap bind fired on the press");
    wlc_keyboard_key(c, KEY_TAP_RAW, false);
    wlc_pump(c, 500);
    if (access("/tmp/skoll-test-tap", F_OK) != 0)
        wlc_die("a tap bind did not fire on a clean release");
    if (c->kb_keys != keys_before_tap)
        wlc_die("the client saw %d key event(s) for a key a tap bind consumed", c->kb_keys - keys_before_tap);

    // Another key pressed while the tap waits spoils it.
    wlc_phase("a tap is spoiled by another key");
    unlink("/tmp/skoll-test-tap");
    wlc_keyboard_key(c, KEY_TAP_RAW, true);
    wlc_pump(c, 100);
    wlc_keyboard_key(c, KEY_UNBOUND_RAW, true);
    wlc_keyboard_key(c, KEY_UNBOUND_RAW, false);
    wlc_keyboard_key(c, KEY_TAP_RAW, false);
    wlc_pump(c, 500);
    if (access("/tmp/skoll-test-tap", F_OK) == 0)
        wlc_die("a spoiled tap still fired");
    unlink("/tmp/skoll-test-tap");

    // A `binde` repeats while held; destroying the keyboard mid-hold must end it. The repeat
    // timer re-arms itself until repeat_keycode clears, and only the held key's release clears
    // it — so this pins the thing that makes that safe: wlroots synthesizes a release for held
    // keys before the device destroy. If that ever stops being true, the bind re-fires at
    // repeat_rate forever, which for an `exec` bind is a shell spawned ~15 times a second with
    // no way to stop it short of killing the compositor. Hence a file that grows: focus, the
    // obvious alternative, can cycle back to where it started and read as "stopped".
    wlc_phase("holding a repeating bind, then destroying the keyboard");
    wlc_keyboard_key(c, KEY_REPEAT_RAW, true);
    wlc_pump(c, 900); // repeat_delay then several repeats
    const long during = repeat_file_size();
    if (during == 0)
        wlc_die("the repeating bind never fired while held; the rest of this proves nothing");

    // What that spawned shell inherited.
    {
        FILE* f = fopen("/tmp/skoll-test-repeat", "r");
        if (!f)
            wlc_die("the repeating bind wrote nothing");
        char line[256];
        int checked = 0;
        while (fgets(line, sizeof line, f)) {
            char* val = strchr(line, ':');
            if (!val)
                continue;
            unsigned long long bits = strtoull(val + 1, NULL, 16);
            if (bits != 0) {
                fclose(f);
                wlc_die("a spawned command inherited signal state from the compositor (%.*s = %llx); "
                        "it survives execve, so every app launched from a keybind gets it — "
                        "a blocked SIGINT means Ctrl-C does nothing in any shell",
                        (int)(val - line),
                        line,
                        bits);
            }
            checked++;
        }
        fclose(f);
        if (checked == 0)
            wlc_die("no SigBlk/SigIgn lines recorded; the probe did not run");
    }

    zwp_virtual_keyboard_v1_destroy(c->vk);
    c->vk = NULL;
    wl_display_flush(c->display);
    wlc_pump(c, 400); // let the teardown land and any in-flight repeat finish

    const long settled = repeat_file_size();
    wlc_pump(c, 900);
    const long after = repeat_file_size();
    if (after != settled)
        wlc_die("the repeating bind is STILL firing %ld bytes later, with its keyboard destroyed "
                "and no release ever coming; the repeat timer never stopped",
                after - settled);

    unlink("/tmp/skoll-test-repeat");
    wlc_destroy(b);
    wlc_destroy(a);
    wlc_roundtrip(c);
}

// --- ws-fade --------------------------------------------------------------------------

#define WF_RED 0xffff0000u
#define WF_BLUE 0xff0000ffu

static void wf_switch(int n) {
    char cmd[64];
    snprintf(cmd, sizeof cmd, "{\"cmd\":\"workspace\",\"n\":%d}", n);
    ipc_send(cmd);
}

static uint32_t wf_centre(struct wlc* c, int output) {
    struct wlc_shot* s = wlc_capture(c, output);
    const uint32_t px = wlc_pixel(s, s->width / 2, s->height / 2);
    wlc_shot_free(s);
    return px;
}

static void s_ws_fade(struct wlc* c) {
    // Two headless outputs each show their own workspace. The far one has never been shown, so
    // switching to it pulls it onto the output under focus instead of moving focus elsewhere.
    const int home = ws_ipc_active();
    const int away = 9;

    wlc_phase("a red window on workspace %d, a blue one on %d", home, away);
    struct win* red = wlc_toplevel(c, c->out_w, c->out_h, "skoll-test ws-fade-red");
    wlc_map(red, WF_RED);
    wlc_pump(c, 300);
    const int out = wlc_color_near(wf_centre(c, 0), WF_RED, 4) ? 0 : 1;
    if (!wlc_color_near(wf_centre(c, out), WF_RED, 4))
        wlc_die("the red window is not centred on either output");
    wf_switch(away);
    wlc_pump(c, 1200); // outlast the fade this switch started
    struct win* blue = wlc_toplevel(c, c->out_w, c->out_h, "skoll-test ws-fade-blue");
    wlc_map(blue, WF_BLUE);
    wlc_pump(c, 300);
    if (!wlc_color_near(wf_centre(c, out), WF_BLUE, 4))
        wlc_die("before the switch back the centre is %08x, not the blue window", wf_centre(c, out));

    // A crossfade blends whole frames, so mid-way the centre is red AND blue. Fading only the
    // incoming windows up over the desktop would show red over a dark backdrop, never blue.
    wlc_phase("switching back and sampling the fade");
    wf_switch(home);
    bool blended = false;
    for (int i = 0; i < 12 && !blended; i++) {
        wlc_pump(c, 50);
        const uint32_t px = wf_centre(c, out);
        blended = ((px >> 16) & 0xff) >= 64 && (px & 0xff) >= 64;
        wlc_log("t+%dms centre %08x", (i + 1) * 50, px);
    }
    if (!blended)
        wlc_die("the centre never showed a red/blue blend; the switch did not crossfade");

    wlc_pump(c, 1200);
    const uint32_t end = wf_centre(c, out);
    if (!wlc_color_near(end, WF_RED, 4))
        wlc_die("after the fade the centre is %08x, not the red window", end);
    wlc_log("crossfade blended both frames and settled on the new workspace");

    wlc_hold_point(c);
    wlc_destroy(blue);
    wlc_destroy(red);
}

// --- rule-geom ------------------------------------------------------------------------
// windowrule size= and position=: the float opens at the rule's size, not its own, with its
// top-left at the rule's offset (position beats center). Checked by screenshot.

static void s_rule_geom(struct wlc* c) {
    if (c->out_w <= 0 || c->out_h <= 0)
        wlc_die("no output mode; nothing to compute expected coordinates from");
    const int W = c->out_w, H = c->out_h;
    struct win* bg = wlc_toplevel(c, W, H, "skoll-test rule-geom-bg");
    wlc_map(bg, RED);

    wlc_phase("floating a 300x220 window that a rule sizes to 400x200 at 100,50");
    struct win* top = wlc_toplevel(c, 300, 220, "skoll-test rule-geom-float");
    wlc_map(top, BLUE);
    if (top->cfg_width != 400 || top->cfg_height != 200)
        wlc_die("rule size not configured: got %dx%d, expected 400x200", top->cfg_width, top->cfg_height);
    wlc_paint(top, BLUE);
    wlc_roundtrip(c);
    wlc_pump(c, 200);

    struct wlc_shot* shot = wlc_capture(c, 0);
    const struct {
        int x, y;
        uint32_t want;
    } probes[] = {
        {102, 52, BLUE},  // just inside the top-left corner
        {497, 247, BLUE}, // just inside the bottom-right corner
        {97, 100, RED},   // left of it
        {200, 47, RED},   // above it
        {503, 100, RED},  // right of it
        {200, 253, RED},  // below it
    };
    for (size_t i = 0; i < sizeof probes / sizeof probes[0]; i++) {
        const uint32_t px = wlc_pixel(shot, probes[i].x, probes[i].y);
        if (!wlc_color_near(px, probes[i].want, 4))
            wlc_die("pixel %d,%d is %s, expected %s",
                    probes[i].x,
                    probes[i].y,
                    wlc_color_str(px),
                    wlc_color_str(probes[i].want));
    }
    wlc_shot_free(shot);
    wlc_log("float is 400x200 at 100,50");
    wlc_destroy(top);
    wlc_destroy(bg);
}

// --- cross-drag / ws-binding ----------------------------------------------------------
//
// Both assert on state a client can only see through the control socket and wl_surface
// enter/leave: which monitor a drag landed on, and which monitor a workspace is bound to.

struct ipc_out {
    char name[64];
    int x, y, w, h, active;
};

static int ipc_outputs(struct ipc_out* o, int max) {
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no control socket; cannot read the output layout");
    const char* p = strstr(snap, "\"outputs\":[");
    if (!p)
        wlc_die("state feed has no outputs array");
    const char* end = strstr(p, "],\"cursor\"");
    int n = 0;
    while (n < max) {
        const char* nm = strstr(p, "\"name\":\"");
        if (!nm || (end && nm > end))
            break;
        nm += 8;
        const char* e = strchr(nm, '"');
        if (!e)
            break;
        const int len = (int)(e - nm) < 63 ? (int)(e - nm) : 63;
        memcpy(o[n].name, nm, (size_t)len);
        o[n].name[len] = 0;
        const char* act = strstr(e, "\"active\":");
        const char* xs = act ? strstr(act, "\"x\":") : NULL;
        const char* ys = xs ? strstr(xs, "\"y\":") : NULL;
        const char* ws = ys ? strstr(ys, "\"width\":") : NULL;
        const char* hs = ws ? strstr(ws, "\"height\":") : NULL;
        if (!act || !xs || !ys || !ws || !hs)
            break;
        o[n].active = atoi(act + 9);
        o[n].x = atoi(xs + 4);
        o[n].y = atoi(ys + 4);
        o[n].w = atoi(ws + 8);
        o[n].h = atoi(hs + 9);
        p = hs + 9;
        n++;
    }
    return n;
}

struct test_head {
    struct zwlr_output_head_v1* proxy;
    bool enabled;
    int x, y;
};

struct test_output_manager {
    struct zwlr_output_manager_v1* proxy;
    struct test_head heads[2];
    unsigned count;
    uint32_t serial;
};

static int config_head_event(const void* impl, void* target, uint32_t opcode,
                             const struct wl_message* msg, union wl_argument* args) {
    (void)impl;
    (void)opcode;
    struct test_head* head = wl_proxy_get_user_data(target);
    if (!strcmp(msg->name, "enabled"))
        head->enabled = args[0].i;
    else if (!strcmp(msg->name, "position")) {
        head->x = args[0].i;
        head->y = args[1].i;
    }
    return 0;
}

static void config_new_head(void* data, struct zwlr_output_manager_v1* manager,
                            struct zwlr_output_head_v1* proxy) {
    (void)manager;
    struct test_output_manager* state = data;
    if (state->count == 2)
        wlc_die("output-config: expected two heads");
    struct test_head* head = &state->heads[state->count++];
    head->proxy = proxy;
    wl_proxy_add_dispatcher((struct wl_proxy*)proxy, config_head_event, NULL, head);
}

static void config_done(void* data, struct zwlr_output_manager_v1* manager, uint32_t serial) {
    (void)manager;
    ((struct test_output_manager*)data)->serial = serial;
}

static const struct zwlr_output_manager_v1_listener config_manager_listener = {
    .head = config_new_head,
    .done = config_done,
};

static void config_registry(void* data, struct wl_registry* reg, uint32_t id,
                            const char* interface, uint32_t version) {
    if (strcmp(interface, zwlr_output_manager_v1_interface.name))
        return;
    struct test_output_manager* state = data;
    state->proxy = wl_registry_bind(reg, id, &zwlr_output_manager_v1_interface, version < 4 ? version : 4);
    zwlr_output_manager_v1_add_listener(state->proxy, &config_manager_listener, state);
}

static void config_registry_remove(void* data, struct wl_registry* reg, uint32_t id) {
    (void)data;
    (void)reg;
    (void)id;
}

static const struct wl_registry_listener config_registry_listener = {
    .global = config_registry,
    .global_remove = config_registry_remove,
};

static int config_result(const void* impl, void* target, uint32_t opcode,
                         const struct wl_message* msg, union wl_argument* args) {
    (void)impl;
    (void)opcode;
    (void)args;
    int* result = wl_proxy_get_user_data(target);
    *result = !strcmp(msg->name, "succeeded") ? 1 : !strcmp(msg->name, "failed") ? -1 : -2;
    return 0;
}

static void config_request(struct wlc* c, struct test_output_manager* state, bool test,
                           unsigned enabled_count, int second_x, int expected) {
    struct zwlr_output_configuration_v1* config =
        zwlr_output_manager_v1_create_configuration(state->proxy, state->serial);
    int result = 0;
    wl_proxy_add_dispatcher((struct wl_proxy*)config, config_result, NULL, &result);
    for (unsigned i = 0; i < state->count; i++) {
        if (i >= enabled_count) {
            zwlr_output_configuration_v1_disable_head(config, state->heads[i].proxy);
            continue;
        }
        struct zwlr_output_configuration_head_v1* head =
            zwlr_output_configuration_v1_enable_head(config, state->heads[i].proxy);
        zwlr_output_configuration_head_v1_set_custom_mode(head, 1024, 640, 0);
        zwlr_output_configuration_head_v1_set_position(head, i == 0 ? -120 : second_x, 75);
    }
    if (test)
        zwlr_output_configuration_v1_test(config);
    else
        zwlr_output_configuration_v1_apply(config);
    wlc_roundtrip(c);
    wlc_roundtrip(c);
    if (result != expected)
        wlc_die("output-config: result %d, expected %d", result, expected);
    zwlr_output_configuration_v1_destroy(config);
}

static void s_output_config(struct wlc* c) {
    struct test_output_manager state = {0};
    struct wl_registry* registry = wl_display_get_registry(c->display);
    wl_registry_add_listener(registry, &config_registry_listener, &state);
    wlc_roundtrip(c);
    wlc_roundtrip(c);
    if (state.count != 2 || !state.serial)
        wlc_die("output-config: no initial two-head configuration");
    int first_x = state.heads[0].x;
    int first_y = state.heads[0].y;
    config_request(c, &state, false, 2, 2147483647, -1);
    config_request(c, &state, true, 2, 920, 1);
    if (state.heads[0].x != first_x || state.heads[0].y != first_y)
        wlc_die("output-config: test or failed apply changed a head position");

    config_request(c, &state, false, 2, 920, 1);
    if (state.heads[0].x != -120 || state.heads[0].y != 75 || state.heads[1].x != 920)
        wlc_die("output-config: committed positions were not advertised");
    struct ipc_out outputs[2];
    if (ipc_outputs(outputs, 2) != 2)
        wlc_die("output-config: IPC lost a head");
    for (int i = 0; i < 2; i++) {
        if (outputs[i].w != 1024 || outputs[i].h != 640 || outputs[i].y != 75)
            wlc_die("output-config: IPC did not project the custom mode and position");
    }

    config_request(c, &state, false, 1, 920, 1);
    if (state.heads[1].enabled || ipc_outputs(outputs, 2) != 2)
        wlc_die("output-config: disabled head missing or still enabled");
    int absent = outputs[0].w == 0 ? 0 : 1;
    if (outputs[absent].w || outputs[absent].active)
        wlc_die("output-config: disabled head remains in the workspace layout");

    config_request(c, &state, false, 0, 920, 1);
    wlc_keyboard_init(c);
    int enters = c->kb_enters;
    struct win* pending = wlc_toplevel(c, 300, 200, "output-config deferred window");
    wlc_wait_configure(pending);
    wlc_paint(pending, BLUE);
    wlc_roundtrip(c);
    if (c->kb_enters != enters)
        wlc_die("output-config: a window took focus without an output");

    config_request(c, &state, false, 2, 920, 1);
    if (ipc_outputs(outputs, 2) != 2 || !state.heads[1].enabled || state.heads[1].x != 920 ||
        outputs[absent].w <= 0 || !outputs[absent].active)
        wlc_die("output-config: re-enabled head enabled=%d x=%d width=%d workspace=%d",
                state.heads[1].enabled, state.heads[1].x, outputs[absent].w, outputs[absent].active);
    wlc_pump(c, 80);
    if (pending->cfg_width != 350 || pending->cfg_height != 210 || c->kb_enters != enters)
        wlc_die("output-config: deferred map lost its size or skip-focus rule");
    wlc_destroy(pending);
    wl_registry_destroy(registry);
    wl_proxy_destroy((struct wl_proxy*)state.proxy);
    for (unsigned i = 0; i < state.count; i++)
        wl_proxy_destroy((struct wl_proxy*)state.heads[i].proxy);
}

// Active workspace (1-based) of the leftmost/rightmost output by layout position.
static int active_at_edge(bool rightmost) {
    struct ipc_out o[8];
    const int n = ipc_outputs(o, 8);
    if (n < 1)
        wlc_die("no outputs in the state feed");
    int best = 0;
    for (int i = 1; i < n; i++)
        if (rightmost ? o[i].x > o[best].x : o[i].x < o[best].x)
            best = i;
    return o[best].active;
}

// Workspace (1-based) of the window whose title is `title`, per the control socket.
static int window_workspace(const char* title) {
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no control socket; cannot read a window's workspace");
    const char* p = strstr(snap, title);
    if (!p)
        wlc_die("window \"%s\" is not in the state snapshot", title);
    const char* w = strstr(p, "\"workspace\":");
    if (!w)
        wlc_die("no workspace field after \"%s\"", title);
    return atoi(w + 12);
}

// Geometry (layout coordinates) of the window whose title is `title`.
struct win_rect {
    int x, y, w, h;
};

static struct win_rect window_rect(const char* title) {
    char snap[16384];
    if (!ipc_snapshot(snap, sizeof snap))
        wlc_die("no control socket; cannot read a window's geometry");
    const char* p = strstr(snap, title);
    if (!p)
        wlc_die("window \"%s\" is not in the state snapshot", title);
    const char* ws = strstr(p, "\"workspace\":");
    const char* xs = ws ? strstr(ws, "\"x\":") : NULL;
    const char* ys = xs ? strstr(xs, "\"y\":") : NULL;
    const char* w = ys ? strstr(ys, "\"width\":") : NULL;
    const char* h = w ? strstr(w, "\"height\":") : NULL;
    if (!xs || !ys || !w || !h)
        wlc_die("no geometry field after \"%s\"", title);
    return (struct win_rect){atoi(xs + 4), atoi(ys + 4), atoi(w + 8), atoi(h + 9)};
}

static void s_cross_drag(struct wlc* c) {
    if (c->n_outputs < 2)
        wlc_die("need two outputs to drag between monitors; backend gave %d", c->n_outputs);
    if (c->out_w <= 0 || c->out_h <= 0)
        wlc_die("no output mode");

    wlc_phase("map the dragged tile alone on the first monitor");
    struct win* a = wlc_toplevel(c, 400, 300, "skoll-test cross-drag-a");
    wlc_map(a, BLUE);
    wlc_hold_point(c);

    // Seed a window on the second monitor. A fresh session shows workspace 2 there; address
    // it by number so the test doesn't hardcode which workspace the policy picked.
    wlc_phase("seed a window on the second monitor");
    struct win* b = wlc_toplevel(c, 400, 300, "skoll-test cross-drag-b");
    wlc_map(b, GREEN);
    if (active_at_edge(true) != 2)
        wlc_die("second monitor shows workspace %d, expected 2", active_at_edge(true));
    ipc_send("{\"cmd\":\"dispatch\",\"action\":\"send-to-workspace\",\"arg\":\"2\"}");
    wlc_pump(c, 300);
    if (window_workspace("skoll-test cross-drag-b") != 2)
        wlc_die("the seed window did not land on workspace 2");
    if (b->n_entered != 1)
        wlc_die("seed window is on %d outputs, expected exactly one", b->n_entered);
    struct wl_output* const second = b->entered[0];

    wlc_phase("Super + drag the tile onto the other monitor");
    // The first motion after the virtual pointer is created can be swallowed while the seat
    // seats it; settle with one move inside the tile, then aim at its centre.
    wlc_pointer_to(c, 100, 100);
    wlc_pump(c, 60);
    wlc_pointer_to(c, c->out_w / 2, c->out_h / 2);
    wlc_pump(c, 80);
    if (c->enter_surface != a->surface)
        wlc_die("the pointer is not over the tile to drag (enter=%p want=%p at %d,%d)",
                (void*)c->enter_surface,
                (void*)a->surface,
                c->px,
                c->py);
    wlc_keyboard_modifiers(c, 64, 0, 0, 0);
    wlc_pointer_button(c, BTN_LEFT, true);
    wlc_pump(c, 80);
    ipc_send("{\"cmd\":\"workspace\",\"n\":3}");
    wlc_pump(c, 100);
    wlc_pointer_button(c, BTN_LEFT, false);
    ipc_send("{\"cmd\":\"workspace\",\"n\":1}");
    wlc_pump(c, 100);
    if (window_workspace("skoll-test cross-drag-a") != 1)
        wlc_die("workspace switch lost the lifted tile");

    wlc_pointer_button(c, BTN_LEFT, true);
    wlc_pump(c, 80);
    zwlr_virtual_pointer_v1_destroy(c->vp);
    c->vp = NULL;
    wlc_roundtrip(c);
    if (window_workspace("skoll-test cross-drag-a") != 1)
        wlc_die("pointer removal lost the lifted tile");
    wlc_pointer_to(c, c->out_w / 2, c->out_h / 2);
    wlc_pump(c, 80);
    wlc_keyboard_modifiers(c, 64 /* Mod4 / Super */, 0, 0, 0);
    wlc_pointer_button(c, BTN_LEFT, true);
    wlc_pump(c, 80);
    wlc_pointer_to(c, 1000000, 1000000); // clamps to the layout's bottom-right = second monitor
    wlc_pump(c, 120);
    wlc_pointer_button(c, BTN_LEFT, false);
    wlc_pump(c, 300);
    wlc_keyboard_modifiers(c, 0, 0, 0, 0);

    if (a->n_entered != 1 || a->entered[0] != second)
        wlc_die("the dragged window did not end up on the second monitor");
    if (window_workspace("skoll-test cross-drag-a") != 2)
        wlc_die("the dragged window is on workspace %d, expected 2",
                window_workspace("skoll-test cross-drag-a"));
    // The window already on the target monitor must not be displaced back.
    if (b->n_entered != 1 || b->entered[0] != second)
        wlc_die("the resident window was kicked off its monitor; cross-monitor swap is back");
    if (window_workspace("skoll-test cross-drag-b") != 2)
        wlc_die("the resident window changed workspace; cross-monitor swap is back");
    wlc_log("dragged window moved across, resident stayed put");

    wlc_destroy(b);
    wlc_destroy(a);
    wlc_roundtrip(c);
}

static void s_ws_binding(struct wlc* c) {
    if (c->n_outputs < 2)
        wlc_die("need two outputs; backend gave %d", c->n_outputs);
    if (active_at_edge(false) != 1 || active_at_edge(true) != 2)
        wlc_die("fresh layout shows workspaces %d/%d, expected 1 and 2",
                active_at_edge(false),
                active_at_edge(true));

    wlc_phase("map a window on the first monitor");
    struct win* a = wlc_toplevel(c, 400, 300, "skoll-test ws-binding");
    wlc_map(a, BLUE);
    wlc_hold_point(c);

    wlc_phase("open free workspace 3 on the focused monitor");
    ipc_send("{\"cmd\":\"workspace\",\"n\":3}");
    wlc_pump(c, 250);
    if (active_at_edge(false) != 3)
        wlc_die("free workspace opened on workspace %d, expected the focused first monitor",
                active_at_edge(false));

    // Leave it empty: it must release so it can be claimed elsewhere next time.
    wlc_phase("leave empty workspace 3");
    ipc_send("{\"cmd\":\"workspace\",\"n\":1}");
    wlc_pump(c, 250);
    if (active_at_edge(false) != 1)
        wlc_die("did not return to workspace 1");

    wlc_phase("close the window and point the cursor at the second monitor");
    wlc_destroy(a);
    wlc_roundtrip(c);
    wlc_pump(c, 150);
    wlc_pointer_to(c, 1000000, 1000000);
    wlc_pump(c, 150);

    // If workspace 3 was released, it now opens on the focused second monitor; if it stayed
    // pinned, the switch lands on the first monitor instead.
    wlc_phase("reopen the released workspace 3");
    ipc_send("{\"cmd\":\"workspace\",\"n\":3}");
    wlc_pump(c, 300);
    if (active_at_edge(true) != 3)
        wlc_die("released workspace 3 did not open on the focused second monitor (it shows %d)",
                active_at_edge(true));
    if (active_at_edge(false) != 1)
        wlc_die("the first monitor was disturbed; it now shows workspace %d", active_at_edge(false));
    wlc_log("empty, left workspace was released and reopened on the focused monitor");
}

// Dragging onto a monitor that shows an empty workspace must move the window there, not
// refuse it for lack of a tile to swap with.
static void s_empty_drag(struct wlc* c) {
    if (c->n_outputs < 2)
        wlc_die("need two outputs; backend gave %d", c->n_outputs);
    if (active_at_edge(true) != 2)
        wlc_die("second monitor shows workspace %d, expected the empty workspace 2", active_at_edge(true));

    wlc_phase("map a tile on the first monitor, leave the second empty");
    struct win* a = wlc_toplevel(c, 400, 300, "skoll-test empty-drag");
    wlc_map(a, BLUE);
    if (a->n_entered != 1)
        wlc_die("window is on %d outputs, expected one", a->n_entered);
    struct wl_output* const first = a->entered[0];

    wlc_phase("Super + drag it onto the empty monitor");
    wlc_pointer_to(c, 100, 100);
    wlc_pump(c, 60);
    wlc_pointer_to(c, c->out_w / 2, c->out_h / 2);
    wlc_pump(c, 80);
    if (c->enter_surface != a->surface)
        wlc_die("the pointer is not over the tile to drag");
    wlc_keyboard_modifiers(c, 64 /* Mod4 / Super */, 0, 0, 0);
    wlc_pointer_button(c, BTN_LEFT, true);
    wlc_pump(c, 80);
    wlc_pointer_to(c, 1000000, 1000000); // clamps onto the second monitor
    wlc_pump(c, 120);
    wlc_pointer_button(c, BTN_LEFT, false);
    wlc_pump(c, 300);
    wlc_keyboard_modifiers(c, 0, 0, 0, 0);

    if (a->n_entered != 1 || a->entered[0] == first)
        wlc_die("dragging onto an empty monitor did not move the window");
    if (window_workspace("skoll-test empty-drag") != 2)
        wlc_die("the window is on workspace %d, expected the empty workspace 2",
                window_workspace("skoll-test empty-drag"));
    wlc_log("window moved onto an empty monitor");

    wlc_destroy(a);
    wlc_roundtrip(c);
}

// Pulling a tiled window out of dwindle must reflow the siblings immediately (no gap), and
// the drop must insert it beside the tile under the cursor, on the cursor's half.
static void s_drag_insert(struct wlc* c) {
    if (c->out_w <= 0 || c->out_h <= 0)
        wlc_die("no output mode");

    wlc_phase("two tiles side by side");
    struct win* a = wlc_toplevel(c, 400, 300, "skoll-test drag-insert-a");
    wlc_map(a, BLUE);
    struct win* b = wlc_toplevel(c, 400, 300, "skoll-test drag-insert-b");
    wlc_map(b, GREEN);
    wlc_pump(c, 200);

    struct win_rect ra = window_rect("skoll-test drag-insert-a");
    struct win_rect rb = window_rect("skoll-test drag-insert-b");
    if (ra.x >= rb.x)
        wlc_die("expected A left of B before the drag, got A.x=%d B.x=%d", ra.x, rb.x);
    if (rb.w > c->out_w * 3 / 4)
        wlc_die("B already fills the output before the drag");

    wlc_phase("grab A: it leaves the tree and B should fill the gap");
    const int cx = ra.x + ra.w / 2, cy = ra.y + ra.h / 2;
    wlc_pointer_to(c, ra.x + 20, ra.y + 20); // settle the freshly created virtual pointer
    wlc_pump(c, 60);
    wlc_pointer_to(c, cx, cy);
    wlc_pump(c, 60);
    if (c->enter_surface != a->surface)
        wlc_die("the pointer is not over A");
    wlc_keyboard_modifiers(c, 64 /* Mod4 / Super */, 0, 0, 0);
    wlc_pointer_button(c, BTN_LEFT, true);
    wlc_pump(c, 200);

    rb = window_rect("skoll-test drag-insert-b");
    if (rb.w < c->out_w * 3 / 4)
        wlc_die("B stayed %dx%d while A was dragged; the layout did not reflow (a gap remains)", rb.w, rb.h);

    wlc_phase("drop A on the right half: it must land to the right of B");
    wlc_pointer_to(c, c->out_w * 3 / 4, c->out_h / 2);
    wlc_pump(c, 120);
    wlc_pointer_button(c, BTN_LEFT, false);
    wlc_pump(c, 250);
    wlc_keyboard_modifiers(c, 0, 0, 0, 0);

    ra = window_rect("skoll-test drag-insert-a");
    rb = window_rect("skoll-test drag-insert-b");
    if (ra.x <= rb.x)
        wlc_die("dropped on the right half but A landed at x=%d, B at x=%d", ra.x, rb.x);
    if (window_workspace("skoll-test drag-insert-a") != window_workspace("skoll-test drag-insert-b"))
        wlc_die("the drop moved the window onto another workspace");
    wlc_log("siblings reflowed during the drag and A landed on the cursor's side");

    wlc_destroy(b);
    wlc_destroy(a);
    wlc_roundtrip(c);
}

// A new window must open on the monitor the cursor is on, even while keyboard focus is still
// on a window of the other monitor.
static void s_cursor_output(struct wlc* c) {
    if (c->n_outputs < 2)
        wlc_die("need two outputs; backend gave %d", c->n_outputs);
    if (active_at_edge(false) != 1 || active_at_edge(true) != 2)
        wlc_die("fresh layout shows workspaces %d/%d, expected 1 and 2",
                active_at_edge(false),
                active_at_edge(true));

    wlc_phase("open a window on the first monitor");
    wlc_pointer_to(c, 100, 100); // settle the virtual pointer onto the first monitor
    wlc_pump(c, 60);
    struct win* a = wlc_toplevel(c, 400, 300, "skoll-test cursor-output-a");
    wlc_map(a, BLUE);
    wlc_pump(c, 150);
    if (a->n_entered != 1)
        wlc_die("the first window is on %d outputs", a->n_entered);
    struct wl_output* const first = a->entered[0];
    if (window_workspace("skoll-test cursor-output-a") != 1)
        wlc_die("the first window did not open on the first monitor");

    wlc_phase("move the cursor to the second monitor and open another");
    wlc_pointer_to(c, 1000000, 1000000); // clamps onto the second monitor
    wlc_pump(c, 120);
    struct win* b = wlc_toplevel(c, 400, 300, "skoll-test cursor-output-b");
    wlc_map(b, GREEN);
    wlc_pump(c, 200);

    if (b->n_entered != 1 || b->entered[0] == first)
        wlc_die("the new window opened on the focused window's monitor, not the cursor's");
    if (window_workspace("skoll-test cursor-output-b") != 2)
        wlc_die("the new window is on workspace %d, expected 2",
                window_workspace("skoll-test cursor-output-b"));
    if (window_workspace("skoll-test cursor-output-a") != 1 || a->n_entered != 1 || a->entered[0] != first)
        wlc_die("the first window was disturbed by opening the second");
    wlc_log("the new window followed the cursor to the second monitor");

    wlc_destroy(b);
    wlc_destroy(a);
    wlc_roundtrip(c);
}

// --- confine ---------------------------------------------------------------------------

static bool cursor_pos(int* x, int* y) {
    char buf[1 << 16];
    if (!ipc_snapshot(buf, sizeof buf))
        return false;
    const char* p = strstr(buf, "\"cursor\":{");
    if (!p)
        return false;
    p = strstr(p, "\"x\":");
    if (!p)
        return false;
    *x = atoi(p + 4);
    p = strstr(p, "\"y\":");
    if (!p)
        return false;
    *y = atoi(p + 4);
    return true;
}

static void s_confine(struct wlc* c) {
    wlc_phase("mapping a fullscreen window for the confined pointer");
    struct win* t = wlc_toplevel(c, 500, 400, "skoll-test confine");
    wlc_map(t, BLUE);
    xdg_toplevel_set_fullscreen(t->toplevel, NULL);
    wlc_pump(c, 100);
    wlc_paint(t, BLUE); // adopt the fullscreen configure so the surface covers the output
    wlc_pump(c, 100);

    // The constraint only applies to the surface that already holds pointer focus.
    wlc_pointer_to(c, 100, 100);
    wlc_pump(c, 60);
    wlc_pointer_to(c, c->out_w / 2, c->out_h / 2);
    wlc_pump(c, 80);
    if (c->enter_surface != t->surface)
        wlc_die("the pointer is not over the confined window");

    int before_x = 0, before_y = 0;
    if (!cursor_pos(&before_x, &before_y))
        wlc_die("no cursor position in the IPC snapshot");

    wlc_phase("confine with an empty region");
    wlc_confine_pointer(t);
    wlc_pump(c, 100);

    wlc_pointer_to(c, c->out_w / 2 + 40, c->out_h / 2 + 40);
    wlc_pump(c, 120);

    int after_x = 0, after_y = 0;
    if (!cursor_pos(&after_x, &after_y))
        wlc_die("no cursor position after the confined move");
    if (after_x == before_x && after_y == before_y)
        wlc_die("an empty confine region froze the cursor at %d,%d", before_x, before_y);

    wlc_destroy(t);
    wlc_roundtrip(c);
}

const struct scenario scenarios[] = {
    {"popup", s_popup, "toplevel -> popup -> nested popup, grab, reposition, off-screen anchor"},
    {"layer-popup", s_layer_popup, "corner-anchored popup and submenu on a full-output layer surface"},
    {"resize", s_resize, "resize storm at illegal-looking-but-legal sizes, interactive resize"},
    {"fullscreen", s_fullscreen, "fullscreen toggling, per-output, with popups, before first map"},
    {"dnd", s_dnd, "start_drag with an icon; source and icon destroyed mid-drag"},
    {"grab", s_grab, "nested popup grabs, grab stack unwinding, illegal grabs"},
    {"subsurface", s_subsurface, "3-deep sync/desync subsurfaces, restacking, orphaning"},
    {"scale", s_scale, "buffer scale churn, fractional scale via viewport, crop/stretch"},
    {"destroy-parent", s_destroy_parent, "destroy the parent under a live nested popup"},
    {"hotplug", s_hotplug, "output enable/disable churn under mapped surfaces"},
    {"workspace", s_workspace, "ext-workspace-v1: list, activate from the client, follow a switch"},
    {"dialog", s_dialog, "xdg-dialog-v1: a modal dialog holds focus, and stays stacked above its parent"},
    {"icon", s_icon, "xdg-toplevel-icon-v1: icon name reaches the feed; buffer-only and unset clear it"},
    {"foreign", s_foreign, "xdg-foreign: export a toplevel, import it, parent a second window to it"},
    {"toplevel-tag",
     s_toplevel_tag,
     "xdg-toplevel-tag-v1: a tag set before map reaches the feed and dies with the window"},
    {"toplevel-drag", s_toplevel_drag, "xdg-toplevel-drag-v1: a tab torn out follows the cursor to the drop"},
    {"bell", s_bell, "xdg-system-bell-v1: a bell flags the window it names, not the focused one"},
    {"tearing", s_tearing, "tearing-control-v1: an async hint on a fullscreen window keeps frames flowing"},
    {"fixes", s_fixes, "wl_fixes: registries can be destroyed and the compositor keeps serving"},
    {"pixels", s_pixels, "screenshot oracle: window geometry and rounded corners"},
    {"xx-hotkey",
     s_xx_hotkey,
     "xx-hotkey-v1: a client binds a key directly and receives bound, triggered, and released"},
    {"focus-grab",
     s_focus_grab,
     "hyprland-focus-grab-v1: a click outside the whitelist clears the grab; a click inside does not"},
    {"ipc", s_ipc, "control socket as a stream: split commands, oversized commands, many clients"},
    {"keybind", s_keybind, "a bound key reaches neither half to the client; a held binde stops with its keyboard"},
    {"evil", s_evil, "stale acks, commits between configures, self-resize, destroy/recreate"},
    {"ws-fade", s_ws_fade, "workspace switch crossfades the outgoing frame into the incoming one"},
    {"rule-geom", s_rule_geom, "windowrule size= and position= place a float by screenshot"},
    {"cross-drag", s_cross_drag, "Super+drag a tiled window across monitors moves it without swapping"},
    {"empty-drag", s_empty_drag, "Super+drag onto a monitor showing an empty workspace moves the window there"},
    {"drag-insert", s_drag_insert, "tiled drag reflows siblings live and inserts on the cursor's side"},
    {"cursor-output", s_cursor_output, "a new window opens on the monitor under the cursor"},
    {"output-config", s_output_config, "test and apply custom modes, positions and enabled heads"},
    {"shortcuts-inhibit", s_shortcuts_inhibit, "filter binds for the actual keyboard focus"},
    {"ws-binding", s_ws_binding, "workspaces pin to shown/busy outputs and release when empty and left"},
    {"confine", s_confine, "an empty pointer-confine region means the whole surface, not a frozen cursor"},
    {NULL, NULL, NULL},
};
