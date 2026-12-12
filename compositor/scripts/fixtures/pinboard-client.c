// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

/* Pinboard protocol regression client.
 *
 * Driven by test-pinboard.py across internal/external/compare policies. It maps
 * real xdg-toplevel windows, pins them through their own ext-foreign-toplevel
 * handles, and asserts the aqueous-pinboard-v1 event contract (ordering, focus,
 * per-seat visibility, reject reasons) plus the window-info v11 pinned bit.
 *
 * Patterns (shm draw, configure ack, WAIT, second-connection protocol-error
 * isolation, minimal external WM) follow aqueous-protocols.c. */

#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>

#include "aqueous-pinboard-v1-client-protocol.h"
#include "aqueous-window-info-v1-client-protocol.h"
#include "aqueous-window-management-v1-client-protocol.h"
#include "ext-foreign-toplevel-list-client-protocol.h"
#include "ext-workspace-client-protocol.h"
#include "session-lock-client-protocol.h"
#include "xdg-shell-client-protocol.h"

/* ---- global client state ---- */
static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *wm_base;
static struct ext_foreign_toplevel_list_v1 *ftl;
static struct aqueous_pinboard_manager_v1 *pb_manager;
static struct aqueous_window_info_manager_v1 *info_manager;
static struct ext_workspace_manager_v1 *ws_manager;
static struct ext_session_lock_manager_v1 *lock_manager;
static struct wl_output *outputs[16];
static unsigned noutputs;
static bool external; /* external or compare policy: an external WM is required */

/* Monotonic event sequence used to assert cross-object ordering. */
static unsigned seq;

/* ---- pinboard event tracking ---- */
static struct aqueous_pinboard_seat_v1 *pb_seat;
static bool pb_shown;
static unsigned pinned_count, unpinned_count, rejected_count, shown_count, hidden_count;
static struct ext_foreign_toplevel_handle_v1 *last_pinned, *last_unpinned, *last_rejected;
static uint32_t last_unpin_reason, last_reject_reason, last_hidden_reason;
static unsigned pinned_seq, unpinned_seq, rejected_seq, shown_seq, hidden_seq;

static void pb_pinned(void *data, struct aqueous_pinboard_manager_v1 *m,
                      struct ext_foreign_toplevel_handle_v1 *window) {
    (void)data; (void)m;
    last_pinned = window; pinned_count++; pinned_seq = ++seq;
}
static void pb_unpinned(void *data, struct aqueous_pinboard_manager_v1 *m,
                        struct ext_foreign_toplevel_handle_v1 *window, uint32_t reason) {
    (void)data; (void)m;
    last_unpinned = window; last_unpin_reason = reason; unpinned_count++; unpinned_seq = ++seq;
}
static void pb_rejected(void *data, struct aqueous_pinboard_manager_v1 *m,
                        struct ext_foreign_toplevel_handle_v1 *window, uint32_t reason) {
    (void)data; (void)m;
    last_rejected = window; last_reject_reason = reason; rejected_count++; rejected_seq = ++seq;
}
static const struct aqueous_pinboard_manager_v1_listener pb_listener = {
    .pinned = pb_pinned, .unpinned = pb_unpinned, .pin_rejected = pb_rejected,
};
static void seat_shown(void *data, struct aqueous_pinboard_seat_v1 *s) {
    (void)data; (void)s;
    pb_shown = true; shown_count++; shown_seq = ++seq;
}
static void seat_hidden(void *data, struct aqueous_pinboard_seat_v1 *s, uint32_t reason) {
    (void)data; (void)s;
    pb_shown = false; last_hidden_reason = reason; hidden_count++; hidden_seq = ++seq;
}
static const struct aqueous_pinboard_seat_v1_listener pb_seat_listener = {
    .shown = seat_shown, .hidden = seat_hidden,
};

/* ---- timing / roundtrip helpers ---- */
static double monotonic_seconds(void) {
    struct timespec now;
    assert(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    return now.tv_sec + now.tv_nsec / 1e9;
}
static void roundtrips(void) {
    for (unsigned i = 0; i < 8; i++) assert(wl_display_roundtrip(display) >= 0);
}
#define WAIT(condition) do { \
    double deadline = monotonic_seconds() + 5.0; \
    while (!(condition)) { \
        roundtrips(); \
        if (monotonic_seconds() >= deadline) { \
            fprintf(stderr, "timed out waiting for %s\n", #condition); \
            abort(); \
        } \
        struct timespec delay = {.tv_nsec = 1000000}; \
        nanosleep(&delay, NULL); \
    } \
} while (0)

/* ---- shm drawing (from aqueous-protocols.c) ---- */
static void buffer_release(void *data, struct wl_buffer *buffer) {
    (void)data; wl_buffer_destroy(buffer);
}
static const struct wl_buffer_listener buffer_listener = {.release = buffer_release};
static void draw(struct wl_surface *surface, int width, int height, uint32_t color) {
    size_t size = (size_t)width * height * 4;
    int fd = memfd_create("pinboard-pixels", MFD_CLOEXEC);
    assert(fd >= 0 && ftruncate(fd, (off_t)size) == 0);
    uint32_t *pixels = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    assert(pixels != MAP_FAILED);
    for (size_t i = 0; i < size / 4; i++) pixels[i] = color;
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int)size);
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, WL_SHM_FORMAT_XRGB8888);
    wl_buffer_add_listener(buffer, &buffer_listener, NULL);
    wl_surface_attach(surface, buffer, 0, 0);
    wl_surface_damage(surface, 0, 0, width, height);
    wl_surface_commit(surface);
    wl_shm_pool_destroy(pool);
    munmap(pixels, size);
    close(fd);
}

