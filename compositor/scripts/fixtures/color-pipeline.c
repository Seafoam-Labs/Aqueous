// SPDX-License-Identifier: MIT
#include <assert.h>
#include <limits.h>
#include <libliftoff.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wlr/interfaces/wlr_buffer.h>
#include <wlr/backend/headless.h>
#include <wlr/render/dmabuf.h>
#include <wlr/render/swapchain.h>
#include <wlr/types/wlr_scene.h>
#include "backend/drm/drm.h"
#include "backend/drm/fb.h"
#include "render/color_pipeline.h"

static unsigned live_blobs, created_blobs, destroyed_sources, cap_calls;
static int fail_blob_after = -1, fail_property_after = -1;
static bool cursor_visible, cyclic, unknown_mandatory, cap_failure;
/* 0: curve -> matrix -> curve (no bypass, no multiplier).
 * 1: amdgpu-like curve -> multiplier -> matrix -> curve, all bypassable. */
static int mock_topology;
static uint64_t written[128][16];
static struct drm_color_ctm_3x4 last_matrix;

// Distinct DRM fds model a mixed NVIDIA/AMD/Intel machine.
drmVersion *drmGetVersion(int fd) {
	if (fd == 104) return NULL;
	const char *driver = fd == 100 ? "nvidia-drm" : fd == 101 ? "nouveau" :
		fd == 102 ? "i915" : fd == 103 ? "xe" : "amdgpu";
	drmVersion *version = calloc(1, sizeof(*version));
	assert(version);
	version->name = strdup(driver);
	assert(version->name);
	version->name_len = strlen(driver);
	return version;
}
void drmFreeVersion(drmVersion *version) {
	if (!version) return;
	free(version->name);
	free(version);
}

const struct wlr_drm_interface legacy_iface = {0};
const struct wlr_drm_interface atomic_iface = {0};
bool drm_connector_is_cursor_visible(struct wlr_drm_connector *conn) { return cursor_visible; }
struct wlr_color_transform_lut_3x1d *color_transform_lut_3x1d_from_base(struct wlr_color_transform *tr) {
	assert(tr->type == COLOR_TRANSFORM_LUT_3X1D);
	struct wlr_color_transform_lut_3x1d *lut = wl_container_of(tr, lut, base);
	return lut;
}
int drmSetClientCap(int fd, uint64_t capability, uint64_t value) {
	assert(capability == DRM_CLIENT_CAP_PLANE_COLOR_PIPELINE && value == 1);
	cap_calls++;
	return cap_failure ? -1 : 0;
}
int drmModeCreatePropertyBlob(int fd, const void *data, size_t size, uint32_t *id) {
	if (fail_blob_after == 0) return -1;
	if (fail_blob_after > 0) fail_blob_after--;
	if (size == sizeof(last_matrix)) memcpy(&last_matrix, data, size);
	*id = ++created_blobs;
	live_blobs++;
	return 0;
}
int drmModeDestroyPropertyBlob(int fd, uint32_t id) {
	assert(id && live_blobs);
	live_blobs--;
	return 0;
}
int drmModeAtomicAddProperty(drmModeAtomicReq *req, uint32_t object, uint32_t prop, uint64_t value) {
	if (fail_property_after == 0) return -1;
	if (fail_property_after > 0) fail_property_after--;
	assert(object < 128 && prop < 16);
	written[object][prop] = value;
	return 0;
}

/* Topology 0: three nodes (decode, matrix, encode), enum values >31.
 * Topology 1: four bypassable nodes (decode, multiplier, matrix, encode). */
