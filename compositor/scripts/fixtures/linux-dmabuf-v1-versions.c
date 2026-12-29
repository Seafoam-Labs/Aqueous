// SPDX-License-Identifier: GPL-3.0-only
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include "version-source.h"

static unsigned main_device_events;
static int renderer_fd, output_fd;
static dev_t render_node, card_node, other_node;
static drmDevice renderer_gpu, other_gpu;
static struct wlr_drm_format_set renderer_formats, plane_formats;

int wlr_renderer_get_drm_fd(struct wlr_renderer *renderer) {
    return renderer_fd;
}

const struct wlr_drm_format_set *wlr_renderer_get_texture_formats(
        struct wlr_renderer *renderer, uint32_t caps) {
    return &renderer_formats;
}

int wlr_backend_get_drm_fd(struct wlr_backend *backend) {
    return output_fd;
}

bool wlr_backend_is_drm(struct wlr_backend *backend) {
    return true;
}

struct wlr_backend *wlr_drm_backend_get_parent(struct wlr_backend *backend) {
    return NULL;
}

const struct wlr_drm_format_set *wlr_output_get_primary_formats(
        struct wlr_output *output, uint32_t caps) {
    return &plane_formats;
}

// Model two DRM nodes on the rendering GPU and a second GPU.
int drmGetDeviceFromDevId(dev_t id, uint32_t flags, drmDevicePtr *device) {
    *device = NULL;
    if (id == render_node || id == card_node) {
        *device = &renderer_gpu;
    } else if (id == other_node) {
        *device = &other_gpu;
    }
    return *device ? 0 : -1;
}

int drmDevicesEqual(drmDevicePtr first, drmDevicePtr second) {
    return first == second;
}

void drmFreeDevice(drmDevicePtr *device) {
    *device = NULL;
}

static void check_scanout_feedback(
        const struct wlr_linux_dmabuf_feedback_v1_init_options *options,
        dev_t target_device, bool same_gpu) {
    struct wlr_linux_dmabuf_feedback_v1 feedback;
    assert(wlr_linux_dmabuf_feedback_v1_init_with_options(&feedback, options));
    assert(feedback.tranches.size == 2 * sizeof(struct wlr_linux_dmabuf_feedback_v1_tranche));
    struct wlr_linux_dmabuf_feedback_v1_tranche *tranches = feedback.tranches.data;
    uint32_t flags = ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SCANOUT;
    if (same_gpu) {
        flags |= ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SAMPLING;
    }
    assert(tranches[0].target_device == target_device);
    assert(tranches[0].flags == flags);
    assert(wlr_drm_format_set_has(&tranches[0].formats, DRM_FORMAT_XRGB8888, DRM_FORMAT_MOD_LINEAR));
    assert(!wlr_drm_format_set_has(&tranches[0].formats, DRM_FORMAT_XRGB8888, 1234));
    assert(tranches[1].target_device == render_node);
    assert(tranches[1].flags == ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SAMPLING);
    assert(wlr_drm_format_set_has(&tranches[1].formats, DRM_FORMAT_XRGB8888, 1234));
    wlr_linux_dmabuf_feedback_v1_finish(&feedback);
}