/* ---- application windows ---- */
struct app_window {
    struct wl_surface *surface;
    struct xdg_surface *xdg;
    struct xdg_toplevel *top;
    int width, height;
    unsigned draws;
    bool activated;
    const char *app_id;
};
static struct app_window appA, appB;

static void app_surface_configure(void *data, struct xdg_surface *surface, uint32_t serial) {
    struct app_window *w = data;
    xdg_surface_ack_configure(surface, serial);
    draw(w->surface, w->width, w->height, 0xff3050a0);
    w->draws++;
}
static const struct xdg_surface_listener app_surface_listener = {.configure = app_surface_configure};
static void app_top_configure(void *data, struct xdg_toplevel *top, int32_t width, int32_t height,
                              struct wl_array *states) {
    struct app_window *w = data;
    (void)top;
    if (width > 0) w->width = width;
    if (height > 0) w->height = height;
    w->activated = false;
    uint32_t *s;
    wl_array_for_each(s, states) {
        if (*s == XDG_TOPLEVEL_STATE_ACTIVATED) w->activated = true;
    }
}
static void app_top_close(void *data, struct xdg_toplevel *top) {
    struct app_window *w = data;
    (void)top;
    /* Compositor-requested close: tear the window down. */
    if (w->top) xdg_toplevel_destroy(w->top);
    if (w->xdg) xdg_surface_destroy(w->xdg);
    if (w->surface) wl_surface_destroy(w->surface);
    w->top = NULL; w->xdg = NULL; w->surface = NULL;
}
static const struct xdg_toplevel_listener app_top_listener = {
    .configure = app_top_configure, .close = app_top_close,
};
static void app_ping(void *data, struct xdg_wm_base *base, uint32_t serial) {
    (void)data; xdg_wm_base_pong(base, serial);
}
static const struct xdg_wm_base_listener app_wm_listener = {.ping = app_ping};

static void create_window(struct app_window *w, const char *app_id) {
    w->app_id = app_id;
    w->width = 320; w->height = 240;
    w->surface = wl_compositor_create_surface(compositor);
    w->xdg = xdg_wm_base_get_xdg_surface(wm_base, w->surface);
    xdg_surface_add_listener(w->xdg, &app_surface_listener, w);
    w->top = xdg_surface_get_toplevel(w->xdg);
    xdg_toplevel_add_listener(w->top, &app_top_listener, w);
    xdg_toplevel_set_app_id(w->top, app_id);
    xdg_toplevel_set_title(w->top, app_id);
    wl_surface_commit(w->surface);
}
static void destroy_window(struct app_window *w) {
    if (w->top) xdg_toplevel_destroy(w->top);
    if (w->xdg) xdg_surface_destroy(w->xdg);
    if (w->surface) wl_surface_destroy(w->surface);
    w->top = NULL; w->xdg = NULL; w->surface = NULL;
}

/* ---- ext-foreign-toplevel handles ---- */
struct foreign {
    struct ext_foreign_toplevel_handle_v1 *handle;
    char app_id[64];
    bool closed;
    unsigned closed_seq;
};
static struct foreign foreigns[8];
static unsigned n_foreign;

static void fh_closed(void *data, struct ext_foreign_toplevel_handle_v1 *h) {
    struct foreign *f = data; (void)h;
    f->closed = true; f->closed_seq = ++seq;
}
static void fh_done(void *data, struct ext_foreign_toplevel_handle_v1 *h) { (void)data; (void)h; }
static void fh_title(void *data, struct ext_foreign_toplevel_handle_v1 *h, const char *title) {
    (void)data; (void)h; (void)title;
}
static void fh_app_id(void *data, struct ext_foreign_toplevel_handle_v1 *h, const char *app_id) {
    struct foreign *f = data; (void)h;
    snprintf(f->app_id, sizeof(f->app_id), "%s", app_id ? app_id : "");
}
static void fh_identifier(void *data, struct ext_foreign_toplevel_handle_v1 *h, const char *id) {
    (void)data; (void)h; (void)id;
}
static const struct ext_foreign_toplevel_handle_v1_listener fh_listener = {
    .closed = fh_closed, .done = fh_done, .title = fh_title,
    .app_id = fh_app_id, .identifier = fh_identifier,
};
static void ftl_toplevel(void *data, struct ext_foreign_toplevel_list_v1 *list,
                         struct ext_foreign_toplevel_handle_v1 *handle) {
    (void)data; (void)list;
    assert(n_foreign < 8);
    struct foreign *f = &foreigns[n_foreign++];
    f->handle = handle;
    ext_foreign_toplevel_handle_v1_add_listener(handle, &fh_listener, f);
}
static void ftl_finished(void *data, struct ext_foreign_toplevel_list_v1 *list) { (void)data; (void)list; }
static const struct ext_foreign_toplevel_list_v1_listener ftl_listener = {
    .toplevel = ftl_toplevel, .finished = ftl_finished,
};
static struct foreign *find_foreign(const char *app_id) {
    for (unsigned i = 0; i < n_foreign; i++)
        if (!foreigns[i].closed && !strcmp(foreigns[i].app_id, app_id)) return &foreigns[i];
    return NULL;
}

