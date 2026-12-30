// SPDX-License-Identifier: GPL-3.0-only
//
// Aqueous demo visual clients: layer-shell wallpaper, animated game window,
// and animated media player window. Rendered with Cairo into shared memory.
//
// Usage:
//   demo-client background [wallpaper.png]
//   demo-client game
//   demo-client media
//
// The optional background image (or AQUEOUS_DEMO_WALLPAPER) replaces the
// animated gradient with a cover-fitted PNG.

#define _POSIX_C_SOURCE 200809L
#define _GNU_SOURCE

#include <errno.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <cairo/cairo.h>

#include "xdg-shell-client-protocol.h"
#include "wlr-layer-shell-client-protocol.h"

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct xdg_wm_base *wm_base;
static struct zwlr_layer_shell_v1 *layer_shell;

static volatile sig_atomic_t quit_requested;

static void on_signal(int sig) {
    (void)sig;
    quit_requested = 1;
}

static double now_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static double hyp(double a, double b) {
    return hypot(a, b);
}

struct shm_buffer {
    struct wl_buffer *buffer;
    void *data;
    size_t size;
    int width;
    int height;
    bool busy;
    bool mismatch;
    struct shm_buffer *next;
};

static void shm_buffer_release(void *data, struct wl_buffer *wl_buffer) {
    struct shm_buffer *buffer = data;
    (void)wl_buffer;
    buffer->busy = false;
    if (buffer->mismatch) {
        /* Freed by the owning window on its next sweep. */
    }
}

static const struct wl_buffer_listener shm_buffer_listener = {
    .release = shm_buffer_release,
};

static struct shm_buffer *shm_buffer_create(int width, int height) {
    struct shm_buffer *buffer = calloc(1, sizeof(*buffer));
    if (!buffer) return NULL;
    buffer->width = width;
    buffer->height = height;
    buffer->size = (size_t)width * (size_t)height * 4;
    int fd = memfd_create("aqueous-demo-buffer", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, (off_t)buffer->size) != 0) {
        if (fd >= 0) close(fd);
        free(buffer);
        return NULL;
    }
    buffer->data = mmap(NULL, buffer->size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (buffer->data == MAP_FAILED) {
        close(fd);
        free(buffer);
        return NULL;
    }
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int)buffer->size);
    buffer->buffer = wl_shm_pool_create_buffer(pool, 0, width, height, width * 4,
                                               WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);
    wl_buffer_add_listener(buffer->buffer, &shm_buffer_listener, buffer);
    return buffer;
}

static void shm_buffer_destroy(struct shm_buffer *buffer) {
    if (!buffer) return;
    if (buffer->buffer) wl_buffer_destroy(buffer->buffer);
    if (buffer->data && buffer->data != MAP_FAILED) munmap(buffer->data, buffer->size);
    free(buffer);
}

static cairo_surface_t *shm_buffer_surface(struct shm_buffer *buffer) {
    return cairo_image_surface_create_for_data(
        buffer->data, CAIRO_FORMAT_ARGB32, buffer->width, buffer->height,
        buffer->width * 4);
}

static void rounded_rectangle(cairo_t *cr, double x, double y, double w, double h, double r) {
    if (r <= 0) {
        cairo_rectangle(cr, x, y, w, h);
        return;
    }
    double radius = fmin(r, fmin(w, h) / 2.0);
    cairo_new_sub_path(cr);
    cairo_arc(cr, x + w - radius, y + radius, radius, -M_PI / 2.0, 0);
    cairo_arc(cr, x + w - radius, y + h - radius, radius, 0, M_PI / 2.0);
    cairo_arc(cr, x + radius, y + h - radius, radius, M_PI / 2.0, M_PI);
    cairo_arc(cr, x + radius, y + radius, radius, M_PI, 3.0 * M_PI / 2.0);
    cairo_close_path(cr);
}

static void color_stop(cairo_pattern_t *pattern, double offset, uint32_t rgb, double alpha) {
    cairo_pattern_add_color_stop_rgba(pattern, offset,
                                      ((rgb >> 16) & 0xff) / 255.0,
                                      ((rgb >> 8) & 0xff) / 255.0,
                                      (rgb & 0xff) / 255.0,
                                      alpha);
}

/* ------------------------------------------------------------------------- */
/* Wallpaper                                                                 */
/* ------------------------------------------------------------------------- */