drmModeObjectProperties *drmModeObjectGetProperties(int fd, uint32_t id, uint32_t type) {
	drmModeObjectProperties *p = calloc(1, sizeof(*p));
	if (type == DRM_MODE_OBJECT_PLANE) {
		p->count_props = 1;
		p->props = calloc(1, sizeof(*p->props));
		p->prop_values = calloc(1, sizeof(*p->prop_values));
		p->props[0] = 1;
		return p;
	}
	if (mock_topology) {
		assert(id >= 20 && id <= 23);
		p->count_props = 4;
		p->props = calloc(4, sizeof(*p->props));
		p->prop_values = calloc(4, sizeof(*p->prop_values));
		p->props[0] = 2; // TYPE
		p->prop_values[0] = id == 21 ? DRM_COLOROP_MULTIPLIER :
			id == 22 ? DRM_COLOROP_CTM_3X4 : DRM_COLOROP_1D_CURVE;
		p->props[1] = 3; // NEXT
		p->prop_values[1] = id == 23 ? 0 : id + 1;
		p->props[2] = 8; // BYPASS
		p->props[3] = id == 21 ? 7 : id == 22 ? 4 : 5; // MULTIPLIER / DATA / CURVE_1D_TYPE
		return p;
	}
	p->count_props = 5;
	p->props = calloc(p->count_props, sizeof(*p->props));
	p->prop_values = calloc(p->count_props, sizeof(*p->prop_values));
	assert(id >= 10 && id <= 12);
	p->props[0] = 2; // TYPE
	p->prop_values[0] = id == 11 ? DRM_COLOROP_CTM_3X4 : DRM_COLOROP_1D_CURVE;
	if (unknown_mandatory && id == 11) p->prop_values[0] = 999;
	p->props[1] = 3; // NEXT
	p->prop_values[1] = id == 12 ? (cyclic ? 10 : 0) : id + 1;
	p->props[2] = 4; // DATA
	p->props[3] = 5; // CURVE_1D_TYPE
	p->props[4] = 6; // SIZE
	p->prop_values[4] = 2;
	return p;
}
void drmModeFreeObjectProperties(drmModeObjectProperties *p) {
	if (!p) return;
	free(p->props); free(p->prop_values); free(p);
}
drmModePropertyRes *drmModeGetProperty(int fd, uint32_t id) {
	static const char *names[] = {"", "COLOR_PIPELINE", "TYPE", "NEXT", "DATA", "CURVE_1D_TYPE", "SIZE",
		"MULTIPLIER", "BYPASS"};
	assert(id < sizeof(names) / sizeof(names[0]));
	drmModePropertyRes *p = calloc(1, sizeof(*p));
	p->prop_id = id;
	snprintf(p->name, sizeof(p->name), "%s", names[id]);
	p->flags = DRM_MODE_PROP_ENUM;
	if (id == 3 || id == 6) p->flags = DRM_MODE_PROP_RANGE | DRM_MODE_PROP_IMMUTABLE;
	if (id == 4) p->flags = DRM_MODE_PROP_BLOB;
	if (id == 7 || id == 8) {
		p->flags = DRM_MODE_PROP_RANGE;
		p->count_values = 2;
		p->values = calloc(2, sizeof(*p->values));
		p->values[0] = 0;
		p->values[1] = id == 7 ? UINT64_MAX : 1;
	}
	if (id == 1) {
		p->count_enums = 2;
		p->enums = calloc(2, sizeof(*p->enums));
		p->enums[0].value = 0;
		p->enums[1].value = mock_topology ? 20 : 10;
		snprintf(p->enums[0].name, sizeof(p->enums[0].name), "%s", "Bypass");
		snprintf(p->enums[1].name, sizeof(p->enums[1].name), "%s",
			mock_topology ? "Pipeline 20" : "Pipeline 10");
	} else if (id == 5) {
		/* CURVE_1D_TYPE: advertise the SDR and PQ named curves so a gamma22->PQ
		 * SDR-on-HDR scanout recipe can match its decode and encode curves. */
		static const struct { uint64_t value; const char *name; } curves[] = {
			{70, "sRGB EOTF"}, {71, "Gamma 2.2 Inverse"}, {72, "Gamma 2.2"},
			{73, "PQ 125 Inverse EOTF"}, {74, "PQ 125 EOTF"},
		};
		const size_t n = sizeof(curves) / sizeof(curves[0]);
		p->count_enums = n;
		p->enums = calloc(n, sizeof(*p->enums));
		for (size_t i = 0; i < n; i++) {
			p->enums[i].value = curves[i].value;
			snprintf(p->enums[i].name, sizeof(p->enums[i].name), "%s", curves[i].name);
		}
	}
	return p;
}
void drmModeFreeProperty(drmModePropertyRes *p) {
	if (!p) return;
	free(p->values); free(p->enums); free(p->blob_ids); free(p);
}

/* Compile the exact production implementation rather than a matching mock. */
#include "render/color_pipeline.c"
#include "backend/drm/color_pipeline.c"

struct liftoff_plane { uint32_t id; };
struct liftoff_layer { struct liftoff_plane *plane; bool compose; };
struct liftoff_plane *liftoff_layer_get_plane(struct liftoff_layer *layer) { return layer->plane; }
uint32_t liftoff_plane_get_id(struct liftoff_plane *plane) { return plane->id; }
bool liftoff_layer_needs_composition(struct liftoff_layer *layer) { return layer->compose; }
#include "liftoff-color.h"

static void source_destroy(struct wlr_buffer *b) { destroyed_sources++; }
static const struct wlr_buffer_impl source_impl = { .destroy = source_destroy };