/* ---- window-info v11 (pinned bit) ---- */
static uint32_t info_state;
static bool info_done_flag;
static int info_dispatch(const void *impl, void *object, uint32_t opcode,
                         const struct wl_message *message, union wl_argument *args) {
    (void)impl; (void)object; (void)opcode;
    if (!strcmp(message->name, "state")) info_state = args[0].u;
    else if (!strcmp(message->name, "done")) info_done_flag = true;
    return 0;
}
static uint32_t query_info_state(struct ext_foreign_toplevel_handle_v1 *handle) {
    info_state = 0; info_done_flag = false;
    struct aqueous_window_info_v1 *info =
        aqueous_window_info_manager_v1_get_window_info(info_manager, handle);
    assert(info);
    assert(wl_proxy_add_dispatcher((struct wl_proxy *)info, info_dispatch, NULL, NULL) == 0);
    WAIT(info_done_flag);
    uint32_t state = info_state;
    aqueous_window_info_v1_destroy(info);
    return state;
}

/* ---- ext-workspace ---- */
struct ws {
    struct ext_workspace_handle_v1 *handle;
    uint32_t state;
    char name[32];
    bool removed;
};
static struct ws workspaces[16];
static unsigned n_ws;
static bool ws_done_flag;
static int ws_handle_dispatch(const void *impl, void *object, uint32_t opcode,
                              const struct wl_message *message, union wl_argument *args) {
    (void)impl; (void)opcode;
    struct ws *w = wl_proxy_get_user_data(object);
    if (!strcmp(message->name, "state")) w->state = args[0].u;
    else if (!strcmp(message->name, "name")) snprintf(w->name, sizeof(w->name), "%s", args[0].s ? args[0].s : "");
    else if (!strcmp(message->name, "removed")) w->removed = true;
    return 0;
}
static void ws_group(void *data, struct ext_workspace_manager_v1 *m,
                     struct ext_workspace_group_handle_v1 *group) {
    (void)data; (void)m; (void)group; /* groups carry outputs; not needed here */
}
static void ws_workspace(void *data, struct ext_workspace_manager_v1 *m,
                         struct ext_workspace_handle_v1 *handle) {
    (void)data; (void)m;
    assert(n_ws < 16);
    struct ws *w = &workspaces[n_ws++];
    w->handle = handle;
    assert(wl_proxy_add_dispatcher((struct wl_proxy *)handle, ws_handle_dispatch, NULL, w) == 0);
}
static void ws_done(void *data, struct ext_workspace_manager_v1 *m) { (void)data; (void)m; ws_done_flag = true; }
static void ws_finished(void *data, struct ext_workspace_manager_v1 *m) { (void)data; (void)m; }
static const struct ext_workspace_manager_v1_listener ws_listener = {
    .workspace_group = ws_group, .workspace = ws_workspace, .done = ws_done, .finished = ws_finished,
};
static struct ws *active_workspace(void) {
    for (unsigned i = 0; i < n_ws; i++)
        if (!workspaces[i].removed && (workspaces[i].state & EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE))
            return &workspaces[i];
    return NULL;
}
static void activate_workspace(struct ws *target) {
    ext_workspace_handle_v1_activate(target->handle);
    /* ext-workspace buffers requests; commit applies them atomically. */
    ext_workspace_manager_v1_commit(ws_manager);
    WAIT(target->state & EXT_WORKSPACE_HANDLE_V1_STATE_ACTIVE);
}

/* ---- ext-session-lock (internal lock-hide coverage) ---- */
static struct ext_session_lock_v1 *session_lock;
static bool session_locked_flag;
static struct ext_session_lock_surface_v1 *lock_surfaces[16];
static struct wl_surface *lock_wl_surfaces[16];
static unsigned n_lock_surfaces;

static void lock_locked(void *data, struct ext_session_lock_v1 *l) { (void)data; (void)l; session_locked_flag = true; }
static void lock_finished(void *data, struct ext_session_lock_v1 *l) { (void)data; (void)l; }
static const struct ext_session_lock_v1_listener lock_listener = {
    .locked = lock_locked, .finished = lock_finished,
};
static void lock_surface_configure(void *data, struct ext_session_lock_surface_v1 *s,
                                   uint32_t serial, uint32_t width, uint32_t height) {
    struct wl_surface *surface = data;
    ext_session_lock_surface_v1_ack_configure(s, serial);
    draw(surface, (int)width, (int)height, 0xff101010);
}
static const struct ext_session_lock_surface_v1_listener lock_surface_listener = {
    .configure = lock_surface_configure,
};

/* ---- minimal external window manager (external/compare only) ---- */
static struct aqueous_window_manager_v1 *wm_manager;
static struct aqueous_window_v1 *wm_window;
static struct aqueous_node_v1 *wm_node;
static struct aqueous_seat_v1 *wm_seat;
static bool wm_unavailable;
/* When set, the next manage_start pins the (announced but unmapped) window to
 * exercise pin_rejected(no_window) before the window can map. */
static bool pin_no_window_pending;