static void draw_wallpaper(cairo_t *cr, int width, int height) {
    double w = width, h = height;
    double unit = fmin(w / 1280.0, h / 720.0);

    /* Base gradient */
    cairo_pattern_t *base = cairo_pattern_create_linear(0, 0, w, h);
    color_stop(base, 0.0, 0x070b1c, 1.0);
    color_stop(base, 0.45, 0x101335, 1.0);
    color_stop(base, 0.75, 0x1a1140, 1.0);
    color_stop(base, 1.0, 0x2a0f36, 1.0);
    cairo_set_source(cr, base);
    cairo_paint(cr);
    cairo_pattern_destroy(base);

    /* Soft color glows */
    struct glow { double x, y, r; uint32_t rgb; double alpha; };
    const struct glow glows[] = {
        { 0.14, 0.18, 0.52, 0x00d9ff, 0.55 },
        { 0.86, 0.22, 0.58, 0xff2e97, 0.50 },
        { 0.82, 0.88, 0.50, 0xffa62b, 0.42 },
        { 0.28, 0.86, 0.56, 0x6d5cff, 0.52 },
        { 0.52, 0.50, 0.62, 0x1e6bff, 0.24 },
        { 0.62, 0.08, 0.36, 0x00ffc8, 0.22 },
    };
    for (size_t i = 0; i < sizeof(glows) / sizeof(glows[0]); i++) {
        const struct glow *g = &glows[i];
        cairo_pattern_t *grad = cairo_pattern_create_radial(
            g->x * w, g->y * h, 0, g->x * w, g->y * h, g->r * hyp(h, w));
        color_stop(grad, 0.0, g->rgb, g->alpha);
        color_stop(grad, 0.45, g->rgb, g->alpha * 0.42);
        color_stop(grad, 1.0, g->rgb, 0.0);
        cairo_set_source(cr, grad);
        cairo_paint(cr);
        cairo_pattern_destroy(grad);
    }

    /* Flowing ribbon waves */
    for (int band = 0; band < 4; band++) {
        double y_base = h * (0.42 + band * 0.14);
        double amp = h * (0.055 + 0.012 * band);
        double thickness = h * (0.045 + band * 0.010);
        double phase = band * 1.35;
        cairo_pattern_t *wave = cairo_pattern_create_linear(0, y_base - amp, w, y_base + amp);
        if (band % 2 == 0) {
            color_stop(wave, 0.0, 0x2ee6ff, 0.0);
            color_stop(wave, 0.30, 0x2ee6ff, 0.16);
            color_stop(wave, 0.65, 0x9b6dff, 0.18);
            color_stop(wave, 1.0, 0xff4fa3, 0.0);
        } else {
            color_stop(wave, 0.0, 0xffb45e, 0.0);
            color_stop(wave, 0.35, 0xffb45e, 0.14);
            color_stop(wave, 0.72, 0xff5ea8, 0.16);
            color_stop(wave, 1.0, 0xff5ea8, 0.0);
        }
        cairo_new_path(cr);
        for (int i = 0; i <= 80; i++) {
            double t = i / 80.0;
            double x = t * w;
            double y = y_base + sin(t * 2.0 * M_PI * (1.1 + band * 0.14) + phase) * amp
                              + sin(t * 2.0 * M_PI * 2.7 + phase * 0.6) * amp * 0.28;
            if (i == 0) cairo_move_to(cr, x, y);
            else cairo_line_to(cr, x, y);
        }
        for (int i = 80; i >= 0; i--) {
            double t = i / 80.0;
            double x = t * w;
            double y = y_base + sin(t * 2.0 * M_PI * (1.1 + band * 0.14) + phase) * amp
                              + sin(t * 2.0 * M_PI * 2.7 + phase * 0.6) * amp * 0.28
                              + thickness * (0.65 + 0.35 * sin(t * M_PI));
            cairo_line_to(cr, x, y);
        }
        cairo_close_path(cr);
        cairo_set_source(cr, wave);
        cairo_fill(cr);
        cairo_pattern_destroy(wave);
    }

    /* Crisp rings make the backdrop blur visible behind translucent windows. */
    const double ring_cx = w * 0.735;
    const double ring_cy = h * 0.37;
    const double ring_radii[] = { 0.10, 0.17, 0.25, 0.34, 0.44 };
    for (size_t i = 0; i < sizeof(ring_radii) / sizeof(ring_radii[0]); i++) {
        double radius = ring_radii[i] * hyp(h, w);
        cairo_set_line_width(cr, (1.6 + i * 0.35) * unit);
        cairo_pattern_t *ring = cairo_pattern_create_linear(ring_cx - radius, ring_cy - radius,
                                                           ring_cx + radius, ring_cy + radius);
        color_stop(ring, 0.0, 0x8ef4ff, 0.32 - i * 0.045);
        color_stop(ring, 0.5, 0xc9a7ff, 0.18 - i * 0.02);
        color_stop(ring, 1.0, 0xff8fc7, 0.26 - i * 0.035);
        cairo_set_source(cr, ring);
        cairo_arc(cr, ring_cx, ring_cy, radius, 0, 2.0 * M_PI);
        cairo_stroke(cr);
        cairo_pattern_destroy(ring);
    }

    /* Floating bokeh discs */
    struct disc { double x, y, r; uint32_t rgb; double alpha; };
    const struct disc discs[] = {
        { 0.09, 0.68, 0.055, 0x7cf7ff, 0.20 },
        { 0.16, 0.80, 0.028, 0xffffff, 0.16 },
        { 0.94, 0.57, 0.070, 0xff7ac8, 0.15 },
        { 0.72, 0.92, 0.040, 0xffd27a, 0.18 },
        { 0.44, 0.12, 0.034, 0xffffff, 0.12 },
        { 0.58, 0.88, 0.022, 0x9fe8ff, 0.20 },
    };
    for (size_t i = 0; i < sizeof(discs) / sizeof(discs[0]); i++) {
        const struct disc *d = &discs[i];
        cairo_pattern_t *grad = cairo_pattern_create_radial(
            (d->x - 0.3 * d->r) * w, (d->y - 0.3 * d->r) * h, 0,
            d->x * w, d->y * h, d->r * hyp(h, w));
        color_stop(grad, 0.0, d->rgb, d->alpha);
        color_stop(grad, 0.75, d->rgb, d->alpha * 0.55);
        color_stop(grad, 1.0, d->rgb, 0.0);
        cairo_set_source(cr, grad);
        cairo_arc(cr, d->x * w, d->y * h, d->r * hyp(h, w), 0, 2.0 * M_PI);
        cairo_fill(cr);
        cairo_pattern_destroy(grad);
    }

    /* Subtle dot lattice */
    cairo_set_source_rgba(cr, 1, 1, 1, 0.055);
    double step = 30.0 * unit;
    for (double y = step * 0.6; y < h; y += step) {
        for (double x = step * 0.6; x < w; x += step) {
            cairo_arc(cr, x, y, 1.15 * unit, 0, 2.0 * M_PI);
            cairo_fill(cr);
        }
    }

    /* Faint wordmark */
    cairo_select_font_face(cr, "Inter Display", CAIRO_FONT_SLANT_NORMAL,
                           CAIRO_FONT_WEIGHT_BOLD);
    cairo_set_font_size(cr, 118.0 * unit);
    cairo_text_extents_t ext;
    const char *mark = "AQUEOUS";
    cairo_text_extents(cr, mark, &ext);
    double mx = (w - ext.width) / 2.0 - ext.x_bearing;
    double my = h * 0.56;
    cairo_set_source_rgba(cr, 1, 1, 1, 0.055);
    cairo_move_to(cr, mx, my);
    cairo_show_text(cr, mark);

    /* Soft vignette */
    cairo_pattern_t *vignette = cairo_pattern_create_radial(
        w * 0.5, h * 0.5, fmin(w, h) * 0.28, w * 0.5, h * 0.5, hypot(w, h) * 0.62);
    color_stop(vignette, 0.0, 0x000000, 0.0);
    color_stop(vignette, 0.72, 0x000000, 0.10);
    color_stop(vignette, 1.0, 0x000000, 0.42);
    cairo_set_source(cr, vignette);
    cairo_paint(cr);
    cairo_pattern_destroy(vignette);
}

/* Cover-fit a wallpaper image into the background surface, preserving aspect. */
static void draw_wallpaper_image(cairo_t *cr, int width, int height, cairo_surface_t *image) {
    int iw = cairo_image_surface_get_width(image);
    int ih = cairo_image_surface_get_height(image);
    if (iw <= 0 || ih <= 0) {
        draw_wallpaper(cr, width, height);
        return;
    }
    double scale = fmax((double)width / iw, (double)height / ih);
    double dw = iw * scale;
    double dh = ih * scale;
    double ox = ((double)width - dw) / 2.0;
    double oy = ((double)height - dh) / 2.0;
    cairo_save(cr);
    cairo_rectangle(cr, 0, 0, width, height);
    cairo_clip(cr);
    cairo_translate(cr, ox, oy);
    cairo_scale(cr, scale, scale);
    cairo_set_source_surface(cr, image, 0, 0);
    cairo_pattern_set_filter(cairo_get_source(cr), CAIRO_FILTER_GOOD);
    cairo_paint(cr);
    cairo_restore(cr);
}

/* ------------------------------------------------------------------------- */
/* Layer-shell background                                                    */
/* ------------------------------------------------------------------------- */

struct background_state {
    struct wl_surface *surface;
    struct zwlr_layer_surface_v1 *layer_surface;
    struct shm_buffer *buffer;
    cairo_surface_t *image;
    int width;
    int height;
    bool configured;
};