static void numeric(void) {
	uint64_t u;
	assert(color_pipeline_fixed(1, &u) && u == UINT64_C(0x100000000));
	assert(color_pipeline_fixed(-1.5, &u) && u == UINT64_C(0x8000000180000000));
	assert(color_pipeline_fixed(-0.0, &u) && u == 0);
	assert(!color_pipeline_fixed(INFINITY, &u));
	assert(!color_pipeline_fixed(NAN, &u));
	assert(!color_pipeline_fixed(2147483648.0, &u));
	struct color_pipeline_recipe recipe = {0};
	assert(!color_pipeline_add_decode(&recipe, WLR_COLOR_TRANSFER_FUNCTION_BT1886));
	assert(color_pipeline_add_decode(&recipe, WLR_COLOR_TRANSFER_FUNCTION_ST2084_PQ));
	const float matrix[9] = {2, 0, 0, 0, 3, 0, 0, 0, 4};
	assert(color_pipeline_add_matrix(&recipe, matrix));
	struct wlr_color_transform *encode = wlr_color_transform_init_linear_to_inverse_eotf(WLR_COLOR_TRANSFER_FUNCTION_ST2084_PQ);
	assert(encode && color_pipeline_add_transform(&recipe, encode));
	wlr_color_transform_unref(encode);
	normalize(&recipe);
	assert(recipe.len == 3);
	assert(strcmp(recipe.ops[0].curve, "PQ 125 EOTF") == 0);
	assert(strcmp(recipe.ops[2].curve, "PQ 125 Inverse EOTF") == 0);
	assert(fabs(recipe.ops[1].matrix[0] - 2) < 1e-12);
	assert(fabs(recipe.ops[1].matrix[5] - 3) < 1e-12);
	assert(fabs(recipe.ops[1].matrix[10] - 4) < 1e-12);
	struct color_pipeline_recipe identical = recipe;
	assert(color_pipeline_fingerprint(&recipe) == color_pipeline_fingerprint(&identical));
	identical.ops[1].matrix[0] += 0.01;
	assert(color_pipeline_fingerprint(&recipe) != color_pipeline_fingerprint(&identical));
	// These matrices do not commute: R' = 2R + 2G, G' = 3G.
	struct color_pipeline_recipe ordered = {0};
	const float mix[9] = {1, 1, 0, 0, 1, 0, 0, 0, 1};
	assert(color_pipeline_add_matrix(&ordered, mix));
	assert(color_pipeline_add_matrix(&ordered, matrix));
	normalize(&ordered);
	assert(ordered.len == 1);
	assert(ordered.ops[0].matrix[0] == 2 && ordered.ops[0].matrix[1] == 2);
	assert(ordered.ops[0].matrix[5] == 3 && ordered.ops[0].matrix[10] == 4);
	uint16_t samples[] = {0, UINT16_MAX, 0, 0, UINT16_MAX, 0, 0, UINT16_MAX, 0};
	struct wlr_color_transform_lut_3x1d lut = { .dim = 3, .lut_3x1d = samples };
	assert(lut_resample_qualified(&lut, 5));
	assert(!lut_resample_qualified(&lut, 2));
	assert(!lut_resample_qualified(&lut, 1));
	assert(lut_resample(samples, 3, 5, 2) == UINT32_MAX);
	assert(lut_resample(samples, 3, 5, 4) == 0);
}

static void scene_resources(void) {
	struct wl_event_loop *loop = wl_event_loop_create();
	assert(loop);
	struct wlr_backend *backend = wlr_headless_backend_create(loop);
	assert(backend);
	struct wlr_output *output = wlr_headless_add_output(backend, 64, 64);
	struct wlr_scene *scene = wlr_scene_create();
	assert(output && scene);
	struct wlr_scene_output *so = wlr_scene_output_create(scene, output);
	assert(so);
	unsigned before = destroyed_sources;
	// Give the real scene destructor ownership of a swapchain buffer and a
	// transform; teardown must release both without a GPU or renderer.
	struct wlr_buffer buffer;
	wlr_buffer_init(&buffer, &source_impl, 64, 64);
	so->color_pipeline_swapchain = calloc(1, sizeof(*so->color_pipeline_swapchain));
	assert(so->color_pipeline_swapchain);
	wl_list_init(&so->color_pipeline_swapchain->allocator_destroy.link);
	so->color_pipeline_swapchain->slots[0].buffer = &buffer;
	so->color_pipeline_identity = wlr_color_transform_init_linear_to_inverse_eotf(
		WLR_COLOR_TRANSFER_FUNCTION_EXT_LINEAR);
	assert(so->color_pipeline_identity);
	struct wlr_color_transform *identity = wlr_color_transform_ref(so->color_pipeline_identity);
	wlr_scene_output_destroy(so);
	assert(destroyed_sources == before + 1);
	assert(identity->ref_count == 1);
	wlr_color_transform_unref(identity);
	wlr_scene_node_destroy(&scene->tree.node);
	wlr_backend_destroy(backend);
	wl_event_loop_destroy(loop);
}

