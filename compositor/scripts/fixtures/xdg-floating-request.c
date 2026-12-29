// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>

#include "wlr-virtual-pointer-unstable-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"

#define BTN_LEFT 0x110u
#define POINTER_WIDTH 1280u
#define POINTER_HEIGHT 720u

enum operation {
    OP_NONE,
    OP_MOVE,
    OP_RESIZE_TOP_LEFT,
};

struct app {
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct wl_seat *seat;
    struct xdg_wm_base *wm_base;
    struct zwlr_virtual_pointer_manager_v1 *virtual_pointer_manager;
    struct zwlr_virtual_pointer_v1 *virtual_pointer;
    struct wl_pointer *pointer;
    struct wl_surface *surface;
    struct xdg_surface *xdg_surface;
    struct xdg_toplevel *toplevel;
    struct wl_shm_pool *pool;
    struct wl_buffer *buffers[32];
    size_t buffer_count;
    const char *sync_dir;
    const char *app_id;
    enum operation operation;
    bool configured;
    bool failed;
    int32_t pending_width;
    int32_t pending_height;
    int32_t last_width;
    int32_t last_height;
    uint32_t time_msec;
    unsigned int button_press_count;
};

static void fail(struct app *app, const char *message) {
    fprintf(stderr, "FAIL: %s\n", message);
    app->failed = true;
}

static bool sync_path(char *path, size_t size, const struct app *app, const char *name) {
    const int written = snprintf(path, size, "%s/%s", app->sync_dir, name);
    return written >= 0 && (size_t)written < size;
}

static bool publish_marker(const struct app *app, const char *name) {
    char path[PATH_MAX];
    if (!sync_path(path, sizeof(path), app, name)) return false;
    FILE *file = fopen(path, "w");
    if (file == NULL) return false;
    return fclose(file) == 0;
}