static void background_configure(void *data, struct zwlr_layer_surface_v1 *layer_surface,
                                 uint32_t serial, uint32_t width, uint32_t height) {
    struct background_state *bg = data;
    zwlr_layer_surface_v1_ack_configure(layer_surface, serial);
    int new_width = width > 0 ? (int)width : 1280;
    int new_height = height > 0 ? (int)height : 720;
    if (!bg->buffer || bg->width != new_width || bg->height != new_height) {
        shm_buffer_destroy(bg->buffer);
        bg->buffer = shm_buffer_create(new_width, new_height);
        bg->width = new_width;
        bg->height = new_height;
        cairo_surface_t *surface = shm_buffer_surface(bg->buffer);
        cairo_t *cr = cairo_create(surface);
        if (bg->image) draw_wallpaper_image(cr, new_width, new_height, bg->image);
        else draw_wallpaper(cr, new_width, new_height);
        cairo_destroy(cr);
        cairo_surface_destroy(surface);
    }
    wl_surface_attach(bg->surface, bg->buffer->buffer, 0, 0);
    wl_surface_damage_buffer(bg->surface, 0, 0, new_width, new_height);
    wl_surface_commit(bg->surface);
    bg->configured = true;
}

static void background_closed(void *data, struct zwlr_layer_surface_v1 *layer_surface) {
    (void)data;
    (void)layer_surface;
    quit_requested = 1;
}

static const struct zwlr_layer_surface_v1_listener background_listener = {
    .configure = background_configure,
    .closed = background_closed,
};