static int noop_dispatch(const void *impl, void *object, uint32_t opcode,
                         const struct wl_message *message, union wl_argument *args) {
    (void)impl; (void)object; (void)opcode; (void)message; (void)args;
    return 0;
}
static void wm_manage(void) {
    if (wm_window) {
        if (!wm_node) wm_node = aqueous_window_v1_get_node(wm_window);
        if (pin_no_window_pending) {
            struct foreign *f = find_foreign("pinboard.ext");
            if (f) {
                /* The handle is live but the window has not mapped yet (map
                 * follows manage_finish + configure ack + buffer commit). */
                aqueous_pinboard_manager_v1_pin(pb_manager, f->handle);
                pin_no_window_pending = false;
            }
        }
        aqueous_window_v1_propose_dimensions(wm_window, 320, 240);
        if (wm_seat) aqueous_seat_v1_focus_window(wm_seat, wm_window);
    }
    /* Always finish: the compositor disconnects an unresponsive WM after 3s. */
    aqueous_window_manager_v1_manage_finish(wm_manager);
}
static void wm_render(void) {
    if (wm_window && wm_node) {
        aqueous_node_v1_set_position(wm_node, 100, 100);
        aqueous_node_v1_place_top(wm_node);
    }
    aqueous_window_manager_v1_render_finish(wm_manager);
}
static void wm_unavailable_cb(void *data, struct aqueous_window_manager_v1 *m) { (void)data; (void)m; wm_unavailable = true; }
static void wm_finished_cb(void *data, struct aqueous_window_manager_v1 *m) { (void)data; (void)m; }
static void wm_manage_start(void *data, struct aqueous_window_manager_v1 *m) { (void)data; (void)m; wm_manage(); }
static void wm_render_start(void *data, struct aqueous_window_manager_v1 *m) { (void)data; (void)m; wm_render(); }
static void wm_locked(void *data, struct aqueous_window_manager_v1 *m) { (void)data; (void)m; }
static void wm_unlocked(void *data, struct aqueous_window_manager_v1 *m) { (void)data; (void)m; }
static void wm_window_cb(void *data, struct aqueous_window_manager_v1 *m, struct aqueous_window_v1 *window) {
    (void)data; (void)m;
    wm_window = window;
    assert(wl_proxy_add_dispatcher((struct wl_proxy *)window, noop_dispatch, NULL, NULL) == 0);
}
static void wm_output_cb(void *data, struct aqueous_window_manager_v1 *m, struct aqueous_output_v1 *output) {
    (void)data; (void)m;
    assert(wl_proxy_add_dispatcher((struct wl_proxy *)output, noop_dispatch, NULL, NULL) == 0);
}
static void wm_seat_cb(void *data, struct aqueous_window_manager_v1 *m, struct aqueous_seat_v1 *s) {
    (void)data; (void)m;
    wm_seat = s;
    assert(wl_proxy_add_dispatcher((struct wl_proxy *)s, noop_dispatch, NULL, NULL) == 0);
}
static const struct aqueous_window_manager_v1_listener wm_listener = {
    .unavailable = wm_unavailable_cb, .finished = wm_finished_cb,
    .manage_start = wm_manage_start, .render_start = wm_render_start,
    .session_locked = wm_locked, .session_unlocked = wm_unlocked,
    .window = wm_window_cb, .output = wm_output_cb, .seat = wm_seat_cb,
};

/* ---- primary registry ---- */
static void registry_global(void *data, struct wl_registry *registry, uint32_t name,
                            const char *interface, uint32_t version) {
    (void)data;
    if (!strcmp(interface, wl_compositor_interface.name)) {
        compositor = wl_registry_bind(registry, name, &wl_compositor_interface, 4);
    } else if (!strcmp(interface, wl_shm_interface.name)) {
        shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
    } else if (!strcmp(interface, wl_seat_interface.name) && !seat) {
        seat = wl_registry_bind(registry, name, &wl_seat_interface, 5);
    } else if (!strcmp(interface, xdg_wm_base_interface.name)) {
        wm_base = wl_registry_bind(registry, name, &xdg_wm_base_interface, 1);
        xdg_wm_base_add_listener(wm_base, &app_wm_listener, NULL);
    } else if (!strcmp(interface, ext_foreign_toplevel_list_v1_interface.name)) {
        ftl = wl_registry_bind(registry, name, &ext_foreign_toplevel_list_v1_interface, 1);
        ext_foreign_toplevel_list_v1_add_listener(ftl, &ftl_listener, NULL);
    } else if (!strcmp(interface, aqueous_pinboard_manager_v1_interface.name)) {
        pb_manager = wl_registry_bind(registry, name, &aqueous_pinboard_manager_v1_interface, 1);
        aqueous_pinboard_manager_v1_add_listener(pb_manager, &pb_listener, NULL);
    } else if (!strcmp(interface, aqueous_window_info_manager_v1_interface.name)) {
        assert(version >= 11); /* pinned state bit is since version 11 */
        info_manager = wl_registry_bind(registry, name, &aqueous_window_info_manager_v1_interface, 11);
    } else if (!strcmp(interface, ext_workspace_manager_v1_interface.name)) {
        ws_manager = wl_registry_bind(registry, name, &ext_workspace_manager_v1_interface, 1);
        ext_workspace_manager_v1_add_listener(ws_manager, &ws_listener, NULL);
    } else if (!strcmp(interface, wl_output_interface.name) && noutputs < 16) {
        outputs[noutputs++] = wl_registry_bind(registry, name, &wl_output_interface, 1);
    } else if (!strcmp(interface, ext_session_lock_manager_v1_interface.name) && !external) {
        lock_manager = wl_registry_bind(registry, name, &ext_session_lock_manager_v1_interface, 1);
    } else if (!strcmp(interface, aqueous_window_manager_v1_interface.name) && external) {
        wm_manager = wl_registry_bind(registry, name, &aqueous_window_manager_v1_interface,
                                      version < 10 ? version : 10);
        aqueous_window_manager_v1_add_listener(wm_manager, &wm_listener, NULL);
    }
}
static void registry_removed(void *data, struct wl_registry *registry, uint32_t name) {
    (void)data; (void)registry; (void)name;
}
static const struct wl_registry_listener registry_listener = {
    .global = registry_global, .global_remove = registry_removed,
};

