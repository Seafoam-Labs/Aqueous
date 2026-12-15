// SPDX-License-Identifier: GPL-3.0-only
#include <assert.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <wayland-client.h>
#include <wlr/backend/headless.h>
#include <wlr/backend/multi.h>
#include <wlr/interfaces/wlr_buffer.h>
#include <wlr/interfaces/wlr_output.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_presentation_time.h>
#include <wlr/types/wlr_scene.h>
#include "backend/drm/drm.h"
#include "presentation-client.h"

/* Exercise real surface commits, version negotiation and feedback resources.
 * Supply the KMS page flip result so all refresh modes can run headlessly. */
static struct wl_display *server, *client;
static struct wl_event_loop *loop;
static struct wlr_output *output;
static struct wl_compositor *compositor;
enum { presentation_version = 3 };
static struct wp_presentation *versions[presentation_version];
static struct wl_surface *windows[2];
static struct wlr_buffer buffers[2];
static const struct wlr_buffer_impl buffer_impl = { .destroy = wlr_buffer_finish };

struct test_surface {
	struct wlr_surface *surface;
	struct wl_listener commit;
};
static struct test_surface surfaces[2];
static size_t surface_count;
static bool unlock_child;
static uint32_t child_seq;
static bool child_schedules = true;
static const uint32_t interval = 8333333;

struct result {
	uint32_t refresh, flags;
	bool received, discarded;
};

static void done(void *data, struct wl_callback *callback, uint32_t serial) {
	*(bool *)data = true;
	wl_callback_destroy(callback);
}

static void roundtrip(void) {
	static const struct wl_callback_listener listener = { .done = done };
	bool finished = false;
	struct wl_callback *sync = wl_display_sync(client);
	wl_callback_add_listener(sync, &listener, &finished);
	assert(wl_display_flush(client) >= 0);
	while (!finished) {
		assert(wl_event_loop_dispatch(loop, 0) >= 0);
		wl_display_flush_clients(server);
		assert(wl_display_dispatch(client) >= 0);
	}
}

static void global(void *data, struct wl_registry *registry, uint32_t id,
		const char *interface, uint32_t version) {
	if (strcmp(interface, "wl_compositor") == 0) {
		compositor = wl_registry_bind(registry, id, &wl_compositor_interface, 1);
	} else if (strcmp(interface, "wp_presentation") == 0) {
		assert(version == presentation_version);
		for (uint32_t i = 0; i < presentation_version; i++) {
			versions[i] = wl_registry_bind(registry, id, &wp_presentation_interface, i + 1);
		}
	}
}

static void global_remove(void *data, struct wl_registry *registry, uint32_t id) {}
static const struct wl_registry_listener registry_listener = { global, global_remove };

static void record_commit(struct wl_listener *listener, void *data) {
	struct test_surface *s = wl_container_of(listener, s, commit);
	if (s == &surfaces[0] && unlock_child) {
		unlock_child = false;
		wlr_surface_unlock_cached(surfaces[1].surface, child_seq);
	}
	if (s != &surfaces[1] || child_schedules) {
		wlr_output_schedule_frame(output);
	}
}

static void new_surface(struct wl_listener *listener, void *data) {
	assert(surface_count < 2);
	struct test_surface *s = &surfaces[surface_count++];
	s->surface = data;
	s->commit.notify = record_commit;
	wl_signal_add(&s->surface->events.commit, &s->commit);
}

static void sync_output(void *data, struct wp_presentation_feedback *feedback, struct wl_output *out) {}
static void presented(void *data, struct wp_presentation_feedback *feedback,
		uint32_t sec_hi, uint32_t sec_lo, uint32_t nsec, uint32_t refresh,
		uint32_t seq_hi, uint32_t seq_lo, uint32_t flags) {
	struct result *result = data;
	assert(!result->received && !result->discarded);
	*result = (struct result){ .refresh = refresh, .flags = flags, .received = true };
	wp_presentation_feedback_destroy(feedback);
}

static void discarded(void *data, struct wp_presentation_feedback *feedback) {
	struct result *result = data;
	assert(!result->received && !result->discarded);
	result->discarded = true;
	wp_presentation_feedback_destroy(feedback);
}

static void request(size_t window, unsigned version, struct result *result) {
	static const struct wp_presentation_feedback_listener listener = { sync_output, presented, discarded };
	*result = (struct result){0};
	struct wp_presentation_feedback *feedback = wp_presentation_feedback(versions[version - 1], windows[window]);
	wp_presentation_feedback_add_listener(feedback, &listener, result);
}