static int run_background(const char *image_path) {
    struct background_state bg = {0};
    if (image_path && image_path[0]) {
        bg.image = cairo_image_surface_create_from_png(image_path);
        if (cairo_surface_status(bg.image) != CAIRO_STATUS_SUCCESS) {
            fprintf(stderr, "demo-client: cannot load wallpaper %s: %s\n", image_path,
                    cairo_status_to_string(cairo_surface_status(bg.image)));
            cairo_surface_destroy(bg.image);
            bg.image = NULL;
        }
    }
    bg.surface = wl_compositor_create_surface(compositor);
    bg.layer_surface = zwlr_layer_shell_v1_get_layer_surface(
        layer_shell, bg.surface, NULL, ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND, "aqueous-demo-wallpaper");
    zwlr_layer_surface_v1_set_anchor(bg.layer_surface,
        ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM |
        ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    zwlr_layer_surface_v1_set_exclusive_zone(bg.layer_surface, -1);
    zwlr_layer_surface_v1_set_keyboard_interactivity(bg.layer_surface,
        ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
    zwlr_layer_surface_v1_add_listener(bg.layer_surface, &background_listener, &bg);
    wl_surface_commit(bg.surface);
    wl_display_roundtrip(display);
    while (!quit_requested) {
        if (wl_display_dispatch(display) < 0) break;
    }
    shm_buffer_destroy(bg.buffer);
    zwlr_layer_surface_v1_destroy(bg.layer_surface);
    wl_surface_destroy(bg.surface);
    if (bg.image) cairo_surface_destroy(bg.image);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Game scene                                                                */
/* ------------------------------------------------------------------------- */

static double hash01(uint32_t n) {
    n = (n ^ 61u) ^ (n >> 16);
    n = n + (n << 3);
    n = n ^ (n >> 4);
    n = n * 0x27d4eb2du;
    n = n ^ (n >> 15);
    return (double)(n & 0xffffffu) / (double)0x1000000u;
}

static void draw_text_label(cairo_t *cr, const char *text, double x, double y,
                            double size, uint32_t rgb, double alpha, bool bold) {
    cairo_select_font_face(cr, bold ? "Inter" : "MonoLisa", CAIRO_FONT_SLANT_NORMAL,
                           bold ? CAIRO_FONT_WEIGHT_BOLD : CAIRO_FONT_WEIGHT_NORMAL);
    cairo_set_font_size(cr, size);
    cairo_set_source_rgba(cr, ((rgb >> 16) & 0xff) / 255.0,
                          ((rgb >> 8) & 0xff) / 255.0, (rgb & 0xff) / 255.0, alpha);
    cairo_move_to(cr, x, y);
    cairo_show_text(cr, text);
}

static void draw_game(cairo_t *cr, int width, int height, double t) {
    double w = width, h = height;
    double s = fmin(h / 440.0, w / 760.0);
    double cx = w * 0.5, cy = h * 0.5;

    /* Deep space backdrop */
    cairo_pattern_t *bg = cairo_pattern_create_linear(0, 0, w, h);
    color_stop(bg, 0.0, 0x040612, 1.0);
    color_stop(bg, 0.5, 0x081028, 1.0);
    color_stop(bg, 1.0, 0x140b2c, 1.0);
    cairo_set_source(cr, bg);
    cairo_paint(cr);
    cairo_pattern_destroy(bg);

    /* Nebula glows */
    struct neb { double x, y, r; uint32_t rgb; double alpha; };
    const struct neb nebs[] = {
        { 0.22, 0.30, 0.42, 0x00d4ff, 0.22 },
        { 0.78, 0.68, 0.48, 0xff3d9a, 0.18 },
        { 0.55, 0.15, 0.30, 0x7b5cff, 0.22 },
    };
    for (size_t i = 0; i < sizeof(nebs) / sizeof(nebs[0]); i++) {
        const struct neb *n = &nebs[i];
        cairo_pattern_t *g = cairo_pattern_create_radial(
            n->x * w, n->y * h, 0, n->x * w, n->y * h, n->r * hyp(h, w));
        color_stop(g, 0.0, n->rgb, n->alpha);
        color_stop(g, 1.0, n->rgb, 0.0);
        cairo_set_source(cr, g);
        cairo_paint(cr);
        cairo_pattern_destroy(g);
    }

    /* Parallax starfield */
    for (int layer = 0; layer < 3; layer++) {
        int count = 46 + layer * 26;
        double speed = 0.018 + layer * 0.036;
        double pixel = (0.7 + layer * 0.55) * s;
        for (int i = 0; i < count; i++) {
            uint32_t seed = (uint32_t)(i * 2654435761u + layer * 9781u + 17u);
            double x = hash01(seed) * (w + 80.0);
            double y = hash01(seed * 7u + 13u) * h;
            double px = fmod(x - t * speed * w + 10.0 * w, w + 80.0) - 40.0;
            double twinkle = 0.55 + 0.45 * sin(t * (0.8 + hash01(seed * 3u) * 2.2) + i);
            double alpha = (0.25 + 0.65 * hash01(seed * 11u)) * twinkle;
            cairo_set_source_rgba(cr, 0.82, 0.92, 1.0, alpha);
            cairo_arc(cr, px, y, pixel * (0.7 + hash01(seed * 5u) * 0.9), 0, 2.0 * M_PI);
            cairo_fill(cr);
        }
    }

    /* Distant planet with ring */
    double planet_x = w * 0.80 + sin(t * 0.25) * 3.0 * s;
    double planet_y = h * 0.34;
    double planet_r = 0.165 * h;
    cairo_save(cr);
    cairo_translate(cr, planet_x, planet_y);
    cairo_rotate(cr, -0.38);
    cairo_scale(cr, 1.0, 0.32);
    cairo_set_line_width(cr, 0.05 * planet_r);
    cairo_pattern_t *ring = cairo_pattern_create_linear(-planet_r * 1.8, 0, planet_r * 1.8, 0);
    color_stop(ring, 0.0, 0x6ee7ff, 0.0);
    color_stop(ring, 0.25, 0x8ef4ff, 0.55);
    color_stop(ring, 0.5, 0xd7b8ff, 0.35);
    color_stop(ring, 0.78, 0xffa8d8, 0.5);
    color_stop(ring, 1.0, 0xffa8d8, 0.0);
    cairo_set_source(cr, ring);
    cairo_arc(cr, 0, 0, planet_r * 1.55, 0, 2.0 * M_PI);
    cairo_stroke(cr);
    cairo_pattern_destroy(ring);
    cairo_restore(cr);

    cairo_pattern_t *planet = cairo_pattern_create_radial(
        planet_x - planet_r * 0.38, planet_y - planet_r * 0.42, planet_r * 0.1,
        planet_x, planet_y, planet_r * 1.15);
    color_stop(planet, 0.0, 0x9fe8ff, 1.0);
    color_stop(planet, 0.35, 0x3b82f6, 1.0);
    color_stop(planet, 0.72, 0x1e3a8a, 1.0);
    color_stop(planet, 1.0, 0x0a1030, 1.0);
    cairo_set_source(cr, planet);
    cairo_arc(cr, planet_x, planet_y, planet_r, 0, 2.0 * M_PI);
    cairo_fill(cr);
    cairo_pattern_destroy(planet);

    /* Planet bands */
    cairo_save(cr);
    cairo_arc(cr, planet_x, planet_y, planet_r, 0, 2.0 * M_PI);
    cairo_clip(cr);
    cairo_set_source_rgba(cr, 1, 1, 1, 0.10);
    for (int i = -2; i <= 2; i++) {
        cairo_set_line_width(cr, 2.2 * s);
        cairo_arc(cr, planet_x, planet_y + i * planet_r * 0.42, planet_r * 1.1,
                  M_PI * 1.12, M_PI * 1.88);
        cairo_stroke(cr);
    }
    cairo_restore(cr);

    /* Asteroids */
    for (int i = 0; i < 6; i++) {
        uint32_t seed = (uint32_t)(i * 911u + 5u);
        double speed = 0.055 + hash01(seed * 3u) * 0.09;
        double ax = fmod(hash01(seed) * (w + 200.0) - t * speed * w + 2000.0, w + 200.0) - 100.0;
        double ay = h * (0.16 + hash01(seed * 7u) * 0.68) + sin(t * 0.7 + i) * 8.0 * s;
        double ar = (7.0 + hash01(seed * 11u) * 15.0) * s;
        double rot = t * (0.15 + hash01(seed * 13u) * 0.35) + i;
        cairo_save(cr);
        cairo_translate(cr, ax, ay);
        cairo_rotate(cr, rot);
        cairo_new_path(cr);
        int points = 7;
        for (int p = 0; p < points; p++) {
            double angle = p * 2.0 * M_PI / points;
            double rr = ar * (0.72 + 0.35 * hash01(seed * 17u + (uint32_t)p));
            double px = cos(angle) * rr, py = sin(angle) * rr;
            if (p == 0) cairo_move_to(cr, px, py);
            else cairo_line_to(cr, px, py);
        }
        cairo_close_path(cr);
        cairo_pattern_t *ag = cairo_pattern_create_linear(-ar, -ar, ar, ar);
        color_stop(ag, 0.0, 0x8f9bb8, 1.0);
        color_stop(ag, 0.55, 0x444f68, 1.0);
        color_stop(ag, 1.0, 0x1d2233, 1.0);
        cairo_set_source(cr, ag);
        cairo_fill_preserve(cr);
        cairo_pattern_destroy(ag);
        cairo_set_source_rgba(cr, 0.75, 0.85, 1.0, 0.18);
        cairo_set_line_width(cr, 1.0 * s);
        cairo_stroke(cr);
        cairo_restore(cr);
    }

    /* Enemy drones */
    for (int i = 0; i < 3; i++) {
        double speed = 0.085 + i * 0.012;
        double ex = fmod(w * (0.62 + i * 0.13) - t * speed * w + 4000.0, w + 140.0) - 70.0;
        double ey = h * (0.22 + i * 0.26) + sin(t * 1.1 + i * 2.0) * 14.0 * s;
        cairo_save(cr);
        cairo_translate(cr, ex, ey);
        cairo_scale(cr, s, s);
        cairo_move_to(cr, 14, 0);
        cairo_line_to(cr, -10, -9);
        cairo_line_to(cr, -5, 0);
        cairo_line_to(cr, -10, 9);
        cairo_close_path(cr);
        cairo_set_source_rgba(cr, 1.0, 0.35, 0.55, 0.9);
        cairo_fill(cr);
        cairo_set_source_rgba(cr, 1.0, 0.8, 0.9, 0.5);
        cairo_arc(cr, 1, 0, 3.0, 0, 2.0 * M_PI);
        cairo_fill(cr);
        cairo_restore(cr);
    }

    /* Player ship */
    double ship_x = w * 0.27 + sin(t * 1.15) * 0.018 * w;
    double ship_y = h * 0.58 + sin(t * 2.05) * 0.022 * h;
    double ship_scale = 1.35 * s;
    /* Engine trail */
    cairo_pattern_t *trail = cairo_pattern_create_linear(ship_x - 120 * s, ship_y,
                                                        ship_x - 12 * s, ship_y);
    color_stop(trail, 0.0, 0x00d4ff, 0.0);
    color_stop(trail, 0.45, 0x38bdf8, 0.28);
    color_stop(trail, 1.0, 0xffc857, 0.85);
    cairo_set_source(cr, trail);
    cairo_new_path(cr);
    double flicker = 0.85 + 0.15 * sin(t * 26.0);
    cairo_move_to(cr, ship_x - 10 * s, ship_y - 7 * s);
    cairo_line_to(cr, ship_x - (72.0 * flicker) * s, ship_y);
    cairo_line_to(cr, ship_x - 10 * s, ship_y + 7 * s);
    cairo_close_path(cr);
    cairo_fill(cr);
    cairo_pattern_destroy(trail);

    /* Ship shield ring */
    cairo_set_line_width(cr, 1.6 * s);
    cairo_set_source_rgba(cr, 0.45, 0.9, 1.0, 0.30 + 0.12 * sin(t * 3.0));
    cairo_arc(cr, ship_x, ship_y, 34 * s, 0, 2.0 * M_PI);
    cairo_stroke(cr);

    cairo_save(cr);
    cairo_translate(cr, ship_x, ship_y);
    cairo_scale(cr, ship_scale, ship_scale);
    cairo_new_path(cr);
    cairo_move_to(cr, 30, 0);
    cairo_line_to(cr, -6, -15);
    cairo_line_to(cr, -16, -8);
    cairo_line_to(cr, -9, 0);
    cairo_line_to(cr, -16, 8);
    cairo_line_to(cr, -6, 15);
    cairo_close_path(cr);
    cairo_pattern_t *ship_grad = cairo_pattern_create_linear(-18, -14, 30, 14);
    color_stop(ship_grad, 0.0, 0x7dd3fc, 1.0);
    color_stop(ship_grad, 0.45, 0xf8fafc, 1.0);
    color_stop(ship_grad, 1.0, 0x38bdf8, 1.0);
    cairo_set_source(cr, ship_grad);
    cairo_fill_preserve(cr);
    cairo_pattern_destroy(ship_grad);
    cairo_set_source_rgba(cr, 0.05, 0.12, 0.25, 0.6);
    cairo_set_line_width(cr, 1.4);
    cairo_stroke(cr);
    /* Cockpit */
    cairo_set_source_rgba(cr, 0xff, 0xff, 0xff, 0.95);
    cairo_arc(cr, 6, 0, 4.2, 0, 2.0 * M_PI);
    cairo_fill(cr);
    cairo_set_source_rgba(cr, 0x38, 0xbd, 0xf8, 1.0);
    cairo_arc(cr, 6, 0, 2.4, 0, 2.0 * M_PI);
    cairo_fill(cr);
    cairo_restore(cr);

    /* Plasma bolts */
    for (int i = 0; i < 4; i++) {
        double period = 0.95;
        double phase = fmod(t + i * period * 0.25, period) / period;
        double bx = ship_x + 30 * s + phase * (w - ship_x);
        double by = ship_y + phase * (h * 0.58 - ship_y) * 0.35;
        double alpha = sin(phase * M_PI);
        if (alpha <= 0.02) continue;
        cairo_pattern_t *bolt = cairo_pattern_create_radial(bx, by, 0, bx, by, 16 * s);
        color_stop(bolt, 0.0, 0xffffff, alpha);
        color_stop(bolt, 0.35, 0x7df9ff, alpha * 0.9);
        color_stop(bolt, 1.0, 0x00d4ff, 0.0);
        cairo_set_source(cr, bolt);
        cairo_arc(cr, bx, by, 16 * s, 0, 2.0 * M_PI);
        cairo_fill(cr);
        cairo_pattern_destroy(bolt);
        cairo_set_source_rgba(cr, 1, 1, 1, alpha);
        cairo_rectangle(cr, bx - 14 * s, by - 1.8 * s, 28 * s, 3.6 * s);
        cairo_fill(cr);
    }

    /* HUD panels */
    double pad = 16.0 * s;
    double hud_w = 150.0 * s, hud_h = 46.0 * s;
    rounded_rectangle(cr, pad, pad, hud_w, hud_h, 10 * s);
    cairo_set_source_rgba(cr, 0.03, 0.06, 0.14, 0.55);
    cairo_fill_preserve(cr);
    cairo_set_source_rgba(cr, 0.55, 0.85, 1.0, 0.25);
    cairo_set_line_width(cr, 1.0 * s);
    cairo_stroke(cr);
    draw_text_label(cr, "SCORE", pad + 12 * s, pad + 17 * s, 8.5 * s, 0x7dd3fc, 1.0, true);
    char score_text[32];
    int score = 42810 + (int)(t * 137.0);
    snprintf(score_text, sizeof(score_text), "%06d", score);
    draw_text_label(cr, score_text, pad + 12 * s, pad + 37 * s, 16 * s, 0xffffff, 1.0, false);

    double hull_w = 160.0 * s, hull_h = 46.0 * s;
    double hull_x = w - pad - hull_w;
    rounded_rectangle(cr, hull_x, pad, hull_w, hull_h, 10 * s);
    cairo_set_source_rgba(cr, 0.03, 0.06, 0.14, 0.55);
    cairo_fill_preserve(cr);
    cairo_set_source_rgba(cr, 1.0, 0.55, 0.75, 0.3);
    cairo_set_line_width(cr, 1.0 * s);
    cairo_stroke(cr);
    draw_text_label(cr, "HULL", hull_x + 12 * s, pad + 17 * s, 8.5 * s, 0xff9ecb, 1.0, true);
    rounded_rectangle(cr, hull_x + 12 * s, pad + 25 * s, hull_w - 24 * s, 7 * s, 3.5 * s);
    cairo_set_source_rgba(cr, 1, 1, 1, 0.12);
    cairo_fill(cr);
    rounded_rectangle(cr, hull_x + 12 * s, pad + 25 * s,
                      (hull_w - 24 * s) * (0.86 + 0.06 * sin(t * 1.7)), 7 * s, 3.5 * s);
    cairo_pattern_t *hull_fill = cairo_pattern_create_linear(hull_x, 0, hull_x + hull_w, 0);
    color_stop(hull_fill, 0.0, 0x22d3ee, 1.0);
    color_stop(hull_fill, 1.0, 0x34d399, 1.0);
    cairo_set_source(cr, hull_fill);
    cairo_fill(cr);
    cairo_pattern_destroy(hull_fill);

    draw_text_label(cr, "WAVE 04", pad + 4 * s, h - pad, 10.5 * s, 0x93c5fd, 0.85, true);
    char fps_text[32];
    snprintf(fps_text, sizeof(fps_text), "VULKAN  ·  %03d FPS", 60);
    cairo_text_extents_t ext;
    cairo_select_font_face(cr, "MonoLisa", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
    cairo_set_font_size(cr, 9.5 * s);
    cairo_text_extents(cr, fps_text, &ext);
    draw_text_label(cr, fps_text, w - pad - ext.width - 4 * s, h - pad, 9.5 * s, 0x93c5fd, 0.7, false);

    /* Vignette */
    cairo_pattern_t *vig = cairo_pattern_create_radial(
        cx, cy, fmin(w, h) * 0.32, cx, cy, hypot(w, h) * 0.62);
    color_stop(vig, 0.0, 0x000000, 0.0);
    color_stop(vig, 1.0, 0x000000, 0.45);
    cairo_set_source(cr, vig);
    cairo_paint(cr);
    cairo_pattern_destroy(vig);
}

/* ------------------------------------------------------------------------- */
/* Media player scene                                                        */
/* ------------------------------------------------------------------------- */

static void draw_media(cairo_t *cr, int width, int height, double t) {
    double w = width, h = height;
    double s = fmin(h / 380.0, w / 600.0);
    double pad = 22.0 * s;

    /* Window chrome background */
    cairo_pattern_t *bg = cairo_pattern_create_linear(0, 0, w, h);
    color_stop(bg, 0.0, 0x0a0f20, 1.0);
    color_stop(bg, 0.55, 0x101731, 1.0);
    color_stop(bg, 1.0, 0x180f2d, 1.0);
    cairo_set_source(cr, bg);
    cairo_paint(cr);
    cairo_pattern_destroy(bg);

    /* Soft color wash */
    cairo_pattern_t *wash = cairo_pattern_create_radial(
        w * 0.2, h * 0.15, 0, w * 0.2, h * 0.15, w * 0.7);
    color_stop(wash, 0.0, 0xff3d9a, 0.16);
    color_stop(wash, 1.0, 0xff3d9a, 0.0);
    cairo_set_source(cr, wash);
    cairo_paint(cr);
    cairo_pattern_destroy(wash);
    cairo_pattern_t *wash2 = cairo_pattern_create_radial(
        w * 0.92, h * 0.92, 0, w * 0.92, h * 0.92, w * 0.62);
    color_stop(wash2, 0.0, 0x00d4ff, 0.16);
    color_stop(wash2, 1.0, 0x00d4ff, 0.0);
    cairo_set_source(cr, wash2);
    cairo_paint(cr);
    cairo_pattern_destroy(wash2);

    /* Header */
    draw_text_label(cr, "NOW PLAYING", pad, pad + 14 * s, 10 * s, 0x93c5fd, 0.9, true);
    cairo_set_line_width(cr, 1.5 * s);
    cairo_set_source_rgba(cr, 0.58, 0.77, 0.99, 0.3);
    cairo_move_to(cr, pad + 100 * s, pad + 11 * s);
    cairo_line_to(cr, w - pad, pad + 11 * s);
    cairo_stroke(cr);

    /* Album art */
    double art_size = fmin(h - pad * 2 - 150 * s, w * 0.34);
    if (art_size < 80 * s) art_size = 80 * s;
    double art_x = pad;
    double art_y = pad + 36 * s;
    /* Shadow */
    rounded_rectangle(cr, art_x + 3 * s, art_y + 5 * s, art_size, art_size, 16 * s);
    cairo_set_source_rgba(cr, 0, 0, 0, 0.45);
    cairo_fill(cr);
    rounded_rectangle(cr, art_x, art_y, art_size, art_size, 16 * s);
    cairo_pattern_t *art = cairo_pattern_create_linear(art_x, art_y, art_x + art_size, art_y + art_size);
    color_stop(art, 0.0, 0xff3d9a, 1.0);
    color_stop(art, 0.45, 0x8b5cf6, 1.0);
    color_stop(art, 0.78, 0x2563eb, 1.0);
    color_stop(art, 1.0, 0x06b6d4, 1.0);
    cairo_set_source(cr, art);
    cairo_fill_preserve(cr);
    cairo_pattern_destroy(art);
    cairo_save(cr);
    rounded_rectangle(cr, art_x, art_y, art_size, art_size, 16 * s);
    cairo_clip(cr);
    /* Flowing curves inside album art */
    for (int i = 0; i < 5; i++) {
        double offset = i * 0.14 * art_size;
        cairo_new_path(cr);
        for (int k = 0; k <= 40; k++) {
            double u = k / 40.0;
            double x = art_x - 10 * s + u * (art_size + 20 * s);
            double y = art_y + art_size * (0.32 + i * 0.14)
                     + sin(u * M_PI * 2.0 + t * 0.6 + i * 0.9) * art_size * 0.075;
            if (k == 0) cairo_move_to(cr, x, y);
            else cairo_line_to(cr, x, y);
        }
        cairo_set_line_width(cr, (1.6 + (i % 2) * 1.2) * s);
        cairo_set_source_rgba(cr, 1, 1, 1, 0.20 + 0.10 * sin(t * 0.8 + i));
        cairo_stroke(cr);
        (void)offset;
    }
    /* Vinyl-like rings */
    double disc_cx = art_x + art_size * 0.70;
    double disc_cy = art_y + art_size * 0.32;
    for (int i = 0; i < 3; i++) {
        cairo_set_line_width(cr, 1.3 * s);
        cairo_set_source_rgba(cr, 1, 1, 1, 0.22 - i * 0.05);
        cairo_arc(cr, disc_cx, disc_cy, art_size * (0.10 + i * 0.06), 0, 2.0 * M_PI);
        cairo_stroke(cr);
    }
    cairo_set_source_rgba(cr, 1, 1, 1, 0.85);
    cairo_arc(cr, disc_cx, disc_cy, art_size * 0.035, 0, 2.0 * M_PI);
    cairo_fill(cr);
    cairo_restore(cr);
    /* Glass edge on album art */
    rounded_rectangle(cr, art_x, art_y, art_size, art_size, 16 * s);
    cairo_set_source_rgba(cr, 1, 1, 1, 0.25);
    cairo_set_line_width(cr, 1.2 * s);
    cairo_stroke(cr);

    /* Track info to the right of art */
    double info_x = art_x + art_size + 22 * s;
    double info_w = w - pad - info_x;
    (void)info_w;
    draw_text_label(cr, "FLOW STATE", info_x, art_y + 36 * s, 26 * s, 0xffffff, 1.0, true);
    draw_text_label(cr, "Aqueous · Compositor Sessions", info_x, art_y + 58 * s,
                    12 * s, 0xa5b4fc, 0.9, false);
    /* Small badges */
    double badge_y = art_y + 74 * s;
    const char *badges[] = { "96 kHz", "24-bit", "VULKAN" };
    double badge_x = info_x;
    for (int i = 0; i < 3; i++) {
        cairo_select_font_face(cr, "MonoLisa", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
        cairo_set_font_size(cr, 9.5 * s);
        cairo_text_extents_t ext;
        cairo_text_extents(cr, badges[i], &ext);
        double bw = ext.width + 16 * s;
        rounded_rectangle(cr, badge_x, badge_y, bw, 21 * s, 6 * s);
        cairo_set_source_rgba(cr, 1, 1, 1, 0.08);
        cairo_fill_preserve(cr);
        cairo_set_source_rgba(cr, 0.7, 0.8, 1.0, 0.22);
        cairo_set_line_width(cr, 1.0 * s);
        cairo_stroke(cr);
        draw_text_label(cr, badges[i], badge_x + 8 * s, badge_y + 14 * s,
                        9.5 * s, 0xc7d2fe, 0.92, false);
        badge_x += bw + 7 * s;
    }

    /* Progress bar below art and info */
    double prog_y = art_y + art_size + 30 * s;
    double prog_x = pad;
    double prog_w = w - pad * 2;
    double progress = 0.36 + 0.04 * (0.5 + 0.5 * sin(t * 0.25));
    rounded_rectangle(cr, prog_x, prog_y, prog_w, 5.5 * s, 2.75 * s);
    cairo_set_source_rgba(cr, 1, 1, 1, 0.12);
    cairo_fill(cr);
    rounded_rectangle(cr, prog_x, prog_y, prog_w * progress, 5.5 * s, 2.75 * s);
    cairo_pattern_t *prog = cairo_pattern_create_linear(prog_x, 0, prog_x + prog_w, 0);
    color_stop(prog, 0.0, 0x22d3ee, 1.0);
    color_stop(prog, 0.55, 0x818cf8, 1.0);
    color_stop(prog, 1.0, 0xf472b6, 1.0);
    cairo_set_source(cr, prog);
    cairo_fill(cr);
    cairo_pattern_destroy(prog);
    cairo_set_source_rgba(cr, 1, 1, 1, 0.95);
    cairo_arc(cr, prog_x + prog_w * progress, prog_y + 2.75 * s, 5.5 * s, 0, 2.0 * M_PI);
    cairo_fill(cr);
    draw_text_label(cr, "1:24", prog_x, prog_y + 22 * s, 10 * s, 0xa5b4fc, 0.85, false);
    cairo_text_extents_t time_ext;
    cairo_select_font_face(cr, "MonoLisa", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
    cairo_set_font_size(cr, 10 * s);
    cairo_text_extents(cr, "3:48", &time_ext);
    draw_text_label(cr, "3:48", prog_x + prog_w - time_ext.width, prog_y + 22 * s,
                    10 * s, 0xa5b4fc, 0.85, false);

    /* Controls */
    double ctrl_y = h - pad - 26 * s;
    double ctrl_cx = pad + 100 * s;
    double btn_r = 15 * s;
    /* Previous */
    double prev_x = ctrl_cx - 84 * s;
    rounded_rectangle(cr, prev_x - btn_r, ctrl_y - btn_r, btn_r * 2, btn_r * 2, btn_r);
    cairo_set_source_rgba(cr, 1, 1, 1, 0.10);
    cairo_fill(cr);
    cairo_set_source_rgba(cr, 0.85, 0.9, 1.0, 0.9);
    cairo_move_to(cr, prev_x - 5 * s, ctrl_y - 7 * s);
    cairo_line_to(cr, prev_x + 5 * s, ctrl_y);
    cairo_line_to(cr, prev_x - 5 * s, ctrl_y + 7 * s);
    cairo_close_path(cr);
    cairo_fill(cr);
    cairo_rectangle(cr, prev_x - 8 * s, ctrl_y - 7 * s, 3 * s, 14 * s);
    cairo_fill(cr);
    /* Play button */
    double play_r = 22 * s;
    cairo_arc(cr, ctrl_cx, ctrl_y, play_r, 0, 2.0 * M_PI);
    cairo_pattern_t *play_grad = cairo_pattern_create_linear(
        ctrl_cx - play_r, ctrl_y - play_r, ctrl_cx + play_r, ctrl_y + play_r);
    color_stop(play_grad, 0.0, 0x22d3ee, 1.0);
    color_stop(play_grad, 0.5, 0x818cf8, 1.0);
    color_stop(play_grad, 1.0, 0xf472b6, 1.0);
    cairo_set_source(cr, play_grad);
    cairo_fill(cr);
    cairo_pattern_destroy(play_grad);
    cairo_set_source_rgba(cr, 1, 1, 1, 0.96);
    cairo_move_to(cr, ctrl_cx - 5 * s, ctrl_y - 8 * s);
    cairo_line_to(cr, ctrl_cx + 9 * s, ctrl_y);
    cairo_line_to(cr, ctrl_cx - 5 * s, ctrl_y + 8 * s);
    cairo_close_path(cr);
    cairo_fill(cr);
    /* Next */
    double next_x = ctrl_cx + 84 * s;
    rounded_rectangle(cr, next_x - btn_r, ctrl_y - btn_r, btn_r * 2, btn_r * 2, btn_r);
    cairo_set_source_rgba(cr, 1, 1, 1, 0.10);
    cairo_fill(cr);
    cairo_set_source_rgba(cr, 0.85, 0.9, 1.0, 0.9);
    cairo_move_to(cr, next_x + 5 * s, ctrl_y - 7 * s);
    cairo_line_to(cr, next_x - 5 * s, ctrl_y);
    cairo_line_to(cr, next_x + 5 * s, ctrl_y + 7 * s);
    cairo_close_path(cr);
    cairo_fill(cr);
    cairo_rectangle(cr, next_x + 5 * s, ctrl_y - 7 * s, 3 * s, 14 * s);
    cairo_fill(cr);
    /* Heart */
    double heart_x = pad + 246 * s;
    rounded_rectangle(cr, heart_x - btn_r, ctrl_y - btn_r, btn_r * 2, btn_r * 2, btn_r);
    cairo_set_source_rgba(cr, 1, 1, 1, 0.08);
    cairo_fill(cr);
    cairo_set_source_rgba(cr, 1.0, 0.42, 0.68, 0.85);
    cairo_move_to(cr, heart_x, ctrl_y + 6 * s);
    cairo_curve_to(cr, heart_x - 11 * s, ctrl_y - 2 * s, heart_x - 7 * s, ctrl_y - 9 * s,
                   heart_x, ctrl_y - 3.5 * s);
    cairo_curve_to(cr, heart_x + 7 * s, ctrl_y - 9 * s, heart_x + 11 * s, ctrl_y - 2 * s,
                   heart_x, ctrl_y + 6 * s);
    cairo_fill(cr);

    /* Spectrum bars in the info column */
    int bars = 26;
    double spec_x = info_x;
    double spec_w = w - pad - info_x;
    double spec_baseline = art_y + art_size - 2 * s;
    double max_bar_h = 64 * s;
    double gap = 2.4 * s;
    double bar_w = (spec_w - gap * (bars - 1)) / bars;
    for (int i = 0; i < bars; i++) {
        double center = 1.0 - fabs((i / (double)(bars - 1)) * 2.0 - 1.0) * 0.55;
        double wobble = 0.5 + 0.5 * sin(t * (1.3 + 0.23 * i) + i * 1.9);
        double wobble2 = 0.5 + 0.5 * sin(t * (2.9 + 0.17 * i) + i * 0.77 + 1.1);
        double bar_h = max_bar_h * center * (0.28 + 0.50 * wobble * (0.55 + 0.45 * wobble2));
        double bx = spec_x + i * (bar_w + gap);
        rounded_rectangle(cr, bx, spec_baseline - bar_h, bar_w, bar_h, bar_w / 2.0);
        cairo_pattern_t *bar = cairo_pattern_create_linear(0, spec_baseline - max_bar_h, 0, spec_baseline);
        color_stop(bar, 0.0, 0xf472b6, 0.95);
        color_stop(bar, 0.55, 0x818cf8, 0.95);
        color_stop(bar, 1.0, 0x22d3ee, 0.95);
        cairo_set_source(cr, bar);
        cairo_fill(cr);
        cairo_pattern_destroy(bar);
    }
}

/* ------------------------------------------------------------------------- */
/* XDG window                                                                */
/* ------------------------------------------------------------------------- */

enum scene { SCENE_GAME, SCENE_MEDIA };

struct xdg_window {
    struct wl_surface *surface;
    struct xdg_surface *xdg_surface;
    struct xdg_toplevel *toplevel;
    struct shm_buffer *buffers;
    enum scene scene;
    const char *app_id;
    const char *title;
    int width;
    int height;
    int requested_width;
    int requested_height;
    bool configured;
    double start_time;
};

static void xdg_surface_configure(void *data, struct xdg_surface *xdg_surface, uint32_t serial) {
    struct xdg_window *win = data;
    xdg_surface_ack_configure(xdg_surface, serial);
    if (win->requested_width > 0 && win->requested_height > 0) {
        win->width = win->requested_width;
        win->height = win->requested_height;
    } else if (win->width <= 0) {
        win->width = 640;
        win->height = 400;
    }
    win->configured = true;
}

static const struct xdg_surface_listener xdg_surface_listener = {
    .configure = xdg_surface_configure,
};

static void toplevel_configure(void *data, struct xdg_toplevel *toplevel,
                               int32_t width, int32_t height, struct wl_array *states) {
    (void)toplevel;
    (void)states;
    struct xdg_window *win = data;
    if (width > 0 && height > 0) {
        win->requested_width = width;
        win->requested_height = height;
    }
}

static void toplevel_close(void *data, struct xdg_toplevel *toplevel) {
    (void)data;
    (void)toplevel;
    quit_requested = 1;
}

static const struct xdg_toplevel_listener toplevel_listener = {
    .configure = toplevel_configure,
    .close = toplevel_close,
};

static void wm_ping(void *data, struct xdg_wm_base *base, uint32_t serial) {
    (void)data;
    xdg_wm_base_pong(base, serial);
}

static const struct xdg_wm_base_listener wm_base_listener = {
    .ping = wm_ping,
};

static void registry_global(void *data, struct wl_registry *registry, uint32_t name,
                            const char *interface, uint32_t version) {
    (void)data;
    if (strcmp(interface, wl_compositor_interface.name) == 0) {
        compositor = wl_registry_bind(registry, name, &wl_compositor_interface, version < 4 ? version : 4);
    } else if (strcmp(interface, wl_shm_interface.name) == 0) {
        shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
    } else if (strcmp(interface, xdg_wm_base_interface.name) == 0) {
        wm_base = wl_registry_bind(registry, name, &xdg_wm_base_interface, version < 2 ? version : 2);
        xdg_wm_base_add_listener(wm_base, &wm_base_listener, NULL);
    } else if (strcmp(interface, zwlr_layer_shell_v1_interface.name) == 0) {
        layer_shell = wl_registry_bind(registry, name, &zwlr_layer_shell_v1_interface, version < 4 ? version : 4);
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

static struct shm_buffer *window_acquire_buffer(struct xdg_window *win, int width, int height) {
    for (struct shm_buffer *b = win->buffers; b; b = b->next) {
        if (!b->busy && !b->mismatch && b->width == width && b->height == height) {
            b->busy = true;
            return b;
        }
    }
    struct shm_buffer *b = shm_buffer_create(width, height);
    if (!b) return NULL;
    b->busy = true;
    b->next = win->buffers;
    win->buffers = b;
    return b;
}

static void window_sweep_buffers(struct xdg_window *win, int keep_width, int keep_height) {
    struct shm_buffer **link = &win->buffers;
    while (*link) {
        struct shm_buffer *b = *link;
        if (!b->busy && (b->width != keep_width || b->height != keep_height)) {
            *link = b->next;
            shm_buffer_destroy(b);
        } else {
            link = &b->next;
        }
    }
}

static void window_render(struct xdg_window *win, double now) {
    if (!win->configured || win->width <= 0 || win->height <= 0) return;
    struct shm_buffer *b = window_acquire_buffer(win, win->width, win->height);
    if (!b) return;
    cairo_surface_t *surface = shm_buffer_surface(b);
    cairo_t *cr = cairo_create(surface);
    double elapsed = now - win->start_time;
    if (win->scene == SCENE_GAME) draw_game(cr, b->width, b->height, elapsed);
    else draw_media(cr, b->width, b->height, elapsed);
    cairo_destroy(cr);
    cairo_surface_destroy(surface);
    wl_surface_attach(win->surface, b->buffer, 0, 0);
    wl_surface_damage_buffer(win->surface, 0, 0, b->width, b->height);
    wl_surface_commit(win->surface);
    window_sweep_buffers(win, win->width, win->height);
}

static int run_xdg_window(enum scene scene, const char *app_id, const char *title) {
    struct xdg_window win = {
        .scene = scene,
        .app_id = app_id,
        .title = title,
        .width = 640,
        .height = 400,
        .start_time = now_seconds(),
    };
    win.surface = wl_compositor_create_surface(compositor);
    win.xdg_surface = xdg_wm_base_get_xdg_surface(wm_base, win.surface);
    xdg_surface_add_listener(win.xdg_surface, &xdg_surface_listener, &win);
    win.toplevel = xdg_surface_get_toplevel(win.xdg_surface);
    xdg_toplevel_add_listener(win.toplevel, &toplevel_listener, &win);
    xdg_toplevel_set_app_id(win.toplevel, app_id);
    xdg_toplevel_set_title(win.toplevel, title);
    wl_surface_commit(win.surface);

    /* Wait for the initial configure. */
    while (!win.configured && !quit_requested) {
        if (wl_display_dispatch(display) < 0) break;
    }
    win.start_time = now_seconds();
    while (!quit_requested) {
        struct pollfd pfd = { .fd = wl_display_get_fd(display), .events = POLLIN };
        while (wl_display_prepare_read(display) != 0) {
            if (wl_display_dispatch_pending(display) < 0) goto done;
        }
        wl_display_flush(display);
        int poll_result = poll(&pfd, 1, 90);
        if (poll_result > 0 && (pfd.revents & POLLIN)) {
            if (wl_display_read_events(display) < 0) goto done;
            if (wl_display_dispatch_pending(display) < 0) goto done;
        } else {
            wl_display_cancel_read(display);
            if (poll_result < 0 && errno != EINTR) goto done;
        }
        window_render(&win, now_seconds());
    }
done:
    for (struct shm_buffer *b = win.buffers; b;) {
        struct shm_buffer *next = b->next;
        shm_buffer_destroy(b);
        b = next;
    }
    xdg_toplevel_destroy(win.toplevel);
    xdg_surface_destroy(win.xdg_surface);
    wl_surface_destroy(win.surface);
    return 0;
}

/* ------------------------------------------------------------------------- */

static void print_usage(const char *program) {
    fprintf(stderr, "usage: %s background [wallpaper.png] | game | media\n", program);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        print_usage(argv[0]);
        return 2;
    }
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);

    display = wl_display_connect(NULL);
    if (!display) {
        fprintf(stderr, "demo-client: cannot connect to Wayland display\n");
        return 1;
    }
    struct wl_registry *registry = wl_display_get_registry(display);
    wl_registry_add_listener(registry, &registry_listener, NULL);
    wl_display_roundtrip(display);
    if (!compositor || !shm || !wm_base) {
        fprintf(stderr, "demo-client: required Wayland globals missing\n");
        return 1;
    }
    int result;
    if (strcmp(argv[1], "background") == 0) {
        if (!layer_shell) {
            fprintf(stderr, "demo-client: layer shell unavailable\n");
            return 1;
        }
        const char *wallpaper = argc >= 3 ? argv[2] : getenv("AQUEOUS_DEMO_WALLPAPER");
        result = run_background(wallpaper);
    } else if (strcmp(argv[1], "game") == 0) {
        result = run_xdg_window(SCENE_GAME, "aqueous.demo.game", "Stardrift");
    } else if (strcmp(argv[1], "media") == 0) {
        result = run_xdg_window(SCENE_MEDIA, "aqueous.demo.media", "Now Playing");
    } else {
        print_usage(argv[0]);
        result = 2;
    }
    wl_display_disconnect(display);
    return result;
}