static void test_main_device(struct wl_display *display, struct wlr_renderer *renderer) {
    struct wlr_linux_dmabuf_feedback_v1_init_options options = {.main_renderer = renderer};
    struct wlr_linux_dmabuf_feedback_v1 feedback;
    assert(wlr_linux_dmabuf_feedback_v1_init_with_options(&feedback, &options));
    struct wlr_linux_dmabuf_feedback_v1_compiled *compiled = feedback_compile(&feedback);
    assert(compiled);
    for (int version = 4; version <= 6; version++) {
        int sockets[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
        struct wl_client *client = wl_client_create(display, sockets[0]);
        assert(client);
        struct wl_resource *resource = wl_resource_create(client, &zwp_linux_dmabuf_feedback_v1_interface, version, 2);
        assert(resource);
        main_device_events = 0;
        feedback_send(compiled, resource);
        assert(main_device_events == (unsigned)(version < 6));
        wl_client_destroy(client);
        close(sockets[1]);
    }
    compiled_feedback_destroy(compiled);
    wlr_linux_dmabuf_feedback_v1_finish(&feedback);
}

static void test_scanout_feedback(struct wl_display *display) {
    renderer_fd = open("/dev/null", O_RDONLY);
    int card_fd = open("/dev/zero", O_RDONLY);
    int other_fd = open("/dev/full", O_RDONLY);
    assert(renderer_fd >= 0 && card_fd >= 0 && other_fd >= 0);
    assert(devid_from_fd(renderer_fd, &render_node));
    assert(devid_from_fd(card_fd, &card_node));
    assert(devid_from_fd(other_fd, &other_node));
    assert(wlr_drm_format_set_add(&renderer_formats, DRM_FORMAT_XRGB8888, DRM_FORMAT_MOD_LINEAR));
    assert(wlr_drm_format_set_add(&renderer_formats, DRM_FORMAT_XRGB8888, 1234));
    assert(wlr_drm_format_set_add(&plane_formats, DRM_FORMAT_XRGB8888, DRM_FORMAT_MOD_LINEAR));

    struct wlr_renderer renderer = {0};
    struct wlr_backend backend = {0};
    struct wlr_output output = {.backend = &backend};
    struct wlr_linux_dmabuf_feedback_v1_init_options options = {
        .main_renderer = &renderer,
        .scanout_primary_output = &output,
    };
    dev_t devices[] = {render_node, card_node, other_node};
    int fds[] = {renderer_fd, card_fd, other_fd};
    for (size_t i = 0; i < 3; i++) {
        output_fd = fds[i];
        check_scanout_feedback(&options, devices[i], i < 2);
    }

    struct wlr_output_layer_feedback_event event = {.formats = &plane_formats};
    options.scanout_primary_output = NULL;
    options.output_layer_feedback_event = &event;
    for (size_t i = 0; i < 3; i++) {
        event.target_device = devices[i];
        check_scanout_feedback(&options, devices[i], i < 2);
    }
    event.target_device = 0;
    check_scanout_feedback(&options, 0, false);

    test_main_device(display, &renderer);

    wlr_drm_format_set_finish(&renderer_formats);
    wlr_drm_format_set_finish(&plane_formats);
    close(renderer_fd);
    close(card_fd);
    close(other_fd);
}

static uint32_t last_flags, last_error;
static unsigned errors, import_failures, import_created, import_checks;
static void protocol_log(void *data, enum wl_protocol_logger_type type,
        const struct wl_protocol_logger_message *message) {
    if (type != WL_PROTOCOL_LOGGER_EVENT) return;
    if (!strcmp(message->message->name, "main_device")) main_device_events++;
    if (!strcmp(message->message->name, "tranche_flags")) last_flags = message->arguments[0].u;
    if (!strcmp(message->message->name, "error")) { last_error = message->arguments[1].u; errors++; }
    if (!strcmp(message->message->name, "failed")) import_failures++;
    if (!strcmp(message->message->name, "created")) import_created++;
}

static bool reject_import(struct wlr_dmabuf_attributes *attribs, void *data) {
    import_checks++;
    return false;
}

static bool accept_import(struct wlr_dmabuf_attributes *attribs, void *data) {
    import_checks++;
    return true;
}

static void import_buffer(struct wl_display *display, struct wlr_linux_dmabuf_v1 *dmabuf,
        uint32_t buffer_id, uint32_t format, uint64_t modifier) {
    int sockets[2]; assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    struct wl_client *client = wl_client_create(display, sockets[0]); assert(client);
    struct wl_resource *resource = wl_resource_create(client, &zwp_linux_buffer_params_v1_interface, 6, 2);
    struct wlr_linux_buffer_params_v1 *params = calloc(1, sizeof(*params)); assert(resource && params);
    params->resource = resource;
    params->linux_dmabuf = dmabuf;
    for (size_t i = 0; i < WLR_DMABUF_MAX_PLANES; i++) params->attributes.fd[i] = -1;
    params->attributes.fd[0] = memfd_create("dmabuf", MFD_CLOEXEC);
    assert(params->attributes.fd[0] >= 0 && ftruncate(params->attributes.fd[0], 4096) == 0);
    params->attributes.n_planes = 1;
    params->attributes.stride[0] = 4;
    params->attributes.modifier = modifier;
    params->has_modifier = true;
    wl_resource_set_implementation(resource, &buffer_params_impl, params, NULL);
    params_create_common(resource, buffer_id, 1, 1, format, 0);
    wl_client_destroy(client); close(sockets[1]);
}

static void test_unsupported_formats(struct wl_display *display) {
    struct wlr_linux_dmabuf_feedback_v1_compiled feedback = {0};
    struct wlr_linux_dmabuf_v1 dmabuf = {
        .default_feedback = &feedback,
        .main_device_fd = -1,
        .check_dmabuf_callback = reject_import,
    };
    assert(wlr_drm_format_set_add(&dmabuf.default_formats, DRM_FORMAT_XRGB8888, 1234));
    wl_list_init(&dmabuf.surfaces);
    errors = 0; import_failures = 0; import_created = 0; import_checks = 0;
    import_buffer(display, &dmabuf, 0, DRM_FORMAT_XRGB8888, 1234);
    assert(import_failures == 1 && import_checks == 1 && import_created == 0 && errors == 0);
    import_buffer(display, &dmabuf, 0, DRM_FORMAT_XRGB8888, 5678);
    import_buffer(display, &dmabuf, 0, DRM_FORMAT_ABGR8888, 1234);
    assert(import_failures == 3 && import_checks == 1 && import_created == 0 && errors == 0);
    import_buffer(display, &dmabuf, 3, DRM_FORMAT_XRGB8888, 5678);
    assert(import_failures == 3 && import_checks == 1 && import_created == 0 && errors == 1);
    assert(last_error == ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_WL_BUFFER);
    wlr_drm_format_set_finish(&dmabuf.default_formats);
}

static void test_accepted_formats(struct wl_display *display) {
    struct wlr_linux_dmabuf_feedback_v1_compiled feedback = {0};
    struct wlr_linux_dmabuf_v1 dmabuf = {
        .default_feedback = &feedback,
        .main_device_fd = -1,
        .check_dmabuf_callback = accept_import,
    };
    assert(wlr_drm_format_set_add(&dmabuf.default_formats, DRM_FORMAT_XRGB8888, 1234));
    wl_list_init(&dmabuf.surfaces);
    errors = 0; import_failures = 0; import_created = 0; import_checks = 0;
    import_buffer(display, &dmabuf, 0, DRM_FORMAT_XRGB8888, 1234);
    assert(import_created == 1 && import_failures == 0 && import_checks == 1 && errors == 0);
    import_buffer(display, &dmabuf, 3, DRM_FORMAT_XRGB8888, 1234);
    assert(import_created == 1 && import_failures == 0 && import_checks == 2 && errors == 0);
    wlr_drm_format_set_finish(&dmabuf.default_formats);
}

static void test_surface_feedback(struct wl_display *display) {
    struct wlr_linux_dmabuf_feedback_v1_compiled default_feedback = {.main_device = 123};
    struct wlr_linux_dmabuf_v1 dmabuf = {
        .default_feedback = &default_feedback,
        .main_device_fd = -1,
        .check_dmabuf_callback = accept_import,
    };
    assert(wlr_drm_format_set_add(&dmabuf.default_formats, DRM_FORMAT_XRGB8888, DRM_FORMAT_MOD_LINEAR));
    wl_list_init(&dmabuf.surfaces);

    struct wlr_surface surface = {0};
    wlr_addon_set_init(&surface.addons);

    struct wlr_linux_dmabuf_feedback_v1 feedback = {.main_device = 123};
    struct wlr_linux_dmabuf_feedback_v1_tranche *tranche =
        wlr_linux_dmabuf_feedback_add_tranche(&feedback);
    assert(tranche);
    tranche->target_device = 123;
    tranche->flags = ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SAMPLING;
    assert(wlr_drm_format_set_add(&tranche->formats, DRM_FORMAT_XRGB8888, 1234));
    assert(wlr_linux_dmabuf_v1_set_surface_feedback(&dmabuf, &surface, &feedback));
    wlr_linux_dmabuf_feedback_v1_finish(&feedback);

    assert(dmabuf_format_advertised(&dmabuf, DRM_FORMAT_XRGB8888, 1234));
    assert(dmabuf_format_advertised(&dmabuf, DRM_FORMAT_XRGB8888, DRM_FORMAT_MOD_LINEAR));
    assert(!dmabuf_format_advertised(&dmabuf, DRM_FORMAT_XRGB8888, 5678));

    errors = 0; import_failures = 0; import_created = 0; import_checks = 0;
    import_buffer(display, &dmabuf, 0, DRM_FORMAT_XRGB8888, 1234);
    assert(import_created == 1 && import_failures == 0 && import_checks == 1 && errors == 0);

    assert(wlr_linux_dmabuf_v1_set_surface_feedback(&dmabuf, &surface, NULL));
    assert(!dmabuf_format_advertised(&dmabuf, DRM_FORMAT_XRGB8888, 1234));
    assert(dmabuf_format_advertised(&dmabuf, DRM_FORMAT_XRGB8888, DRM_FORMAT_MOD_LINEAR));

    import_buffer(display, &dmabuf, 0, DRM_FORMAT_XRGB8888, 1234);
    assert(import_created == 1 && import_failures == 1 && import_checks == 1 && errors == 0);

    wlr_addon_set_finish(&surface.addons);
    wlr_drm_format_set_finish(&dmabuf.default_formats);
}

int main(void) {
    struct wl_display *display = wl_display_create(); assert(display);
    struct wl_protocol_logger *logger = wl_display_add_protocol_logger(display, protocol_log, NULL);
    test_scanout_feedback(display);
    test_unsupported_formats(display);
    test_accepted_formats(display);
    test_surface_feedback(display);
    for (int version = 4; version <= 6; version++) {
        int sockets[2]; assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
        struct wl_client *client = wl_client_create(display, sockets[0]); assert(client);
        struct wl_resource *feedback = wl_resource_create(client, &zwp_linux_dmabuf_feedback_v1_interface, version, 2);
        struct wlr_linux_dmabuf_feedback_v1_compiled_tranche tranche = {0};
        tranche.flags = ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SAMPLING;
        feedback_tranche_send(&tranche, feedback);
        assert(last_flags == (version == 6 ? tranche.flags : 0));
        tranche.flags |= ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SCANOUT;
        feedback_tranche_send(&tranche, feedback);
        assert(last_flags == (version == 6 ? tranche.flags : ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SCANOUT));
        wl_client_destroy(client); close(sockets[1]);
    }
    struct wlr_linux_dmabuf_feedback_v1_compiled feedback = {.main_device = 123};
    struct wlr_linux_dmabuf_v1 dmabuf = {.default_feedback = &feedback};
    for (unsigned scenario = 0; scenario < 3; scenario++) {
        int sockets[2]; assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
        struct wl_client *client = wl_client_create(display, sockets[0]); assert(client);
        struct wlr_linux_buffer_params_v1 params = {.linux_dmabuf = &dmabuf};
        params.resource = wl_resource_create(client, &zwp_linux_buffer_params_v1_interface, 6, 2);
        wl_resource_set_implementation(params.resource, &buffer_params_impl, &params, NULL);
        dev_t device = 123;
        struct wl_array array = {.size = sizeof(device), .data = &device};
        if (scenario == 0) {
            assert(sampling_device_supported(&params));
            params_set_sampling_device(client, params.resource, &array);
            assert(params.has_sampling_device && sampling_device_supported(&params));
            device = 0;
            params_set_sampling_device(client, params.resource, &array);
            assert(params.sampling_device == 0 && !sampling_device_supported(&params));
            assert(errors == 0);
        } else if (scenario == 1) {
            array.size--;
            params_set_sampling_device(client, params.resource, &array);
            assert(errors == 1 && last_error == ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_INVALID_DEV_T_SIZE);
        } else {
            wl_resource_set_user_data(params.resource, NULL);
            params_set_sampling_device(client, params.resource, &array);
            assert(errors == 2 && last_error == ZWP_LINUX_BUFFER_PARAMS_V1_ERROR_ALREADY_USED);
        }
        wl_client_destroy(client); close(sockets[1]);
    }
    wl_protocol_logger_destroy(logger); wl_display_destroy(display);
    puts("PASS DMA-BUF v4/v5/v6: scanout and sampling feedback, main_device version, sampling selection, unsupported formats, accepted formats, surface feedback and params errors");
}