static void submit_buffer(struct wlr_buffer *buffer) {
	struct wlr_output_state state;
	wlr_output_state_init(&state);
	if (buffer) {
		wlr_output_state_set_buffer(&state, buffer);
	}
	assert(wlr_output_commit_state(output, &state));
	wlr_output_state_finish(&state);
}

static void submit(void) {
	submit_buffer(&buffers[0]);
}

static void reject(struct wlr_output_state *state, struct wlr_buffer *buffer) {
	wlr_output_state_init(state);
	wlr_output_state_set_buffer(state, buffer);
	/* Headless cannot toggle adaptive sync. */
	wlr_output_state_set_adaptive_sync_enabled(state,
		output->adaptive_sync_status != WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED);
	uint32_t seq = output->commit_seq;
	assert(!wlr_output_commit_state(output, state));
	assert(output->commit_seq == seq);
}

static void present(bool async, uint32_t refresh) {
	struct wlr_output_event_present present = {
		.output = output, .commit_seq = output->commit_seq, .presented = true,
		.when = { .tv_sec = 1 }, .refresh = refresh,
		.flags = drm_presentation_flags(async, output->adaptive_sync_status) | WLR_OUTPUT_PRESENT_ZERO_COPY,
	};
	wlr_output_send_present(output, &present);
	roundtrip();
}

static void flip(bool vrr, bool async, uint32_t refresh) {
	output->adaptive_sync_status = vrr ? WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED : WLR_OUTPUT_ADAPTIVE_SYNC_DISABLED;
	wlr_presentation_surface_scanned_out_on_output(surfaces[0].surface, output);
	wlr_presentation_surface_textured_on_output(surfaces[1].surface, output);
	submit();
	present(async, refresh);
}

static void check(const struct result *r, uint32_t refresh, uint32_t flags) {
	assert(r->received && !r->discarded && r->refresh == refresh);
	assert(r->flags == (flags | WP_PRESENTATION_FEEDBACK_KIND_HW_CLOCK | WP_PRESENTATION_FEEDBACK_KIND_HW_COMPLETION));
}

static void scene_sample(struct wlr_scene_surface *surface, struct wlr_scene_output *out,
		const struct wlr_output_state *state, bool direct) {
	struct wlr_scene_output_sample_event event = {
		.output = out, .output_state = state, .direct_scanout = direct,
	};
	wl_signal_emit_mutable(&surface->buffer->events.output_sample, &event);
}