/* ---- pinboard request helpers ---- */
static void pin(struct foreign *f) { aqueous_pinboard_manager_v1_pin(pb_manager, f->handle); }
static void unpin(void) { aqueous_pinboard_manager_v1_unpin(pb_manager); }
static void set_shown(uint32_t shown) { aqueous_pinboard_seat_v1_set_shown(pb_seat, shown); }
static void toggle(void) { aqueous_pinboard_seat_v1_toggle(pb_seat); }
static void get_seat(void) {
    pb_seat = aqueous_pinboard_manager_v1_get_pinboard_seat(pb_manager, seat);
    aqueous_pinboard_seat_v1_add_listener(pb_seat, &pb_seat_listener, NULL);
}

/* ---- isolated second connection: initial pinned + per-client seat object ---- */
struct mini {
    struct wl_display *d;
    struct aqueous_pinboard_manager_v1 *mgr;
    struct wl_seat *seat;
    struct ext_foreign_toplevel_list_v1 *ftl;
    struct aqueous_pinboard_seat_v1 *pbseat;
    unsigned pinned, hidden, shown;
    bool got_initial_pinned;
};
static void mini_pb_pinned(void *data, struct aqueous_pinboard_manager_v1 *m,
                           struct ext_foreign_toplevel_handle_v1 *w) {
    struct mini *c = data; (void)m; (void)w;
    c->pinned++; c->got_initial_pinned = true;
}
static void mini_pb_unpinned(void *data, struct aqueous_pinboard_manager_v1 *m,
                             struct ext_foreign_toplevel_handle_v1 *w, uint32_t r) {
    (void)data; (void)m; (void)w; (void)r;
}
static void mini_pb_rejected(void *data, struct aqueous_pinboard_manager_v1 *m,
                             struct ext_foreign_toplevel_handle_v1 *w, uint32_t r) {
    (void)data; (void)m; (void)w; (void)r;
}
static const struct aqueous_pinboard_manager_v1_listener mini_pb_listener = {
    .pinned = mini_pb_pinned, .unpinned = mini_pb_unpinned, .pin_rejected = mini_pb_rejected,
};
static void mini_seat_hidden(void *data, struct aqueous_pinboard_seat_v1 *s, uint32_t r) {
    struct mini *c = data; (void)s; (void)r; c->hidden++;
}
static void mini_seat_shown(void *data, struct aqueous_pinboard_seat_v1 *s) {
    struct mini *c = data; (void)s; c->shown++;
}
static const struct aqueous_pinboard_seat_v1_listener mini_seat_listener = {
    .shown = mini_seat_shown, .hidden = mini_seat_hidden,
};
static void mini_ftl_toplevel(void *data, struct ext_foreign_toplevel_list_v1 *l,
                              struct ext_foreign_toplevel_handle_v1 *h) {
    (void)data; (void)l;
    /* No per-handle listener needed; the object just has to exist so the manager
     * can reference it in the initial pinned event. */
    assert(wl_proxy_add_dispatcher((struct wl_proxy *)h, noop_dispatch, NULL, NULL) == 0);
}
static void mini_ftl_finished(void *data, struct ext_foreign_toplevel_list_v1 *l) { (void)data; (void)l; }
static const struct ext_foreign_toplevel_list_v1_listener mini_ftl_listener = {
    .toplevel = mini_ftl_toplevel, .finished = mini_ftl_finished,
};
static void mini_registry(void *data, struct wl_registry *registry, uint32_t name,
                          const char *interface, uint32_t version) {
    struct mini *c = data; (void)version;
    if (!strcmp(interface, aqueous_pinboard_manager_v1_interface.name)) {
        c->mgr = wl_registry_bind(registry, name, &aqueous_pinboard_manager_v1_interface, 1);
        aqueous_pinboard_manager_v1_add_listener(c->mgr, &mini_pb_listener, c);
    } else if (!strcmp(interface, wl_seat_interface.name) && !c->seat) {
        c->seat = wl_registry_bind(registry, name, &wl_seat_interface, 5);
    } else if (!strcmp(interface, ext_foreign_toplevel_list_v1_interface.name)) {
        c->ftl = wl_registry_bind(registry, name, &ext_foreign_toplevel_list_v1_interface, 1);
        ext_foreign_toplevel_list_v1_add_listener(c->ftl, &mini_ftl_listener, c);
    }
}
static const struct wl_registry_listener mini_registry_listener = {
    .global = mini_registry, .global_remove = registry_removed,
};
static struct mini *mini_connect(void) {
    struct mini *c = calloc(1, sizeof(*c));
    assert(c);
    c->d = wl_display_connect(NULL);
    assert(c->d);
    struct wl_registry *r = wl_display_get_registry(c->d);
    wl_registry_add_listener(r, &mini_registry_listener, c);
    assert(wl_display_roundtrip(c->d) >= 0);
    assert(c->mgr && c->seat);
    wl_registry_destroy(r);
    return c;
}
static void mini_disconnect(struct mini *c) {
    wl_display_disconnect(c->d);
    free(c);
}

