// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only
// Creates a virtual pointer suggested to a named output, sends one absolute
// motion event, and exits. Used by test-virtual-outputs.py.
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wayland-client.h>

#include "wlr-virtual-pointer-unstable-v1-client-protocol.h"

struct state {
	struct wl_seat *seat;
	struct zwlr_virtual_pointer_manager_v1 *manager;
	const char *wanted;
	struct wl_output *suggested;
	struct wl_output *outputs[64];
	size_t output_count;
};

static void output_geometry(void *data, struct wl_output *output,
		int32_t x, int32_t y, int32_t physical_width,
		int32_t physical_height, int32_t subpixel, const char *make,
		const char *model, int32_t transform) {
	(void)data; (void)output; (void)x; (void)y;
	(void)physical_width; (void)physical_height; (void)subpixel;
	(void)make; (void)model; (void)transform;
}

static void output_mode(void *data, struct wl_output *output, uint32_t flags,
		int32_t width, int32_t height, int32_t refresh) {
	(void)data; (void)output; (void)flags; (void)width; (void)height;
	(void)refresh;
}

static void output_done(void *data, struct wl_output *output) {
	(void)data; (void)output;
}

static void output_scale(void *data, struct wl_output *output, int32_t factor) {
	(void)data; (void)output; (void)factor;
}

static void output_name(void *data, struct wl_output *output,
		const char *name) {
	struct state *state = data;
	if (state->suggested == NULL && strcmp(name, state->wanted) == 0)
		state->suggested = output;
}

static void output_description(void *data, struct wl_output *output,
		const char *description) {
	(void)data; (void)output; (void)description;
}

static const struct wl_output_listener output_listener = {
	.geometry = output_geometry,
	.mode = output_mode,
	.done = output_done,
	.scale = output_scale,
	.name = output_name,
	.description = output_description,
};

static void registry_global(void *data, struct wl_registry *registry,
		uint32_t name, const char *interface, uint32_t version) {
	struct state *state = data;
	if (strcmp(interface, wl_seat_interface.name) == 0 &&
			state->seat == NULL) {
		state->seat = wl_registry_bind(registry, name,
			&wl_seat_interface, 1);
	} else if (strcmp(interface,
			zwlr_virtual_pointer_manager_v1_interface.name) == 0 &&
			state->manager == NULL) {
		state->manager = wl_registry_bind(registry, name,
			&zwlr_virtual_pointer_manager_v1_interface,
			version < 2 ? version : 2);
	} else if (strcmp(interface, wl_output_interface.name) == 0) {
		if (state->output_count ==
				sizeof(state->outputs) / sizeof(state->outputs[0]))
			return;
		struct wl_output *output = wl_registry_bind(registry, name,
			&wl_output_interface, version < 4 ? version : 4);
		state->outputs[state->output_count++] = output;
		wl_output_add_listener(output, &output_listener, state);
	}
}

static void registry_remove(void *data, struct wl_registry *registry,
		uint32_t name) {
	(void)data; (void)registry; (void)name;
}

static const struct wl_registry_listener registry_listener = {
	.global = registry_global,
	.global_remove = registry_remove,
};

static uint32_t parse(const char *text) {
	char *end = NULL;
	errno = 0;
	unsigned long value = strtoul(text, &end, 10);
	if (errno != 0 || end == text || *end != '\0' || value > UINT32_MAX) {
		fprintf(stderr, "invalid argument: %s\n", text);
		exit(2);
	}
	return (uint32_t)value;
}

static uint32_t monotonic_milliseconds(void) {
	struct timespec now;
	if (clock_gettime(CLOCK_MONOTONIC, &now) < 0) {
		perror("clock_gettime");
		exit(1);
	}
	return (uint32_t)((uint64_t)now.tv_sec * 1000 +
		(uint64_t)now.tv_nsec / 1000000);
}

int main(int argc, char **argv) {
	if (argc != 6) {
		fprintf(stderr,
			"usage: %s OUTPUT X Y X_EXTENT Y_EXTENT\n", argv[0]);
		return 2;
	}
	struct state state = { .wanted = argv[1] };
	struct wl_display *display = wl_display_connect(NULL);
	if (display == NULL) return 1;
	struct wl_registry *registry = wl_display_get_registry(display);
	wl_registry_add_listener(registry, &registry_listener, &state);
	if (wl_display_roundtrip(display) < 0 || state.seat == NULL ||
			state.manager == NULL ||
			wl_proxy_get_version((struct wl_proxy *)state.manager) < 2) {
		fprintf(stderr, "virtual pointer v2 globals are unavailable\n");
		return 1;
	}
	for (unsigned i = 0; i < 8 && state.suggested == NULL; i++) {
		if (wl_display_roundtrip(display) < 0) return 1;
	}
	if (state.suggested == NULL) {
		fprintf(stderr, "output '%s' was not advertised\n", argv[1]);
		return 1;
	}
	struct zwlr_virtual_pointer_v1 *pointer =
		zwlr_virtual_pointer_manager_v1_create_virtual_pointer_with_output(
			state.manager, state.seat, state.suggested);
	if (pointer == NULL) return 1;
	zwlr_virtual_pointer_v1_motion_absolute(pointer,
		monotonic_milliseconds(), parse(argv[2]), parse(argv[3]),
		parse(argv[4]), parse(argv[5]));
	zwlr_virtual_pointer_v1_frame(pointer);
	if (wl_display_roundtrip(display) < 0) return 1;
	zwlr_virtual_pointer_v1_destroy(pointer);
	zwlr_virtual_pointer_manager_v1_destroy(state.manager);
	for (size_t i = 0; i < state.output_count; i++)
		wl_output_destroy(state.outputs[i]);
	wl_seat_destroy(state.seat);
	wl_registry_destroy(registry);
	wl_display_disconnect(display);
	return 0;
}