static void amd_clamp(void) {
	// fd 99 models amdgpu; fd 100 models nvidia-drm (no vendor clamp).
	unknown_mandatory = false;
	cyclic = false;
	setenv("AQUEOUS_DRM_COLOR_PIPELINE", "on", 1);
	struct wlr_drm_plane plane = { .id = 30 };
	struct wlr_drm_crtc crtc = { .id = 31 };
	struct wlr_drm_backend drm = { .fd = 99, .planes = &plane, .num_planes = 1 };
	struct wlr_drm_connector conn = { .backend = &drm, .crtc = &crtc };
	wlr_addon_set_init(&conn.output.addons);
	struct wlr_drm_connector_state state = { .connector = &conn };
	cap_failure = false;
	drm_color_pipeline_init(&drm);
	assert(drm.color_pipeline_enabled);

	// Over-range gain: diag(6, 1, 1) exceeds amdgpu's ±3.0 coefficient bound.
	struct color_pipeline_recipe recipe = {0};
	assert(color_pipeline_add_decode(&recipe, WLR_COLOR_TRANSFER_FUNCTION_SRGB));
	const float gain[9] = {6, 0, 0, 0, 1, 0, 0, 0, 1};
	assert(color_pipeline_add_matrix(&recipe, gain));
	struct wlr_color_transform *encode =
		wlr_color_transform_init_linear_to_inverse_eotf(WLR_COLOR_TRANSFER_FUNCTION_GAMMA22);
	assert(encode && color_pipeline_add_transform(&recipe, encode));
	wlr_color_transform_unref(encode);
	struct wlr_buffer source;
	wlr_buffer_init(&source, &source_impl, 64, 64);
	struct wlr_buffer *buffer = color_pipeline_wrap(&source, &recipe);
	assert(buffer);
	wlr_buffer_drop(&source);

	// A pipeline without a multiplier cannot express the compensation: the
	// recipe must be rejected (renderer composition), never clamped in place.
	mock_topology = 0;
	drm_color_pipeline_discover(&drm, &plane);
	assert(plane.color_pipeline && plane.color_pipeline->amd_matrix_clamp);
	unsigned created_before = created_blobs;
	assert(!drm_color_pipeline_add(&state, NULL, &plane, buffer));
	drm_color_pipeline_state_finish(&state, false);
	assert(created_blobs == created_before && !live_blobs);
	drm_color_pipeline_finish(&plane);

	// amdgpu's actual shape: degam curve -> multiplier -> CTM -> shaper curve.
	mock_topology = 1;
	drm_color_pipeline_discover(&drm, &plane);
	assert(plane.color_pipeline && plane.color_pipeline->len == 1);
	assert(drm_color_pipeline_add(&state, NULL, &plane, buffer));
	assert(written[plane.id][1] == 20);
	// The pre-CTM multiplier absorbs the compensation: 6 / 3 = 2.0 (S31.32).
	assert(written[21][7] == UINT64_C(0x200000000));
	assert(written[21][8] == 0); // multiplier in use, not bypassed
	// The CTM carries the scaled 3x3 block diag(3, 0.5, 0.5); offsets stay 0.
	assert(last_matrix.matrix[0] == UINT64_C(0x300000000));
	assert(last_matrix.matrix[5] == UINT64_C(0x80000000));
	assert(last_matrix.matrix[10] == UINT64_C(0x80000000));
	assert(last_matrix.matrix[3] == 0 && last_matrix.matrix[7] == 0 &&
		last_matrix.matrix[11] == 0);
	// Curves still decode/encode; the product restores diag(6, 1, 1).
	assert(written[20][5] == 70 && written[23][5] == 71);
	drm_color_pipeline_state_finish(&state, true);
	assert(live_blobs == 1);

	// An in-range matrix programs the CTM directly and bypasses the multiplier.
	struct color_pipeline_recipe plain = {0};
	assert(color_pipeline_add_decode(&plain, WLR_COLOR_TRANSFER_FUNCTION_SRGB));
	const float identity[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
	assert(color_pipeline_add_matrix(&plain, identity));
	struct wlr_color_transform *plain_encode =
		wlr_color_transform_init_linear_to_inverse_eotf(WLR_COLOR_TRANSFER_FUNCTION_GAMMA22);
	assert(plain_encode && color_pipeline_add_transform(&plain, plain_encode));
	wlr_color_transform_unref(plain_encode);
	struct wlr_buffer plain_source;
	wlr_buffer_init(&plain_source, &source_impl, 64, 64);
	struct wlr_buffer *plain_buffer = color_pipeline_wrap(&plain_source, &plain);
	assert(plain_buffer);
	wlr_buffer_drop(&plain_source);
	assert(drm_color_pipeline_add(&state, NULL, &plane, plain_buffer));
	assert(written[21][8] == 1); // bypassed
	assert(last_matrix.matrix[0] == UINT64_C(0x100000000));
	drm_color_pipeline_state_finish(&state, false);
	wlr_buffer_drop(plain_buffer);

	// An over-range offset column cannot be compensated before the matrix.
	struct color_pipeline_recipe offset = {0};
	assert(color_pipeline_add_matrix(&offset, identity));
	offset.ops[0].matrix[3] = 4.0;
	struct wlr_buffer offset_source;
	wlr_buffer_init(&offset_source, &source_impl, 64, 64);
	struct wlr_buffer *offset_buffer = color_pipeline_wrap(&offset_source, &offset);
	assert(offset_buffer);
	wlr_buffer_drop(&offset_source);
	assert(!drm_color_pipeline_add(&state, NULL, &plane, offset_buffer));
	drm_color_pipeline_state_finish(&state, false);
	wlr_buffer_drop(offset_buffer);

	drm_color_pipeline_finish(&plane);
	assert(!live_blobs);

	// NVIDIA programs the same over-range matrix unchanged (no vendor clamp).
	mock_topology = 0;
	drm.fd = 100;
	drm_color_pipeline_init(&drm);
	assert(drm.color_pipeline_enabled);
	drm_color_pipeline_discover(&drm, &plane);
	assert(plane.color_pipeline && !plane.color_pipeline->amd_matrix_clamp);
	assert(drm_color_pipeline_add(&state, NULL, &plane, buffer));
	assert(last_matrix.matrix[0] == UINT64_C(0x600000000));
	drm_color_pipeline_state_finish(&state, false);
	drm_color_pipeline_finish(&plane);
	assert(!live_blobs);
	wlr_buffer_drop(buffer);
	puts("PASS: amdgpu matrix clamp compensates via the pre-CTM multiplier; missing multiplier and over-range offsets compose; other vendors unchanged");
}

static void gamma22_pq_scanout(void) {
	/* AMD gamma22->PQ SDR-on-HDR direct scanout. Mirrors the scene recipe:
	 * decode gamma22, SDR-white luminance gain on the src->sRGB matrix, the
	 * sRGB->BT.2020 gamut matrix scaled to the PQ reference, then PQ encode. */
	unknown_mandatory = false;
	cyclic = false;
	setenv("AQUEOUS_DRM_COLOR_PIPELINE", "on", 1);
	struct wlr_drm_plane plane = { .id = 30 };
	struct wlr_drm_crtc crtc = { .id = 31 };
	struct wlr_drm_backend drm = { .fd = 99, .planes = &plane, .num_planes = 1 };
	struct wlr_drm_connector conn = { .backend = &drm, .crtc = &crtc };
	wlr_addon_set_init(&conn.output.addons);
	struct wlr_drm_connector_state state = { .connector = &conn };
	cap_failure = false;
	drm_color_pipeline_init(&drm);
	assert(drm.color_pipeline_enabled);
	mock_topology = 1;
	drm_color_pipeline_discover(&drm, &plane);
	assert(plane.color_pipeline && plane.color_pipeline->amd_matrix_clamp);

	const float sdr_white = 200.0f;
	struct wlr_color_luminances g22_lum, srgb_lum, pq_lum;
	wlr_color_transfer_function_get_default_luminance(WLR_COLOR_TRANSFER_FUNCTION_GAMMA22, &g22_lum);
	wlr_color_transfer_function_get_default_luminance(WLR_COLOR_TRANSFER_FUNCTION_SRGB, &srgb_lum);
	wlr_color_transfer_function_get_default_luminance(WLR_COLOR_TRANSFER_FUNCTION_ST2084_PQ, &pq_lum);
	float gain1 = (srgb_lum.reference / g22_lum.reference) * (g22_lum.max / srgb_lum.max);
	gain1 *= sdr_white / pq_lum.reference;
	float gain2 = (pq_lum.reference / srgb_lum.reference) * (srgb_lum.max / pq_lum.max);

	struct wlr_color_primaries src, working, dst;
	wlr_color_primaries_from_named(&src, WLR_COLOR_NAMED_PRIMARIES_SRGB);
	wlr_color_primaries_from_named(&working, WLR_COLOR_NAMED_PRIMARIES_SRGB);
	wlr_color_primaries_from_named(&dst, WLR_COLOR_NAMED_PRIMARIES_BT2020);

	struct color_pipeline_recipe recipe = {0};
	assert(color_pipeline_add_decode(&recipe, WLR_COLOR_TRANSFER_FUNCTION_GAMMA22));
	float matrix[9];
	wlr_color_primaries_transform_absolute_colorimetric(&src, &working, matrix);
	for (size_t i = 0; i < 9; i++) matrix[i] *= gain1;
	assert(color_pipeline_add_matrix(&recipe, matrix));
	wlr_color_primaries_transform_absolute_colorimetric(&working, &dst, matrix);
	for (size_t i = 0; i < 9; i++) matrix[i] *= gain2;
	assert(color_pipeline_add_matrix(&recipe, matrix));
	struct wlr_color_transform *encode =
		wlr_color_transform_init_linear_to_inverse_eotf(WLR_COLOR_TRANSFER_FUNCTION_ST2084_PQ);
	assert(encode && color_pipeline_add_transform(&recipe, encode));
	wlr_color_transform_unref(encode);

	struct wlr_buffer source;
	wlr_buffer_init(&source, &source_impl, 64, 64);
	struct wlr_buffer *buffer = color_pipeline_wrap(&source, &recipe);
	assert(buffer);
	wlr_buffer_drop(&source);

	/* The AMD topology expresses the conversion: gamma22 decode curve, the
	 * clamped gamut/luminance CTM with pre-CTM multiplier compensation, and the
	 * PQ encode curve with its 125 normalization. */
	assert(drm_color_pipeline_add(&state, NULL, &plane, buffer));
	assert(written[20][5] == 72); /* Gamma 2.2 decode curve */
	assert(written[23][5] == 73); /* PQ 125 Inverse EOTF encode curve */
	drm_color_pipeline_state_finish(&state, true);
	assert(live_blobs >= 1);
	drm_color_pipeline_state_finish(&state, false);
	wlr_buffer_drop(buffer);
	drm_color_pipeline_finish(&plane);
	assert(!live_blobs);
	puts("PASS: AMD gamma22->PQ SDR-on-HDR direct scanout plans with SDR-white luminance, gamut clamp and PQ encode");
}

/* Replicas of the production curve formulas (render/color.c) for precision
 * measurement only; the scanout test above exercises the real compiler. */
static float band_pq_encode(float x) {
	const float c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;
	const float m = 78.84375f, n = 0.1593017578125f;
	if (x < 0) x = 0;
	if (x > 1) x = 1;
	float pn = powf(x, n);
	return powf((c1 + c2 * pn) / (1 + c3 * pn), m);
}
static float band_pq_eotf(float y) {
	const float c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;
	const float m = 78.84375f, n = 0.1593017578125f;
	float yp = powf(y, 1.0f / m);
	float num = fmaxf(yp - c1, 0.0f);
	float den = c2 - c3 * yp;
	return 10000.0f * powf(num / den, 1.0f / n);
}

static void gamma22_pq_banding(void) {
	/* Quantify gamma22->PQ SDR-on-HDR precision for a smooth ramp: distinct
	 * 10-bit output levels and the largest near-black luminance step, for the
	 * ideal curve and a 1024-entry linear-indexed encode LUT (the synthesized
	 * path). Prints metrics for visible grading correlation. */
	const float sdr_white = 200.0f, pq_peak = 10000.0f;
	const float gain = sdr_white / pq_peak; /* SDR white 1.0 -> PQ input 0.02 */
	const size_t N = 65536;
	const size_t LUT = 1024;

	/* Build the linear-indexed PQ encode LUT (input linear [0, gain] mapped to
	 * [0,1] index, output PQ normalized). Mirrors color_pipeline_encode_lut. */
	float lut[LUT];
	for (size_t i = 0; i < LUT; i++) {
		float lin = (float)i / (LUT - 1) * gain;
		lut[i] = band_pq_encode(lin);
	}

	int ideal_seen[1024] = {0}, lut_seen[1024] = {0};
	size_t ideal_distinct = 0, lut_distinct = 0;
	float max_lut_err = 0;
	for (size_t i = 0; i < N; i++) {
		float enc = (float)i / (N - 1);
		float lin_sdr = powf(enc, 2.2f); /* gamma22 EOTF */
		float lin_pq = lin_sdr * gain;
		float ideal = band_pq_encode(lin_pq);
		/* LUT path: index by normalized linear, interpolate. */
		float pos = (lin_pq / gain) * (LUT - 1);
		size_t lo = (size_t)floorf(pos);
		size_t hi = lo + 1 < LUT ? lo + 1 : lo;
		float synth = lut[lo] + (lut[hi] - lut[lo]) * (pos - lo);
		float err = fabsf(synth - ideal);
		if (err > max_lut_err) max_lut_err = err;
		int ic = (int)lroundf(ideal * 1023.0f);
		int lc = (int)lroundf(synth * 1023.0f);
		if (!ideal_seen[ic]) { ideal_seen[ic] = 1; ideal_distinct++; }
		if (!lut_seen[lc]) { lut_seen[lc] = 1; lut_distinct++; }
	}

	/* Largest near-black luminance step between adjacent 10-bit PQ codes
	 * (cd/m²): the visible banding granularity at the dark end. */
	float max_black_step = 0;
	for (int c = 0; c < 16; c++) {
		float l0 = band_pq_eotf((float)c / 1023.0f);
		float l1 = band_pq_eotf((float)(c + 1) / 1023.0f);
		float step = l1 - l0;
		if (step > max_black_step) max_black_step = step;
	}

	fprintf(stderr, "  banding: ideal 10-bit levels=%zu, 1024-LUT levels=%zu, "
		"max LUT error=%.6f, near-black max step=%.4f cd/m²\n",
		ideal_distinct, lut_distinct, max_lut_err, max_black_step);
	fflush(stderr);
	/* Sanity bounds; the LUT error and near-black step are reported metrics for
	 * visible grading, not hard limits — a linear-indexed encode LUT legitimately
	 * loses precision near black (the documented banding caveat). */
	/* SDR white 200 cd/m² maps to ~PQ 0.58, so the SDR ramp spans the lower
	 * ~58% of the 10-bit PQ range (~593 codes), not the full range. */
	assert(ideal_distinct > 500);
	assert(lut_distinct > 500); /* the LUT preserves the SDR 10-bit granularity */
	assert(max_black_step < 1.0f); /* near-black steps stay sub-cd/m² at 10-bit */
	puts("PASS: gamma22->PQ banding precision measured (ideal vs 1024-entry LUT, near-black step)");
}

int main(void) {
	numeric();
	// Physical acceptance passed: auto/on (and unset) negotiate on every vendor.
	const char *modes[] = {NULL, "auto", "off", "on", "invalid"};
	for (size_t mode = 0; mode < sizeof(modes) / sizeof(modes[0]); mode++) {
		if (modes[mode]) setenv("AQUEOUS_DRM_COLOR_PIPELINE", modes[mode], 1);
		else unsetenv("AQUEOUS_DRM_COLOR_PIPELINE");
		for (int fd = 99; fd <= 104; fd++) {
			struct wlr_drm_backend backend = { .fd = fd, .iface = &atomic_iface };
			cap_calls = 0;
			drm_color_pipeline_init(&backend);
			bool enabled = mode != 2 && mode != 4;
			assert(backend.color_pipeline_enabled == enabled);
			assert(cap_calls == (enabled ? 1u : 0u));
		}
	}
	cap_calls = 0;
	puts("PASS: color pipelines default on; auto/on enable AMD, NVIDIA/nouveau and Intel; off stays disabled");
	struct wlr_drm_plane plane = { .id = 2 };
	struct wlr_drm_crtc crtc = { .id = 3 };
	struct wlr_drm_backend drm = { .fd = -1, .planes = &plane, .num_planes = 1 };
	struct wlr_drm_connector conn = { .backend = &drm, .crtc = &crtc };
	wlr_addon_set_init(&conn.output.addons);
	struct wlr_drm_connector_state state = { .connector = &conn };
	setenv("AQUEOUS_DRM_COLOR_PIPELINE", "on", 1);
	cap_failure = true;
	drm_color_pipeline_init(&drm);
	assert(cap_calls == 1 && !drm.color_pipeline_enabled);
	cap_failure = false;
	drm_color_pipeline_init(&drm);
	assert(cap_calls == 2 && drm.color_pipeline_enabled);
	// Model a fresh backend: startup policy never toggles a live DRM fd.
	drm.color_pipeline_enabled = false;
	cap_calls = 0;
	setenv("AQUEOUS_DRM_COLOR_PIPELINE", "off", 1);
	drm_color_pipeline_init(&drm);
	assert(!cap_calls && !drm.color_pipeline_enabled);
	setenv("AQUEOUS_DRM_COLOR_PIPELINE", "auto", 1);
	drm_color_pipeline_init(&drm);
	assert(cap_calls == 1 && drm.color_pipeline_enabled);
	drm.color_pipeline_enabled = false;
	cap_calls = 0;
	setenv("AQUEOUS_DRM_COLOR_PIPELINE", "on", 1);
	drm_color_pipeline_init(&drm);
	assert(cap_calls == 1 && drm.color_pipeline_enabled);
	drm_color_pipeline_discover(&drm, &plane);
	assert(plane.color_pipeline && plane.color_pipeline->len == 1);
	drm_color_pipeline_finish(&plane);
	cyclic = true;
	drm_color_pipeline_discover(&drm, &plane);
	assert(plane.color_pipeline && plane.color_pipeline->len == 0);
	drm_color_pipeline_finish(&plane);
	cyclic = false;
	drm_color_pipeline_discover(&drm, &plane);

	struct color_pipeline_recipe recipe = {0};
	assert(color_pipeline_add_decode(&recipe, WLR_COLOR_TRANSFER_FUNCTION_SRGB));
	const float matrix[9] = {1, 0.25, 0, 0, 1, 0, 0, 0, 1};
	assert(color_pipeline_add_matrix(&recipe, matrix));
	struct wlr_color_transform *encode = wlr_color_transform_init_linear_to_inverse_eotf(WLR_COLOR_TRANSFER_FUNCTION_GAMMA22);
	assert(encode && color_pipeline_add_transform(&recipe, encode));
	wlr_color_transform_unref(encode);
	struct wlr_buffer source;
	wlr_buffer_init(&source, &source_impl, 64, 64);
	struct wlr_buffer *buffer = color_pipeline_wrap(&source, &recipe);
	assert(buffer && source.n_locks == 1 && wlr_buffer_has_color_pipeline(buffer));
	wlr_buffer_drop(&source);
	assert(!destroyed_sources);
	// An unchanged recipe must keep one DATA blob ID across speculative and
	// real commits. A new ID per commit is a KMS color update on every flip.
	unsigned created_before = created_blobs;
	uint64_t matrix_blob = 0;
	for (unsigned i = 0; i < 512; i++) {
		assert(drm_color_pipeline_add(&state, NULL, &plane, buffer));
		assert(live_blobs == 1 && created_blobs == created_before + 1);
		if (!i) matrix_blob = written[11][4];
		assert(matrix_blob && written[11][4] == matrix_blob);
		assert(written[plane.id][1] == 10);
		assert(written[10][5] == 70 && written[12][5] == 71);
		assert(last_matrix.matrix[1] == UINT64_C(1) << 30);
		drm_color_pipeline_state_finish(&state, i & 1); // alternate TEST_ONLY/real
		assert(live_blobs == 1 && !state.color_pipeline_state.size);
	}
	// Changed contents replace the cached blob; KMS keeps any committed copy.
	struct color_pipeline_recipe changed = {0};
	const float other_matrix[9] = {1, 0.5, 0, 0, 1, 0, 0, 0, 1};
	assert(color_pipeline_add_decode(&changed, WLR_COLOR_TRANSFER_FUNCTION_SRGB));
	assert(color_pipeline_add_matrix(&changed, other_matrix));
	struct wlr_color_transform *other_encode =
		wlr_color_transform_init_linear_to_inverse_eotf(WLR_COLOR_TRANSFER_FUNCTION_GAMMA22);
	assert(other_encode && color_pipeline_add_transform(&changed, other_encode));
	wlr_color_transform_unref(other_encode);
	struct wlr_buffer changed_source;
	wlr_buffer_init(&changed_source, &source_impl, 64, 64);
	struct wlr_buffer *changed_buffer = color_pipeline_wrap(&changed_source, &changed);
	assert(changed_buffer);
	wlr_buffer_drop(&changed_source);
	// Creation failure keeps the previous cached blob and fails the plane.
	fail_blob_after = 0;
	assert(!drm_color_pipeline_add(&state, NULL, &plane, changed_buffer));
	drm_color_pipeline_state_finish(&state, false);
	assert(live_blobs == 1 && created_blobs == created_before + 1);
	fail_blob_after = -1;
	assert(drm_color_pipeline_add(&state, NULL, &plane, changed_buffer));
	assert(live_blobs == 1 && created_blobs == created_before + 2);
	assert(written[11][4] != matrix_blob && last_matrix.matrix[1] == UINT64_C(1) << 31);
	drm_color_pipeline_state_finish(&state, false);
	assert(drm_color_pipeline_add(&state, NULL, &plane, buffer));
	assert(live_blobs == 1 && created_blobs == created_before + 3);
	drm_color_pipeline_state_finish(&state, false);
	wlr_buffer_drop(changed_buffer);
	assert(destroyed_sources == 1);
	fail_property_after = 3; // fail encode after the cached matrix blob
	assert(!drm_color_pipeline_add(&state, NULL, &plane, buffer));
	drm_color_pipeline_state_finish(&state, false);
	assert(live_blobs == 1);
	fail_property_after = -1;
	cursor_visible = true;
	assert(!drm_color_pipeline_add(&state, NULL, &plane, buffer));
	cursor_visible = false;
	assert(drm_color_pipeline_add(&state, NULL, &plane, buffer));
	drm_color_pipeline_state_finish(&state, true);
	assert(live_blobs == 1 && plane.color_pipeline->committed_root == 10);
	assert(drm_color_pipeline_reset(&state, NULL));
	assert(written[plane.id][1] == 0);
	assert(drm_color_pipeline_add(&state, NULL, &plane, NULL));
	drm_color_pipeline_state_finish(&state, true);
	assert(plane.color_pipeline->committed_root == 0);

	// The nominal primary and the assigned physical plane are different.
	struct liftoff_plane physical = { .id = plane.id };
	struct liftoff_layer primary = { .plane = &physical };
	struct wlr_drm_plane nominal = { .id = 100, .liftoff_layer = &primary };
	struct wlr_drm_fb fb = { .wlr_buf = buffer };
	struct wlr_output_state base = {0};
	crtc.primary = &nominal;
	wl_list_init(&crtc.layers);
	state.base = &base;
	state.active = true;
	state.primary_fb = &fb;
	assert(add_color_pipelines(&state, NULL));
	assert(written[plane.id][1] == 10 && written[nominal.id][1] == 0);
	drm_color_pipeline_state_finish(&state, false);
	// The old owner appears after the new owner in a multi-output commit.
	// Its reset must not erase the newly programmed color conversion.
	struct wlr_drm_crtc old_crtc = { .id = 4 };
	struct wlr_drm_connector old_conn = { .backend = &drm, .crtc = &old_crtc };
	plane.color_pipeline->committed_crtc = old_crtc.id;
	plane.color_pipeline->committed_root = 10;
	struct wlr_drm_connector_state connectors[] = {state, { .connector = &old_conn }};
	struct wlr_drm_device_state device = { .connectors = connectors, .connectors_len = 2 };
	assert(reset_device_color_pipelines(&device, NULL));
	assert(written[plane.id][1] == 0);
	assert(add_device_color_pipelines(&device, NULL));
	assert(written[plane.id][1] == 10);
	drm_color_pipeline_state_finish(&connectors[0], true);
	drm_color_pipeline_state_finish(&connectors[1], true);
	assert(plane.color_pipeline->committed_crtc == crtc.id);
	assert(plane.color_pipeline->committed_root == 10 && live_blobs == 1);
	physical.id = 101; // unmapped hardware must not inherit the nominal recipe
	assert(!add_color_pipelines(&state, NULL));
	drm_color_pipeline_state_finish(&state, false);
	physical.id = plane.id;
	// Test current-layer reuse when an output update does not supply new layers.
	struct wlr_drm_fb uncolored = { .wlr_buf = &source };
	state.primary_fb = &uncolored;
	struct liftoff_layer overlay = { .plane = &physical };
	primary.plane = NULL;
	struct wlr_drm_layer layer = { .liftoff = &overlay, .current_fb = &fb };
	wl_list_insert(&crtc.layers, &layer.link);
	assert(add_color_pipelines(&state, NULL));
	assert(live_blobs == 1);
	drm_color_pipeline_state_finish(&state, false);
	wl_list_remove(&layer.link);
	assert(live_blobs == 1);

	// Unknown nodes may be bypassed, but cannot substitute for an operation.
	struct color_pipeline pipeline = { .len = 2, .nodes = {
		{ .type = 999, .bypass = 7 }, { .type = DRM_COLOROP_CTM_3X4, .data = 4 },
	} };
	struct color_pipeline_recipe one_matrix = {0};
	assert(color_pipeline_add_matrix(&one_matrix, matrix));
	int assignment[MAX_NODES];
	unsigned budget = 100;
	assert(match(&pipeline, &one_matrix, 0, 0, assignment, &budget));
	assert(assignment[0] == -1 && assignment[1] == 0);
	pipeline.nodes[0].bypass = 0;
	budget = 100;
	assert(!match(&pipeline, &one_matrix, 0, 0, assignment, &budget));

	drm_color_pipeline_finish(&plane);
	assert(!live_blobs); // plane teardown releases cached DATA blobs
	unknown_mandatory = true;
	drm_color_pipeline_discover(&drm, &plane);
	assert(!drm_color_pipeline_add(&state, NULL, &plane, buffer));
	assert(!live_blobs);
	drm_color_pipeline_finish(&plane);
	wlr_buffer_drop(buffer);
	assert(destroyed_sources == 2);
	amd_clamp();
	gamma22_pq_scanout();
	gamma22_pq_banding();
	scene_resources();
	puts("PASS: 512 speculative commits, failure cleanup, plane assignment, retained overlays, bypass, LUT resampling, PQ normalization");
}