/* Expect a protocol error on an isolated connection; the main connection lives. */
static void expect_error(struct mini *c, uint32_t expected_code) {
    /* Flush the offending request, then roundtrip until the display errors. */
    wl_display_flush(c->d);
    double deadline = monotonic_seconds() + 5.0;
    while (wl_display_get_error(c->d) == 0) {
        if (wl_display_roundtrip(c->d) < 0) break;
        if (monotonic_seconds() >= deadline) { fprintf(stderr, "no protocol error arrived\n"); abort(); }
    }
    int err = wl_display_get_error(c->d);
    assert(err == EPROTO);
    uint32_t code;
    const struct wl_interface *iface;
    uint32_t id;
    /* wl_display_get_protocol_error returns the offending object's interface/code. */
    code = wl_display_get_protocol_error(c->d, &iface, &id);
    assert(code == expected_code);
}

/* ---- lock-hide coverage (internal policy) ---- */
static void test_lock(void) {
    struct foreign *fa = find_foreign("pinboard.a");
    struct foreign *fb = find_foreign("pinboard.b");
    assert(fa && fb);

    /* Pin A and show the overlay. */
    unsigned pb0 = pinned_count;
    pin(fa); WAIT(pinned_count > pb0); assert(last_pinned == fa->handle);
    unsigned sb0 = shown_count;
    set_shown(1); WAIT(shown_count > sb0); assert(pb_shown);

    /* Lock the session: a lock surface on every output, ack configure + buffer. */
    unsigned hb0 = hidden_count;
    session_locked_flag = false;
    session_lock = ext_session_lock_manager_v1_lock(lock_manager);
    ext_session_lock_v1_add_listener(session_lock, &lock_listener, NULL);
    assert(noutputs > 0);
    for (unsigned i = 0; i < noutputs; i++) {
        struct wl_surface *surf = wl_compositor_create_surface(compositor);
        struct ext_session_lock_surface_v1 *ls =
            ext_session_lock_v1_get_lock_surface(session_lock, surf, outputs[i]);
        ext_session_lock_surface_v1_add_listener(ls, &lock_surface_listener, surf);
        assert(n_lock_surfaces < 16);
        lock_surfaces[n_lock_surfaces] = ls;
        lock_wl_surfaces[n_lock_surfaces] = surf;
        n_lock_surfaces++;
    }
    WAIT(session_locked_flag);
    WAIT(hidden_count > hb0);
    assert(!pb_shown && last_hidden_reason == AQUEOUS_PINBOARD_SEAT_V1_HIDE_REASON_SESSION_LOCKED);
    puts("PASS lock hides overlay with hidden(session_locked)");

    /* A pin request while locked is rejected with reason locked. */
    unsigned rb0 = rejected_count;
    pin(fb);
    WAIT(rejected_count > rb0);
    assert(last_rejected == fb->handle &&
           last_reject_reason == AQUEOUS_PINBOARD_MANAGER_V1_PIN_REJECT_REASON_LOCKED);
    puts("PASS pin while locked rejects locked");

    /* Unlock; visibility must NOT be restored (no shown event). */
    unsigned shown_before_unlock = shown_count;
    ext_session_lock_v1_unlock_and_destroy(session_lock);
    session_lock = NULL;
    roundtrips();
    for (unsigned i = 0; i < n_lock_surfaces; i++) {
        ext_session_lock_surface_v1_destroy(lock_surfaces[i]);
        wl_surface_destroy(lock_wl_surfaces[i]);
    }
    n_lock_surfaces = 0;
    roundtrips();
    assert(shown_count == shown_before_unlock && !pb_shown);
    puts("PASS unlock does not restore visibility (no shown event)");

    /* The pin slot survived lock+unlock: window-info still pinned, unpin works. */
    assert(query_info_state(fa->handle) & 4096);
    unsigned ub0 = unpinned_count;
    unpin();
    WAIT(unpinned_count > ub0);
    assert(last_unpinned == fa->handle &&
           last_unpin_reason == AQUEOUS_PINBOARD_MANAGER_V1_UNPIN_REASON_REQUESTED);
    puts("PASS pin slot survives lock/unlock; unpin(requested) after unlock");
}