int main(void) {
	int sockets[2];
	assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sockets) == 0);
	server = wl_display_create();
	loop = wl_display_get_event_loop(server);
	struct wlr_compositor *wlr_compositor = wlr_compositor_create(server, 6, NULL);
	struct wl_listener surface_listener = { .notify = new_surface };
	wl_signal_add(&wlr_compositor->events.new_surface, &surface_listener);
	struct wlr_backend *backend = wlr_headless_backend_create(loop);
	struct wlr_backend *multi = wlr_multi_backend_create(loop);
	assert(multi && wlr_multi_backend_add(multi, backend));
	output = wlr_headless_add_output(backend, 640, 480);
	assert(output && wlr_presentation_create(server, backend, presentation_version));
	for (size_t i = 0; i < 2; i++) {
		wlr_buffer_init(&buffers[i], &buffer_impl, 640, 480);
	}
	output->enabled = true;
	assert(wl_client_create(server, sockets[0]));
	client = wl_display_connect_to_fd(sockets[1]);
	struct wl_registry *registry = wl_display_get_registry(client);
	wl_registry_add_listener(registry, &registry_listener, NULL);
	roundtrip();
	assert(compositor && versions[presentation_version - 1]);
	for (size_t i = 0; i < 2; i++) {
		windows[i] = wl_compositor_create_surface(compositor);
	}
	roundtrip();
	assert(surface_count == 2);

	const uint32_t sync = WP_PRESENTATION_FEEDBACK_KIND_VSYNC, direct = WP_PRESENTATION_FEEDBACK_KIND_ZERO_COPY;
	const uint32_t variable = WP_PRESENTATION_FEEDBACK_KIND_VARIABLE_RATE, fixed = WP_PRESENTATION_FEEDBACK_KIND_FIXED_RATE;
	struct result r[4];
	for (unsigned reverse = 0; reverse < 2; reverse++) {
		for (unsigned i = 0; i < 3; i++) {
			unsigned v = reverse ? 3 - i : i + 1;
			request(0, v, &r[v - 1]);
		}
		request(1, 3, &r[3]);
		wl_surface_commit(windows[0]);
		wl_surface_commit(windows[1]);
		roundtrip();
		flip(true, false, interval);
		check(&r[0], 0, sync | direct);
		check(&r[1], interval, sync | direct);
		check(&r[2], interval, sync | direct | variable);
		check(&r[3], interval, sync);
	}

	/* A deferred background request must not take the game's refresh. */
	for (unsigned driver = 0; driver < 2; driver++) {
		request(0, 3, &r[0]);
		request(1, 3, &r[1]);
		wl_surface_commit(windows[1 - driver]);
		wl_surface_commit(windows[driver]);
		roundtrip();
		wlr_presentation_output_set_repaint_driver(output, surfaces[driver].surface);
		flip(true, false, interval);
		check(&r[0], interval, sync | direct | (driver == 0 ? variable : 0));
		check(&r[1], interval, sync | (driver == 1 ? variable : 0));
	}

	/* An idle timeout has no driver. Neither does a stale selection after
	 * the client replaces the selected commit before sampling. */
	for (unsigned replace = 0; replace < 2; replace++) {
		request(0, 3, r);
		wl_surface_commit(windows[0]);
		roundtrip();
		wlr_presentation_output_set_repaint_driver(output, replace ? surfaces[0].surface : NULL);
		if (replace) {
			request(0, 3, &r[1]);
			wl_surface_commit(windows[0]);
			roundtrip();
			assert(r[0].discarded);
		}
		flip(true, false, interval);
		check(&r[replace], interval, sync | direct);
	}

	/* A compositor repaint already pending cannot be claimed by either surface. */
	wlr_output_schedule_frame(output);
	request(0, 3, r);
	wl_surface_commit(windows[0]);
	roundtrip();
	flip(true, false, interval);
	check(r, interval, sync | direct);

	for (unsigned vrr = 0; vrr < 2; vrr++) {
		for (unsigned async = 0; async < 2; async++) {
			request(1, 3, r);
			wl_surface_commit(windows[1]);
			roundtrip();
			flip(vrr, async, interval);
			check(r, interval, async ? 0 : sync | (vrr ? variable : fixed));
		}
		request(1, 3, r);
		wl_surface_commit(windows[1]);
		roundtrip();
		flip(vrr, false, 0);
		check(r, 0, sync);
	}

	/* A cached commit becomes the driver when it is applied. Restore the
	 * parent's attribution after applying a nested commit that schedules nothing. */
	for (unsigned nested = 0; nested < 2; nested++) {
		child_seq = wlr_surface_lock_pending(surfaces[1].surface);
		request(1, 3, &r[1]);
		wl_surface_commit(windows[1]);
		roundtrip();
		assert(!output->needs_frame);
		if (nested) {
			child_schedules = false;
			unlock_child = true;
			request(0, 3, r);
			wl_surface_commit(windows[0]);
			roundtrip();
		} else {
			wlr_surface_unlock_cached(surfaces[1].surface, child_seq);
		}
		flip(true, false, interval);
		check(&r[1], interval, nested ? sync : sync | variable);
		if (nested) {
			check(r, interval, sync | direct | variable);
		}
	}

	/* A replacement commit must not inherit the superseded commit's timing. */
	request(0, 3, r);
	wl_surface_commit(windows[0]);
	request(0, 3, &r[1]);
	wl_surface_commit(windows[0]);
	roundtrip();
	flip(true, false, interval);
	assert(r[0].discarded);
	check(&r[1], interval, sync | direct);

	/* A different surface replaces a rejected scanout. Exercise both a new
	 * buffer and a still-locked buffer reused for the replacement. */
	struct wlr_output_state rejected;
	for (unsigned version = 1; version <= presentation_version; version++) {
		for (unsigned reuse = 0; reuse < 2; reuse++) {
			if (reuse) {
				wlr_buffer_lock(&buffers[0]);
			}
			request(0, version, r);
			wl_surface_commit(windows[0]);
			roundtrip();
			wlr_presentation_surface_scanned_out_on_output(surfaces[0].surface, output);
			reject(&rejected, &buffers[0]);
			wlr_output_state_finish(&rejected);
			wl_surface_commit(windows[0]);
			request(1, version, &r[1]);
			wl_surface_commit(windows[1]);
			roundtrip();
			wlr_presentation_surface_scanned_out_on_output(surfaces[1].surface, output);
			submit_buffer(reuse ? &buffers[0] : &buffers[1]);
			roundtrip();
			assert(r[0].discarded && !r[0].received);
			assert(r[1].received && !r[1].discarded);
			if (reuse) {
				wlr_buffer_unlock(&buffers[0]);
			}
		}
	}

	/* The caller can rebuild the same state and buffer after rejection.
	 * Even a replacement with no feedback request supersedes the sample. */
	request(0, presentation_version, r);
	wl_surface_commit(windows[0]);
	roundtrip();
	wlr_presentation_surface_scanned_out_on_output(surfaces[0].surface, output);
	reject(&rejected, &buffers[0]);
	wl_surface_commit(windows[0]);
	roundtrip();
	wlr_presentation_surface_scanned_out_on_output(surfaces[1].surface, output);
	wlr_output_state_set_adaptive_sync_enabled(&rejected,
		output->adaptive_sync_status == WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED);
	assert(wlr_output_commit_state(output, &rejected));
	wlr_output_state_finish(&rejected);
	roundtrip();
	assert(r->discarded && !r->received);

	/* Retrying a prepared buffer does not require rendering it again. A
	 * successful settings commit in between must leave its feedback pending. */
	request(0, presentation_version, r);
	wl_surface_commit(windows[0]);
	roundtrip();
	wlr_presentation_surface_scanned_out_on_output(surfaces[0].surface, output);
	reject(&rejected, &buffers[0]);
	submit_buffer(NULL);
	roundtrip();
	assert(!r->received && !r->discarded);
	wlr_output_state_set_adaptive_sync_enabled(&rejected,
		output->adaptive_sync_status == WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED);
	assert(wlr_output_commit_state(output, &rejected));
	wlr_output_state_finish(&rejected);
	roundtrip();
	assert(r->received && !r->discarded);

	/* Rebuilding a rejected scanout as composition must clear zero_copy. */
	request(0, presentation_version, r);
	wl_surface_commit(windows[0]);
	roundtrip();
	wlr_presentation_surface_scanned_out_on_output(surfaces[0].surface, output);
	reject(&rejected, &buffers[1]);
	wlr_output_state_finish(&rejected);
	wlr_presentation_surface_textured_on_output(surfaces[0].surface, output);
	submit();
	present(false, interval);
	check(r, interval, sync | variable);

	/* Overlay promotion is confirmed after KMS submission. An output repaint
	 * scheduled in the meantime belongs to the following frame. */
	struct wlr_scene *scene = wlr_scene_create();
	struct wlr_scene_output *scene_output = wlr_scene_output_create(scene, output);
	struct wlr_scene_surface *scene_surface = wlr_scene_surface_create(&scene->tree, surfaces[0].surface);
	assert(scene_output && scene_surface);
	submit();
	roundtrip();
	wlr_surface_send_enter(surfaces[0].surface, output);
	/* Two prepared frames share the buffer. Submitting a copy through the
	 * multi-backend must present only the surface update in that frame. */
	struct wlr_output_state prepared[2];
	for (size_t i = 0; i < 2; i++) {
		request(0, presentation_version, &r[i]);
		wl_surface_commit(windows[0]);
		roundtrip();
		wlr_output_state_init(&prepared[i]);
		wlr_output_state_set_buffer(&prepared[i], &buffers[0]);
		scene_sample(scene_surface, scene_output, &prepared[i], false);
	}
	struct wlr_backend_output_state batch = { .output = output };
	wlr_output_state_init(&batch.base);
	assert(wlr_output_state_copy(&batch.base, &prepared[1]));
	wlr_output_state_finish(&prepared[1]);
	assert(wlr_backend_test(multi, &batch, 1));
	roundtrip();
	assert(!r[0].received && !r[0].discarded && !r[1].received && !r[1].discarded);
	assert(wlr_backend_commit(multi, &batch, 1));
	wlr_output_state_finish(&batch.base);
	roundtrip();
	assert(!r[0].received && !r[0].discarded && r[1].received);
	wlr_output_state_finish(&prepared[0]);
	roundtrip();
	assert(r[0].discarded);

	/* Sampling the same surface into two candidate frames is legal. The
	 * chosen frame determines whether the client gets zero_copy. */
	request(0, presentation_version, r);
	wl_surface_commit(windows[0]);
	roundtrip();
	for (size_t i = 0; i < 2; i++) {
		wlr_output_state_init(&prepared[i]);
		wlr_output_state_set_buffer(&prepared[i], &buffers[i]);
		scene_sample(scene_surface, scene_output, &prepared[i], i == 0);
	}
	assert(wlr_output_commit_state(output, &prepared[0]));
	wlr_output_state_finish(&prepared[0]);
	wlr_output_state_finish(&prepared[1]);
	present(false, interval);
	check(r, interval, sync | direct | variable);

	request(0, presentation_version, r);
	wl_surface_commit(windows[0]);
	roundtrip();
	struct wlr_scene_output_layer_candidate overlay = {
		.promoted = true,
		.buffer = scene_surface->buffer,
		.scene_output = scene_output,
	};
	wlr_scene_output_layer_candidate_finish(&overlay, false);
	submit();
	wlr_output_schedule_frame(output);
	wlr_scene_output_layer_candidate_finish(&overlay, true);
	present(false, interval);
	check(r, interval, sync | direct | variable);
	/* A confirmed overlay in a batch receives the subbackend's real flip. */
	request(0, presentation_version, r);
	wl_surface_commit(windows[0]);
	roundtrip();
	wlr_output_state_init(&batch.base);
	wlr_output_state_set_buffer(&batch.base, &buffers[0]);
	assert(wlr_backend_commit(multi, &batch, 1));
	wlr_output_state_finish(&batch.base);
	wlr_scene_output_layer_candidate_finish(&overlay, true);
	roundtrip();
	assert(r->received && !r->discarded);

	/* A sub-backend that reports its flip only after the outer commit returns
	 * (DRM) must still match the submitted sequence: a multi commit applies
	 * and reports each output exactly once. */
	output->adaptive_sync_status = WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED;
	request(0, presentation_version, r);
	wl_surface_commit(windows[0]);
	roundtrip();
	wlr_presentation_surface_textured_on_output(surfaces[0].surface, output);
	uint32_t reported = output->commit_seq + 1;
	struct wlr_backend_output_state late = { .output = output };
	wlr_output_state_init(&late.base);
	wlr_output_state_set_buffer(&late.base, &buffers[0]);
	assert(wlr_backend_commit(multi, &late, 1));
	assert(output->commit_seq == reported);
	/* Drop the headless deferred present and emit a DRM-like late present. */
	if (output->idle_frame) {
		wl_event_source_remove(output->idle_frame);
		output->idle_frame = NULL;
	}
	struct wlr_output_event_present late_present = {
		.output = output, .commit_seq = output->commit_seq, .presented = true,
		.when = { .tv_sec = 1 }, .refresh = interval,
		.flags = drm_presentation_flags(false, output->adaptive_sync_status),
	};
	wlr_output_send_present(output, &late_present);
	roundtrip();
	check(r, interval, sync | variable);
	wlr_output_state_finish(&late.base);
	wlr_scene_node_destroy(&scene->tree.node);

	/* Replacing or destroying an already sampled surface must leave its
	 * feedback alive until the output presents that content. */
	submit();
	roundtrip();
	for (size_t i = 0; i < 2; i++) {
		request(i, presentation_version, &r[i]);
		wl_surface_commit(windows[i]);
	}
	roundtrip();
	for (size_t i = 0; i < 2; i++) {
		wlr_presentation_surface_textured_on_output(surfaces[i].surface, output);
	}
	wl_surface_commit(windows[0]);
	wl_list_remove(&surfaces[1].commit.link);
	wl_surface_destroy(windows[1]);
	roundtrip();
	submit();
	present(false, interval);
	check(&r[0], interval, sync | variable);
	check(&r[1], interval, sync);

	/* Destroying the surface after rejection discards its feedback as soon
	 * as the compositor drops that prepared frame. */
	request(0, presentation_version, r);
	wl_surface_commit(windows[0]);
	roundtrip();
	wlr_presentation_surface_scanned_out_on_output(surfaces[0].surface, output);
	reject(&rejected, &buffers[0]);
	wl_list_remove(&surfaces[0].commit.link);
	wl_surface_destroy(windows[0]);
	roundtrip();
	assert(!r->received && !r->discarded);
	wlr_output_state_finish(&rejected);
	submit_buffer(&buffers[1]);
	roundtrip();
	assert(r->discarded && !r->received);
	for (size_t i = 0; i < presentation_version; i++) {
		wp_presentation_destroy(versions[i]);
	}
	wl_compositor_destroy(compositor);
	wl_registry_destroy(registry);
	roundtrip();
	wl_display_disconnect(client);
	wl_display_destroy_clients(server);
	wl_list_remove(&surface_listener.link);
	wlr_backend_destroy(multi);
	wl_display_destroy(server);
	for (size_t i = 0; i < 2; i++) {
		wlr_buffer_drop(&buffers[i]);
	}
	return 0;
}