static bool wait_for_marker(struct app *app, const char *name) {
    char path[PATH_MAX];
    if (!sync_path(path, sizeof(path), app, name)) return false;
    const struct timespec delay = { .tv_sec = 0, .tv_nsec = 10000000 };
    for (unsigned int attempt = 0; attempt < 1000; attempt++) {
        if (access(path, F_OK) == 0) return true;
        if (errno != ENOENT) return false;
        (void)wl_display_flush(app->display);
        struct pollfd pfd = {
            .fd = wl_display_get_fd(app->display),
            .events = POLLIN,
        };
        const int ready = poll(&pfd, 1, 10);
        if (ready < 0 && errno != EINTR) return false;
        if (ready > 0 && (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) return false;
        if (ready > 0 && (pfd.revents & POLLIN) != 0 &&
            wl_display_dispatch(app->display) < 0) {
            return false;
        }
        if (ready == 0) (void)nanosleep(&delay, NULL);
    }
    return false;
}

static bool read_pointer_command(
    const struct app *app,
    const char *name,
    uint32_t *start_x,
    uint32_t *start_y,
    uint32_t *end_x,
    uint32_t *end_y,
    uint32_t *x_extent,
    uint32_t *y_extent) {
    char path[PATH_MAX];
    if (!sync_path(path, sizeof(path), app, name)) return false;
    FILE *file = fopen(path, "r");
    if (file == NULL) return false;
    const int scanned = fscanf(
        file,
        "%u %u %u %u %u %u",
        start_x,
        start_y,
        end_x,
        end_y,
        x_extent,
        y_extent);
    const bool closed = fclose(file) == 0;
    if (scanned == 4) {
        *x_extent = POINTER_WIDTH;
        *y_extent = POINTER_HEIGHT;
    }
    return (scanned == 4 || scanned == 6) && *x_extent > 0 && *y_extent > 0 && closed;
}

static int create_shm_file(size_t size) {
    const char *runtime = getenv("XDG_RUNTIME_DIR");
    if (runtime == NULL) return -1;
    char path[PATH_MAX];
    const int written = snprintf(path, sizeof(path), "%s/aqueous-floating-XXXXXX", runtime);
    if (written < 0 || (size_t)written >= sizeof(path)) return -1;
    const int fd = mkstemp(path);
    if (fd < 0) return -1;
    (void)unlink(path);
    if (ftruncate(fd, (off_t)size) < 0) {
        (void)close(fd);
        return -1;
    }
    return fd;
}

static bool attach_buffer(struct app *app, int32_t width, int32_t height) {
    if (width <= 0 || height <= 0 || width > 4096 || height > 4096 ||
        app->buffer_count >= sizeof(app->buffers) / sizeof(app->buffers[0])) {
        return false;
    }
    const int32_t stride = width * 4;
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(
        app->pool, 0, width, height, stride, WL_SHM_FORMAT_ARGB8888);
    if (buffer == NULL) return false;
    app->buffers[app->buffer_count++] = buffer;
    xdg_surface_set_window_geometry(app->xdg_surface, 0, 0, width, height);
    wl_surface_attach(app->surface, buffer, 0, 0);
    wl_surface_damage(app->surface, 0, 0, width, height);
    wl_surface_commit(app->surface);
    app->last_width = width;
    app->last_height = height;
    return true;
}

static void wm_base_ping(void *data, struct xdg_wm_base *wm_base, uint32_t serial) {
    (void)data;
    xdg_wm_base_pong(wm_base, serial);
}

static const struct xdg_wm_base_listener wm_base_listener = {
    .ping = wm_base_ping,
};

static void pointer_enter(
    void *data,
    struct wl_pointer *pointer,
    uint32_t serial,
    struct wl_surface *surface,
    wl_fixed_t surface_x,
    wl_fixed_t surface_y) {
    (void)pointer;
    (void)serial;
    (void)surface;
    (void)surface_x;
    (void)surface_y;
    if (!publish_marker(data, "pointer-inside")) fail(data, "unable to publish pointer enter");
}

static void pointer_leave(
    void *data,
    struct wl_pointer *pointer,
    uint32_t serial,
    struct wl_surface *surface) {
    (void)pointer;
    (void)serial;
    (void)surface;
    char path[PATH_MAX];
    if (!sync_path(path, sizeof(path), data, "pointer-inside") || unlink(path) != 0) {
        fail(data, "unable to publish pointer leave");
    }
}

static void pointer_motion(
    void *data,
    struct wl_pointer *pointer,
    uint32_t time,
    wl_fixed_t surface_x,
    wl_fixed_t surface_y) {
    (void)data;
    (void)pointer;
    (void)time;
    (void)surface_x;
    (void)surface_y;
}

static void pointer_button(
    void *data,
    struct wl_pointer *pointer,
    uint32_t serial,
    uint32_t time,
    uint32_t button,
    uint32_t state) {
    (void)pointer;
    (void)time;
    struct app *app = data;
    if (button != BTN_LEFT || state != WL_POINTER_BUTTON_STATE_PRESSED) return;
    char marker[32];
    const int written = snprintf(
        marker,
        sizeof(marker),
        "button-%u",
        ++app->button_press_count);
    if (written < 0 || (size_t)written >= sizeof(marker) ||
        !publish_marker(app, marker)) {
        fail(app, "unable to publish pointer-button marker");
        return;
    }
    switch (app->operation) {
        case OP_MOVE:
            xdg_toplevel_move(app->toplevel, app->seat, serial);
            break;
        case OP_RESIZE_TOP_LEFT:
            xdg_toplevel_resize(
                app->toplevel,
                app->seat,
                serial,
                XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
            break;
        case OP_NONE:
            break;
    }
}

static void pointer_axis(
    void *data,
    struct wl_pointer *pointer,
    uint32_t time,
    uint32_t axis,
    wl_fixed_t value) {
    (void)data;
    (void)pointer;
    (void)time;
    (void)axis;
    (void)value;
}

static const struct wl_pointer_listener pointer_listener = {
    .enter = pointer_enter,
    .leave = pointer_leave,
    .motion = pointer_motion,
    .button = pointer_button,
    .axis = pointer_axis,
};

static void registry_global(
    void *data,
    struct wl_registry *registry,
    uint32_t name,
    const char *interface,
    uint32_t version) {
    struct app *app = data;
    if (strcmp(interface, wl_compositor_interface.name) == 0) {
        app->compositor = wl_registry_bind(
            registry, name, &wl_compositor_interface, version < 4 ? version : 4);
    } else if (strcmp(interface, wl_shm_interface.name) == 0) {
        app->shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
    } else if (strcmp(interface, wl_seat_interface.name) == 0) {
        app->seat = wl_registry_bind(registry, name, &wl_seat_interface, 1);
    } else if (strcmp(interface, xdg_wm_base_interface.name) == 0) {
        app->wm_base = wl_registry_bind(registry, name, &xdg_wm_base_interface, version < 2 ? version : 2);
        xdg_wm_base_add_listener(app->wm_base, &wm_base_listener, NULL);
    } else if (strcmp(interface, zwlr_virtual_pointer_manager_v1_interface.name) == 0) {
        app->virtual_pointer_manager = wl_registry_bind(
            registry, name, &zwlr_virtual_pointer_manager_v1_interface, 2);
    }
}

static void registry_global_remove(void *data, struct wl_registry *registry, uint32_t name) {
    (void)data;
    (void)registry;
    (void)name;
}

static const struct wl_registry_listener registry_listener = {
    .global = registry_global,
    .global_remove = registry_global_remove,
};

static void toplevel_configure(
    void *data,
    struct xdg_toplevel *toplevel,
    int32_t width,
    int32_t height,
    struct wl_array *states) {
    (void)toplevel;
    struct app *app = data;
    app->pending_width = width;
    app->pending_height = height;
    unsigned int tiled_edges = 0;
    uint32_t *state;
    wl_array_for_each(state, states) {
        switch (*state) {
            case XDG_TOPLEVEL_STATE_TILED_LEFT: tiled_edges |= 1; break;
            case XDG_TOPLEVEL_STATE_TILED_RIGHT: tiled_edges |= 2; break;
            case XDG_TOPLEVEL_STATE_TILED_TOP: tiled_edges |= 4; break;
            case XDG_TOPLEVEL_STATE_TILED_BOTTOM: tiled_edges |= 8; break;
            default: break;
        }
    }
    char path[PATH_MAX], temporary[PATH_MAX];
    if (!sync_path(path, sizeof(path), app, "tiled-edges") ||
        !sync_path(temporary, sizeof(temporary), app, "tiled-edges.tmp")) {
        fail(app, "unable to format tiled edges path");
        return;
    }
    FILE *file = fopen(temporary, "w");
    if (file == NULL) {
        fail(app, "unable to open tiled edges file");
        return;
    }
    const bool written = fprintf(file, "%u\n", tiled_edges) > 0;
    const bool closed = fclose(file) == 0;
    if (!written || !closed || rename(temporary, path) != 0) fail(app, "unable to publish tiled edges");
}

static void toplevel_close(void *data, struct xdg_toplevel *toplevel) {
    (void)toplevel;
    fail(data, "compositor closed the fixture toplevel");
}

static const struct xdg_toplevel_listener toplevel_listener = {
    .configure = toplevel_configure,
    .close = toplevel_close,
};

static void surface_configure(void *data, struct xdg_surface *xdg_surface, uint32_t serial) {
    struct app *app = data;
    xdg_surface_ack_configure(xdg_surface, serial);
    int32_t width = app->pending_width;
    int32_t height = app->pending_height;
    if (width <= 0) width = app->last_width > 0 ? app->last_width : 320;
    if (height <= 0) height = app->last_height > 0 ? app->last_height : 200;
    // Focus-only configures can reuse the committed buffer. Longer focus
    // regressions must not exhaust the fixture's buffer array.
    if (app->configured && width == app->last_width && height == app->last_height) {
        wl_surface_commit(app->surface);
        return;
    }
    if (!attach_buffer(app, width, height)) {
        fail(app, "unable to attach configured buffer");
        return;
    }
    app->configured = true;
}

static const struct xdg_surface_listener xdg_surface_listener = {
    .configure = surface_configure,
};

static bool roundtrip(struct app *app) {
    return wl_display_roundtrip(app->display) >= 0 && !app->failed;
}

static bool run_pointer_operation(
    struct app *app,
    const char *command,
    enum operation operation,
    bool hold_before_release) {
    uint32_t start_x;
    uint32_t start_y;
    uint32_t end_x;
    uint32_t end_y;
    uint32_t x_extent = POINTER_WIDTH;
    uint32_t y_extent = POINTER_HEIGHT;
    if (!wait_for_marker(app, command) ||
        !read_pointer_command(
            app,
            command,
            &start_x,
            &start_y,
            &end_x,
            &end_y,
            &x_extent,
            &y_extent)) {
        return false;
    }

    app->operation = operation;
    zwlr_virtual_pointer_v1_motion_absolute(
        app->virtual_pointer,
        ++app->time_msec,
        start_x,
        start_y,
        x_extent,
        y_extent);
    zwlr_virtual_pointer_v1_frame(app->virtual_pointer);
    if (!roundtrip(app)) return false;

    zwlr_virtual_pointer_v1_button(
        app->virtual_pointer,
        ++app->time_msec,
        BTN_LEFT,
        WL_POINTER_BUTTON_STATE_PRESSED);
    zwlr_virtual_pointer_v1_frame(app->virtual_pointer);
    if (!roundtrip(app) || !roundtrip(app)) return false;

    zwlr_virtual_pointer_v1_motion_absolute(
        app->virtual_pointer,
        ++app->time_msec,
        end_x,
        end_y,
        x_extent,
        y_extent);
    zwlr_virtual_pointer_v1_frame(app->virtual_pointer);
    if (!roundtrip(app)) return false;
    if (hold_before_release &&
        (!publish_marker(app, "dragging") || !wait_for_marker(app, "release"))) {
        return false;
    }

    zwlr_virtual_pointer_v1_button(
        app->virtual_pointer,
        ++app->time_msec,
        BTN_LEFT,
        WL_POINTER_BUTTON_STATE_RELEASED);
    zwlr_virtual_pointer_v1_frame(app->virtual_pointer);
    app->operation = OP_NONE;
    return roundtrip(app);
}

static bool request_state(struct app *app, const char *command) {
    if (!wait_for_marker(app, command)) return false;
    if (strcmp(command, "maximize") == 0) {
        xdg_toplevel_set_maximized(app->toplevel);
    } else if (strcmp(command, "unmaximize") == 0) {
        xdg_toplevel_unset_maximized(app->toplevel);
    } else if (strcmp(command, "minimize") == 0) {
        xdg_toplevel_set_minimized(app->toplevel);
    } else if (strcmp(command, "fullscreen") == 0) {
        xdg_toplevel_set_fullscreen(app->toplevel, NULL);
    } else if (strcmp(command, "early-fullscreen") == 0) {
        // Resize without waiting for the configure.
        xdg_toplevel_set_fullscreen(app->toplevel, NULL);
        if (!attach_buffer(app, 1280, 720)) return false;
    } else if (strcmp(command, "unfullscreen") == 0 || strcmp(command, "leave-fullscreen") == 0) {
        xdg_toplevel_unset_fullscreen(app->toplevel);
    } else {
        return false;
    }
    wl_surface_commit(app->surface);
    return roundtrip(app) && roundtrip(app);
}

static bool run_click_sequence(struct app *app) {
    for (unsigned int index = 1; index <= 4; index++) {
        char command[32];
        char done[32];
        const int command_written = snprintf(
            command,
            sizeof(command),
            "click-%u",
            index);
        const int done_written = snprintf(
            done,
            sizeof(done),
            "click-%u-done",
            index);
        if (command_written < 0 || (size_t)command_written >= sizeof(command) ||
            done_written < 0 || (size_t)done_written >= sizeof(done) ||
            !run_pointer_operation(app, command, OP_NONE, false) ||
            !publish_marker(app, done)) {
            return false;
        }
    }
    return wait_for_marker(app, "finish");
}

int main(int argc, char **argv) {
    const char *mode = argc == 4 ? argv[3] : "sequence";
    if (argc < 3 || argc > 4 ||
        (strcmp(mode, "sequence") != 0 &&
         strcmp(mode, "idle") != 0 &&
         strcmp(mode, "clicks") != 0 &&
         strcmp(mode, "move-only") != 0 &&
         strcmp(mode, "move-resize") != 0 &&
         strcmp(mode, "move-hold") != 0 &&
         strcmp(mode, "maximize") != 0 &&
         strcmp(mode, "maximize-move") != 0 &&
         strcmp(mode, "minimize") != 0 &&
         strcmp(mode, "self-resize") != 0)) {
        fprintf(stderr, "usage: %s SYNC_DIR APP_ID [idle|clicks|move-only|move-resize|move-hold|maximize|maximize-move|minimize|self-resize]\n", argv[0]);
        return 2;
    }
    struct app app = {
        .sync_dir = argv[1],
        .app_id = argv[2],
    };
    app.display = wl_display_connect(NULL);
    if (app.display == NULL) {
        fprintf(stderr, "FAIL: unable to connect to Wayland display\n");
        return 1;
    }

    struct wl_registry *registry = wl_display_get_registry(app.display);
    wl_registry_add_listener(registry, &registry_listener, &app);
    if (!roundtrip(&app) || app.compositor == NULL || app.shm == NULL ||
        app.seat == NULL || app.wm_base == NULL || app.virtual_pointer_manager == NULL) {
        fail(&app, "required Wayland globals are unavailable");
        goto cleanup;
    }

    app.virtual_pointer = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(
        app.virtual_pointer_manager, app.seat);
    if (!roundtrip(&app)) {
        fail(&app, "virtual pointer was not admitted");
        goto cleanup;
    }
    app.pointer = wl_seat_get_pointer(app.seat);
    wl_pointer_add_listener(app.pointer, &pointer_listener, &app);
    app.surface = wl_compositor_create_surface(app.compositor);
    app.xdg_surface = xdg_wm_base_get_xdg_surface(app.wm_base, app.surface);
    xdg_surface_add_listener(app.xdg_surface, &xdg_surface_listener, &app);
    app.toplevel = xdg_surface_get_toplevel(app.xdg_surface);
    xdg_toplevel_add_listener(app.toplevel, &toplevel_listener, &app);
    xdg_toplevel_set_app_id(app.toplevel, app.app_id);
    xdg_toplevel_set_title(app.toplevel, app.app_id);

    const size_t pool_size = 4096u * 4096u * 4u;
    const int fd = create_shm_file(pool_size);
    if (fd < 0) {
        fail(&app, "unable to create shared-memory file");
        goto cleanup;
    }
    app.pool = wl_shm_create_pool(app.shm, fd, (int32_t)pool_size);
    (void)close(fd);
    wl_surface_commit(app.surface);
    while (!app.configured && !app.failed) {
        if (wl_display_dispatch(app.display) < 0) {
            fail(&app, "display disconnected before initial configure");
        }
    }
    if (app.failed || !publish_marker(&app, "ready")) goto cleanup;

    if (strcmp(mode, "idle") == 0) {
        if (!wait_for_marker(&app, "finish")) fail(&app, "idle command failed");
    } else if (strcmp(mode, "clicks") == 0) {
        if (!run_click_sequence(&app)) fail(&app, "click sequence failed");
    } else if (strcmp(mode, "maximize") == 0) {
        if (!request_state(&app, "maximize") ||
            !publish_marker(&app, "maximize-done") ||
            !request_state(&app, "unmaximize") ||
            !publish_marker(&app, "unmaximize-done") ||
            !wait_for_marker(&app, "finish")) {
            fail(&app, "maximize command failed");
        }
    } else if (strcmp(mode, "maximize-move") == 0) {
        if (!request_state(&app, "maximize") ||
            !publish_marker(&app, "maximize-done") ||
            !run_pointer_operation(&app, "move", OP_MOVE, false) ||
            !publish_marker(&app, "move-done") ||
            !wait_for_marker(&app, "finish")) {
            fail(&app, "maximize/move command failed");
        }
    } else if (strcmp(mode, "minimize") == 0) {
        if (!request_state(&app, "minimize") ||
            !publish_marker(&app, "minimize-done") ||
            !wait_for_marker(&app, "finish")) {
            fail(&app, "minimize command failed");
        }
    } else if (strcmp(mode, "self-resize") == 0) {
        if (!wait_for_marker(&app, "self-resize") ||
            !attach_buffer(&app, 480, 300) ||
            !roundtrip(&app) ||
            !publish_marker(&app, "self-resize-done") ||
            !request_state(&app, "fullscreen") ||
            !publish_marker(&app, "fullscreen-done") ||
            !request_state(&app, "unfullscreen") ||
            !publish_marker(&app, "unfullscreen-done") ||
            !request_state(&app, "early-fullscreen") ||
            !publish_marker(&app, "early-fullscreen-done") ||
            !request_state(&app, "leave-fullscreen") ||
            !publish_marker(&app, "leave-fullscreen-done") ||
            !wait_for_marker(&app, "locked-resize") ||
            !attach_buffer(&app, 400, 260) ||
            !roundtrip(&app) ||
            !publish_marker(&app, "locked-resize-done") ||
            !wait_for_marker(&app, "finish")) {
            fail(&app, "self-resize command failed");
        }
    } else if (strcmp(mode, "move-only") == 0 || strcmp(mode, "move-resize") == 0 ||
               strcmp(mode, "move-hold") == 0) {
        if (!run_pointer_operation(
                &app,
                "move",
                OP_MOVE,
                strcmp(mode, "move-hold") == 0) ||
            !publish_marker(&app, "move-done") ||
            (strcmp(mode, "move-resize") == 0 &&
             (!run_pointer_operation(&app, "resize", OP_RESIZE_TOP_LEFT, false) ||
              !publish_marker(&app, "resize-done"))) ||
            !wait_for_marker(&app, "finish")) {
            fail(&app, "move/resize command failed");
        }
    } else {
        if (!run_pointer_operation(&app, "move", OP_MOVE, false) ||
            !publish_marker(&app, "move-done") ||
            !run_pointer_operation(&app, "resize", OP_RESIZE_TOP_LEFT, false) ||
            !publish_marker(&app, "resize-done") ||
            !request_state(&app, "maximize") ||
            !publish_marker(&app, "maximize-done") ||
            !request_state(&app, "unmaximize") ||
            !publish_marker(&app, "unmaximize-done") ||
            !request_state(&app, "minimize") ||
            !publish_marker(&app, "minimize-done") ||
            !wait_for_marker(&app, "finish")) {
            fail(&app, "operation command failed");
        }
    }

cleanup:
    for (size_t i = 0; i < app.buffer_count; i++) wl_buffer_destroy(app.buffers[i]);
    if (app.pool != NULL) wl_shm_pool_destroy(app.pool);
    if (app.toplevel != NULL) xdg_toplevel_destroy(app.toplevel);
    if (app.xdg_surface != NULL) xdg_surface_destroy(app.xdg_surface);
    if (app.surface != NULL) wl_surface_destroy(app.surface);
    if (app.pointer != NULL) wl_pointer_destroy(app.pointer);
    if (app.virtual_pointer != NULL) zwlr_virtual_pointer_v1_destroy(app.virtual_pointer);
    if (app.virtual_pointer_manager != NULL) {
        zwlr_virtual_pointer_manager_v1_destroy(app.virtual_pointer_manager);
    }
    if (app.seat != NULL) wl_seat_destroy(app.seat);
    if (app.wm_base != NULL) xdg_wm_base_destroy(app.wm_base);
    if (app.shm != NULL) wl_shm_destroy(app.shm);
    if (app.compositor != NULL) wl_compositor_destroy(app.compositor);
    if (registry != NULL) wl_registry_destroy(registry);
    wl_display_disconnect(app.display);
    if (app.failed) return 1;
    printf("PASS: %s client request sequence\n", app.app_id);
    return 0;
}