/* ---- INTERNAL policy full coverage ---- */
static void test_internal(void) {
    /* Initial seat state with nothing pinned: exactly one hidden(request). */
    get_seat();
    WAIT(hidden_count >= 1);
    assert(!pb_shown && last_hidden_reason == AQUEOUS_PINBOARD_SEAT_V1_HIDE_REASON_REQUEST);
    puts("PASS initial get_pinboard_seat hidden(request) with nothing pinned");

    /* Map two real windows; focus_new_windows=true leaves B focused. */
    create_window(&appA, "pinboard.a");
    WAIT(find_foreign("pinboard.a") && appA.draws > 0);
    create_window(&appB, "pinboard.b");
    WAIT(find_foreign("pinboard.b") && appB.draws > 0);
    WAIT(appB.activated);
    struct foreign *fa = find_foreign("pinboard.a");
    struct foreign *fb = find_foreign("pinboard.b");
    puts("PASS two xdg-toplevel windows mapped with foreign handles");

    /* Pin A: pinned event, seat stays hidden. */
    unsigned pinned_before = pinned_count, shown_before = shown_count;
    pin(fa);
    WAIT(pinned_count > pinned_before);
    assert(last_pinned == fa->handle);
    assert(shown_count == shown_before && !pb_shown);
    puts("PASS pin(A) emits pinned, overlay stays hidden");

    /* window-info v11 pinned bit set while pinned. */
    assert(query_info_state(fa->handle) & 4096);
    puts("PASS window-info v11 reports pinned bit 4096 while pinned");

    /* Second client sees initial pinned and gets its own per-client seat object. */
    struct mini *second = mini_connect();
    assert(second->ftl);
    assert(wl_display_roundtrip(second->d) >= 0); /* receive foreign handles */
    /* manager already bound in mini_connect; initial pinned arrives on bind. */
    double deadline = monotonic_seconds() + 5.0;
    while (!second->got_initial_pinned) {
        assert(wl_display_roundtrip(second->d) >= 0);
        if (monotonic_seconds() >= deadline) { fprintf(stderr, "second client missed initial pinned\n"); abort(); }
    }
    second->pbseat = aqueous_pinboard_manager_v1_get_pinboard_seat(second->mgr, second->seat);
    aqueous_pinboard_seat_v1_add_listener(second->pbseat, &mini_seat_listener, second);
    deadline = monotonic_seconds() + 5.0;
    while (second->hidden == 0) {
        assert(wl_display_roundtrip(second->d) >= 0);
        if (monotonic_seconds() >= deadline) { fprintf(stderr, "second client seat no initial hidden\n"); abort(); }
    }
    assert(second->shown == 0);
    mini_disconnect(second);
    puts("PASS second client initial pinned + per-client seat object");

    /* show -> focus A; hide -> focus restored to B. */
    unsigned shown_before2 = shown_count;
    set_shown(1);
    WAIT(shown_count > shown_before2);
    assert(pb_shown);
    WAIT(appA.activated);
    assert(!appB.activated);
    puts("PASS set_shown(1) shows overlay and focuses pinned window A");
    unsigned hidden_before = hidden_count;
    set_shown(0);
    WAIT(hidden_count > hidden_before);
    assert(!pb_shown && last_hidden_reason == AQUEOUS_PINBOARD_SEAT_V1_HIDE_REASON_REQUEST);
    WAIT(appB.activated);
    assert(!appA.activated);
    puts("PASS set_shown(0) hides and restores focus to B");

    /* toggle round-trip. */
    unsigned s = shown_count, h = hidden_count;
    toggle(); WAIT(shown_count > s); assert(pb_shown);
    toggle(); WAIT(hidden_count > h); assert(!pb_shown);
    puts("PASS toggle shows then hides");

    /* Workspace switch while shown keeps the overlay. */
    WAIT(ws_done_flag);
    struct ws *home = active_workspace();
    assert(home);
    struct ws *other = NULL;
    for (unsigned i = 0; i < n_ws; i++)
        if (!workspaces[i].removed && &workspaces[i] != home) { other = &workspaces[i]; break; }
    assert(other);
    set_shown(1); WAIT(pb_shown);
    unsigned hidden_snapshot = hidden_count;
    activate_workspace(other);
    roundtrips();
    assert(pb_shown && hidden_count == hidden_snapshot); /* still shown across the switch */
    activate_workspace(home);
    set_shown(0); WAIT(!pb_shown);
    puts("PASS workspace switch while shown keeps overlay shown");

    /* Replace: pin B while A pinned+shown -> hidden, unpinned(A,replaced), pinned(B). */
    set_shown(1); WAIT(pb_shown);
    unsigned pb = pinned_count, ub = unpinned_count, hb = hidden_count;
    pin(fb);
    WAIT(pinned_count > pb && unpinned_count > ub && hidden_count > hb);
    assert(last_unpinned == fa->handle && last_unpin_reason == AQUEOUS_PINBOARD_MANAGER_V1_UNPIN_REASON_REPLACED);
    assert(last_pinned == fb->handle);
    assert(hidden_seq < unpinned_seq && unpinned_seq < pinned_seq);
    assert(!pb_shown);
    puts("PASS replace ordering hidden < unpinned(replaced) < pinned(new)");

    /* unpin -> unpinned(requested); pinned bit clears. */
    unsigned ub2 = unpinned_count;
    unpin();
    WAIT(unpinned_count > ub2);
    assert(last_unpinned == fb->handle && last_unpin_reason == AQUEOUS_PINBOARD_MANAGER_V1_UNPIN_REASON_REQUESTED);
    assert(!(query_info_state(fb->handle) & 4096));
    puts("PASS unpin(requested) clears pinned bit");

    /* Lock-hide coverage: session lock hides the overlay, rejects pins, preserves slot. */
    test_lock();

    /* Close ordering: pin A, show, close A -> unpinned(window_closed) before closed. */
    unsigned pcb = pinned_count;
    pin(fa); WAIT(pinned_count > pcb); assert(last_pinned == fa->handle);
    set_shown(1); WAIT(pb_shown);
    unsigned ub3 = unpinned_count, hb3 = hidden_count;
    fa->closed_seq = 0;
    destroy_window(&appA);
    WAIT(unpinned_count > ub3 && fa->closed);
    assert(last_unpin_reason == AQUEOUS_PINBOARD_MANAGER_V1_UNPIN_REASON_WINDOW_CLOSED);
    assert(unpinned_seq < fa->closed_seq); /* unpinned before foreign closed */
    WAIT(hidden_count > hb3);
    assert(!pb_shown);
    puts("PASS close emits unpinned(window_closed) before foreign closed; seat hidden");

    /* Duplicate get_pinboard_seat on one client -> object_already_created. */
    struct mini *dup = mini_connect();
    dup->pbseat = aqueous_pinboard_manager_v1_get_pinboard_seat(dup->mgr, dup->seat);
    aqueous_pinboard_seat_v1_add_listener(dup->pbseat, &mini_seat_listener, dup);
    assert(wl_display_roundtrip(dup->d) >= 0);
    aqueous_pinboard_manager_v1_get_pinboard_seat(dup->mgr, dup->seat); /* second -> error */
    expect_error(dup, AQUEOUS_PINBOARD_MANAGER_V1_ERROR_OBJECT_ALREADY_CREATED);
    mini_disconnect(dup);
    puts("PASS duplicate get_pinboard_seat raises object_already_created");

    /* set_shown(2) -> invalid_shown. */
    struct mini *bad = mini_connect();
    bad->pbseat = aqueous_pinboard_manager_v1_get_pinboard_seat(bad->mgr, bad->seat);
    aqueous_pinboard_seat_v1_add_listener(bad->pbseat, &mini_seat_listener, bad);
    assert(wl_display_roundtrip(bad->d) >= 0);
    aqueous_pinboard_seat_v1_set_shown(bad->pbseat, 2);
    expect_error(bad, AQUEOUS_PINBOARD_SEAT_V1_ERROR_INVALID_SHOWN);
    mini_disconnect(bad);
    puts("PASS set_shown(2) raises invalid_shown");

    /* toggle with nothing pinned: no effect, no events. */
    unsigned s2 = shown_count, h2 = hidden_count, p2 = pinned_count;
    toggle(); roundtrips();
    assert(shown_count == s2 && hidden_count == h2 && pinned_count == p2 && !pb_shown);
    puts("PASS toggle with nothing pinned is a no-op");

    destroy_window(&appB);
    roundtrips();
}

