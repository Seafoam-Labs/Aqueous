/* Exercises the production wlr_allocator_autocreate() device preference. */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum {
	WLR_BUFFER_CAP_DMABUF = 1u << 0,
	WLR_BUFFER_CAP_SHM = 1u << 1,
	WLR_BUFFER_CAP_DATA_PTR = 1u << 2,
};

#define WLR_HAS_GBM_ALLOCATOR 1
#define WLR_HAS_UDMABUF_ALLOCATOR 1
#define WLR_DEBUG 0
#define WLR_ERROR 1
#define wlr_log(level, ...) ((void)(level))

struct wlr_backend {
	uint32_t buffer_caps;
};

struct wlr_renderer {
	uint32_t render_buffer_caps;
};

struct wlr_allocator {
	int kind;
};

static int backend_fd = -1;
static int renderer_fd = -1;
static int reopen_calls;
static int reopen_fd;
static bool reopen_allow_render;
static int gbm_create_calls;
static int gbm_create_fd;
static int shm_create_calls;
static int dumb_create_calls;
static int udmabuf_create_calls;
static bool fail_gbm;
static bool fail_shm;
static bool drm_master;

static struct wlr_allocator gbm_alloc = { .kind = 1 };
static struct wlr_allocator shm_alloc = { .kind = 2 };
static struct wlr_allocator dumb_alloc = { .kind = 3 };
static struct wlr_allocator udmabuf_alloc = { .kind = 4 };

static int wlr_backend_get_drm_fd(struct wlr_backend *backend) {
	(void)backend;
	return backend_fd;
}

static int wlr_renderer_get_drm_fd(struct wlr_renderer *renderer) {
	(void)renderer;
	return renderer_fd;
}

static int reopen_drm_node(int drm_fd, bool allow_render_node) {
	reopen_calls++;
	reopen_fd = drm_fd;
	reopen_allow_render = allow_render_node;
	return drm_fd * 10 + (allow_render_node ? 1 : 2);
}

static int close(int fd) {
	(void)fd;
	return 0;
}

static bool drmIsMaster(int fd) {
	(void)fd;
	return drm_master;
}

static struct wlr_allocator *wlr_gbm_allocator_create(int fd) {
	gbm_create_calls++;
	gbm_create_fd = fd;
	return fail_gbm ? NULL : &gbm_alloc;
}

static struct wlr_allocator *wlr_shm_allocator_create(void) {
	shm_create_calls++;
	return fail_shm ? NULL : &shm_alloc;
}

static struct wlr_allocator *wlr_drm_dumb_allocator_create(int fd) {
	(void)fd;
	dumb_create_calls++;
	return &dumb_alloc;
}

static struct wlr_allocator *wlr_udmabuf_allocator_create(void) {
	udmabuf_create_calls++;
	return &udmabuf_alloc;
}

#include "allocator-autocreate.h"

static void reset(void) {
	backend_fd = -1;
	renderer_fd = -1;
	reopen_calls = 0;
	reopen_fd = -1;
	reopen_allow_render = false;
	gbm_create_calls = 0;
	gbm_create_fd = -1;
	shm_create_calls = 0;
	dumb_create_calls = 0;
	udmabuf_create_calls = 0;
	fail_gbm = false;
	fail_shm = false;
	drm_master = false;
}

int main(void) {
	const uint32_t all_caps = WLR_BUFFER_CAP_DMABUF | WLR_BUFFER_CAP_SHM | WLR_BUFFER_CAP_DATA_PTR;
	struct wlr_backend backend = { .buffer_caps = all_caps };
	struct wlr_renderer renderer = { .render_buffer_caps = all_caps };
	struct wlr_allocator *alloc;

	/* A multi-GPU backend's first DRM device differs from the renderer. */
	reset();
	backend_fd = 100;
	renderer_fd = 201;
	alloc = wlr_allocator_autocreate(&backend, &renderer);
	assert(alloc == &gbm_alloc);
	assert(reopen_calls == 1 && reopen_fd == 201 && reopen_allow_render);
	assert(gbm_create_calls == 1 && gbm_create_fd == 201 * 10 + 1);

	/* Software/nested renderers without a DRM device keep the backend device. */
	reset();
	backend_fd = 100;
	renderer_fd = -1;
	alloc = wlr_allocator_autocreate(&backend, &renderer);
	assert(alloc == &gbm_alloc && reopen_fd == 100);

	/* A renderer device is used even when the backend has no DRM fd. */
	reset();
	backend_fd = -1;
	renderer_fd = 201;
	alloc = wlr_allocator_autocreate(&backend, &renderer);
	assert(alloc == &gbm_alloc && reopen_fd == 201);

	/* A non-DMABUF renderer must not open the renderer device for GBM. */
	reset();
	backend_fd = 100;
	renderer_fd = 201;
	renderer.render_buffer_caps = WLR_BUFFER_CAP_SHM | WLR_BUFFER_CAP_DATA_PTR;
	alloc = wlr_allocator_autocreate(&backend, &renderer);
	assert(alloc == &shm_alloc && reopen_calls == 0 && gbm_create_calls == 0);
	renderer.render_buffer_caps = all_caps;

	/* GBM allocation failure falls through to SHM without losing correctness. */
	reset();
	backend_fd = 100;
	renderer_fd = 201;
	fail_gbm = true;
	alloc = wlr_allocator_autocreate(&backend, &renderer);
	assert(alloc == &shm_alloc && reopen_fd == 201 && gbm_create_calls == 1);

	/* No buffer capabilities yields no allocator. */
	reset();
	backend.buffer_caps = 0;
	renderer.render_buffer_caps = 0;
	alloc = wlr_allocator_autocreate(&backend, &renderer);
	assert(alloc == NULL && reopen_calls == 0 && gbm_create_calls == 0);
	backend.buffer_caps = all_caps;
	renderer.render_buffer_caps = all_caps;

	/* The dumb fallback still uses whichever DRM device was selected. */
	reset();
	backend_fd = 100;
	renderer_fd = 201;
	fail_gbm = true;
	fail_shm = true;
	drm_master = true;
	alloc = wlr_allocator_autocreate(&backend, &renderer);
	assert(alloc == &dumb_alloc && reopen_calls == 2 && reopen_fd == 201);
	assert(!reopen_allow_render && dumb_create_calls == 1);

	/* Without any DRM fd, udmabuf remains available. */
	reset();
	backend_fd = -1;
	renderer_fd = -1;
	fail_shm = true;
	backend.buffer_caps = WLR_BUFFER_CAP_DMABUF | WLR_BUFFER_CAP_SHM;
	renderer.render_buffer_caps = WLR_BUFFER_CAP_DMABUF | WLR_BUFFER_CAP_SHM;
	alloc = wlr_allocator_autocreate(&backend, &renderer);
	assert(alloc == &udmabuf_alloc && udmabuf_create_calls == 1);
	assert(reopen_calls == 0 && gbm_create_calls == 0);

	puts("allocator device selection cases passed");
	return 0;
}
