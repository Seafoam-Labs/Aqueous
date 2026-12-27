// SPDX-License-Identifier: GPL-3.0-only
// Minimal ext-session-lock client for the private accessibility acceptance test.
#define _GNU_SOURCE
#include <assert.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>
#include "session-lock-client-protocol.h"

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_output *outputs[8];
static size_t output_count;
static struct ext_session_lock_manager_v1 *lock_manager;
static struct ext_session_lock_v1 *lock;

static void lock_surface_configure(void *data, struct ext_session_lock_surface_v1 *surface,
                                   uint32_t serial, uint32_t width, uint32_t height) {
    struct wl_surface *wl_surface = data;
    ext_session_lock_surface_v1_ack_configure(surface, serial);
    if (width == 0 || height == 0) return;
    int stride = (int)width * 4;
    int size = stride * (int)height;
    int fd = memfd_create("a11y-lock-surface", MFD_CLOEXEC);
    assert(fd >= 0 && ftruncate(fd, size) == 0);
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
    struct wl_buffer *buffer = wl_shm_pool_create_buffer(
        pool, 0, (int32_t)width, (int32_t)height, stride, WL_SHM_FORMAT_XRGB8888);
    wl_surface_attach(wl_surface, buffer, 0, 0);
    wl_surface_damage(wl_surface, 0, 0, (int32_t)width, (int32_t)height);
    wl_surface_commit(wl_surface);
    wl_shm_pool_destroy(pool);
    close(fd);
    puts("LOCK_SURFACE");
    fflush(stdout);
}

static const struct ext_session_lock_surface_v1_listener lock_surface_listener = {
    .configure = lock_surface_configure,
};

static void lock_locked(void *data, struct ext_session_lock_v1 *value) {
    (void)data;
    (void)value;
    puts("LOCKED");
    fflush(stdout);
}

static void lock_finished(void *data, struct ext_session_lock_v1 *value) {
    (void)data;
    (void)value;
    puts("FINISHED");
    fflush(stdout);
}

static const struct ext_session_lock_v1_listener lock_listener = {
    .locked = lock_locked,
    .finished = lock_finished,
};

static void registry_global(void *data, struct wl_registry *registry, uint32_t name,
                            const char *interface, uint32_t version) {
    (void)data;
    (void)version;
    if (strcmp(interface, "wl_compositor") == 0) {
        compositor = wl_registry_bind(registry, name, &wl_compositor_interface, 4);
    } else if (strcmp(interface, "wl_shm") == 0) {
        shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
    } else if (strcmp(interface, "wl_output") == 0 && output_count < 8) {
        outputs[output_count++] = wl_registry_bind(registry, name, &wl_output_interface, 1);
    } else if (strcmp(interface, "ext_session_lock_manager_v1") == 0) {
        lock_manager = wl_registry_bind(
            registry, name, &ext_session_lock_manager_v1_interface, 1);
    }
}

static void registry_remove(void *data, struct wl_registry *registry, uint32_t name) {
    (void)data;
    (void)registry;
    (void)name;
}

static const struct wl_registry_listener registry_listener = {
    .global = registry_global,
    .global_remove = registry_remove,
};

int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    display = wl_display_connect(NULL);
    if (!display) return 1;
    struct wl_registry *registry = wl_display_get_registry(display);
    wl_registry_add_listener(registry, &registry_listener, NULL);
    assert(wl_display_roundtrip(display) >= 0);
    assert(compositor && shm && lock_manager && output_count > 0);
    puts("READY");
    char line[64];
    while (fgets(line, sizeof(line), stdin)) {
        if (strncmp(line, "lock", 4) == 0) {
            assert(lock == NULL);
            lock = ext_session_lock_manager_v1_lock(lock_manager);
            ext_session_lock_v1_add_listener(lock, &lock_listener, NULL);
            for (size_t i = 0; i < output_count; i++) {
                struct wl_surface *surface = wl_compositor_create_surface(compositor);
                struct ext_session_lock_surface_v1 *lock_surface =
                    ext_session_lock_v1_get_lock_surface(lock, surface, outputs[i]);
                ext_session_lock_surface_v1_add_listener(
                    lock_surface, &lock_surface_listener, surface);
            }
        } else if (strncmp(line, "unlock", 6) == 0) {
            if (lock) {
                ext_session_lock_v1_unlock_and_destroy(lock);
                lock = NULL;
            }
        } else if (strncmp(line, "quit", 4) == 0) {
            break;
        }
        assert(wl_display_roundtrip(display) >= 0);
        puts("OK");
    }
    wl_display_disconnect(display);
    return 0;
}