/* ---- EXTERNAL/COMPARE policy coverage ---- */
static void test_external(void) {
    assert(!wm_unavailable); /* this connection owns the external WM */
    get_seat();
    WAIT(hidden_count >= 1);
    assert(!pb_shown && last_hidden_reason == AQUEOUS_PINBOARD_SEAT_V1_HIDE_REASON_REQUEST);
    puts("PASS external: manager binds, initial get_pinboard_seat hidden(request)");

    /* manage_start pins the announced-but-unmapped window (see wm_manage) to
     * exercise pin_rejected(no_window); the window then maps normally. */
    pin_no_window_pending = true;
    create_window(&appA, "pinboard.ext");
    WAIT(find_foreign("pinboard.ext"));
    struct foreign *f = find_foreign("pinboard.ext");
    WAIT(rejected_count > 0);
    assert(last_rejected == f->handle && last_reject_reason == AQUEOUS_PINBOARD_MANAGER_V1_PIN_REJECT_REASON_NO_WINDOW);
    assert(pinned_count == 0);
    puts("PASS external: pin of unmapped window rejects no_window");

    /* The window maps via the normal configure/buffer path; pin once mapped. */
    unsigned pb = pinned_count;
    double deadline = monotonic_seconds() + 5.0;
    while (pinned_count == pb) {
        pin(f);
        roundtrips();
        if (pinned_count > pb) break;
        if (monotonic_seconds() >= deadline) { fprintf(stderr, "external window never mapped\n"); abort(); }
        struct timespec delay = {.tv_nsec = 1000000};
        nanosleep(&delay, NULL);
    }
    assert(last_pinned == f->handle);
    unsigned sb = shown_count;
    set_shown(1);
    WAIT(shown_count > sb);
    assert(pb_shown);
    unsigned ub = unpinned_count;
    unpin();
    WAIT(unpinned_count > ub);
    assert(last_unpin_reason == AQUEOUS_PINBOARD_MANAGER_V1_UNPIN_REASON_REQUESTED);
    puts("PASS external: pin/show/unpin a real mapped window");

    destroy_window(&appA);
    roundtrips();
}

int main(int argc, char **argv) {
    assert(argc == 2);
    setvbuf(stdout, NULL, _IOLBF, 0);
    external = !strcmp(argv[1], "external") || !strcmp(argv[1], "compare");

    display = wl_display_connect(NULL);
    assert(display);
    struct wl_registry *registry = wl_display_get_registry(display);
    wl_registry_add_listener(registry, &registry_listener, NULL);
    assert(wl_display_roundtrip(display) >= 0);
    assert(compositor && shm && seat && wm_base && ftl && pb_manager && info_manager && ws_manager);
    if (external) assert(wm_manager);
    wl_registry_destroy(registry);
    roundtrips();

    if (external) test_external();
    else test_internal();

    aqueous_pinboard_seat_v1_destroy(pb_seat);
    aqueous_pinboard_manager_v1_destroy(pb_manager);
    wl_display_disconnect(display);
    puts(external ? "PASS pinboard external/compare regression" : "PASS pinboard internal regression");
    return 0;
}