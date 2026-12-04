// SPDX-License-Identifier: GPL-3.0-only
// Mock-KMS unit test for the cursor-plane-only commit fast path (Aqueous #224,
// wlroots patch 0058). Extracts the production DRM state machine and exercises
// the OK/BUSY/UNSUPPORTED contract, out-fence tracking and convergence with a
// mocked atomic-commit boundary. The request-building in atomic.c and real
// driver EBUSY/VRR timing are covered by the real-DRM tier
// (test-cursor-plane-commit.sh) and the full build.
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wayland-server-core.h>
#include <wlr/util/log.h>
#include "backend/drm/drm.h"
#include "backend/drm/iface.h"
#include "backend/drm/properties.h"

const struct wlr_drm_interface atomic_iface = {0};
const struct wlr_drm_interface legacy_iface = {0};

static struct wlr_drm_connector *get_drm_connector_from_output(struct wlr_output *output) {
    struct wlr_drm_connector *conn = wl_container_of(output, conn, output);
    return conn;
}

// Controlled atomic-commit boundary.
static int probe_result = 1, commit_result = 1, commit_errno;
static int probe_calls, atomic_calls, move_calls, move_errno;
static int signal_fd = -1;
bool drm_atomic_cursor_plane_commit(struct wlr_drm_connector *conn,
        bool test_only, int *out_fence_fd) {
    (void)conn;
    if (test_only) {
        probe_calls++;
        if (!probe_result) { errno = EINVAL; return false; }
        return true;
    }
    atomic_calls++;
    if (!commit_result) { errno = commit_errno; return false; }
    if (out_fence_fd != NULL) {
        int p[2];
        assert(pipe(p) == 0);
        if (signal_fd >= 0) close(signal_fd);
        signal_fd = p[1];
        *out_fence_fd = p[0];
    }
    return true;
}
int drmModeMoveCursor(int fd, uint32_t crtc, int x, int y) {
    (void)fd; (void)crtc; (void)x; (void)y;
    move_calls++;
    if (move_errno) { errno = move_errno; return -1; }
    return 0;
}

static enum wlr_output_cursor_commit_result drm_connector_cursor_plane_commit(struct wlr_drm_connector *conn);

#include "cursor-plane-commit-functions.h"

static void signal_fence(struct wl_event_loop *loop) {
    assert(signal_fd >= 0);
    assert(write(signal_fd, "x", 1) == 1);
    wl_event_loop_dispatch(loop, 0);
}

static struct wlr_drm_connector *new_conn(struct wlr_drm_backend *drm,
        struct wlr_drm_crtc *crtc) {
    struct wlr_drm_connector *conn = calloc(1, sizeof(*conn));
    assert(conn);
    conn->backend = drm;
    conn->crtc = crtc;
    conn->cursor_fence_fd = -1;
    conn->cursor_enabled = true;
    conn->cursor_width = conn->cursor_height = 24;
    conn->cursor_x = conn->cursor_y = 100;
    conn->output.width = 1920;
    conn->output.height = 1080;
    return conn;
}

int main(void) {
    wlr_log_init(WLR_SILENT, NULL);
    struct wl_event_loop *loop = wl_event_loop_create();
    assert(loop);
    struct wlr_session session = {.active = true, .event_loop = loop};
    struct wlr_drm_backend drm = {
        .session = &session, .iface = &atomic_iface,
        .cursor_plane_commit_enabled = true,
    };
    struct wlr_drm_plane cursor = {.id = 50};
    struct wlr_drm_crtc crtc = {.id = 13, .cursor = &cursor};
    crtc.props.out_fence_ptr = 7;

    // 1. Kill switch and missing prerequisites -> UNSUPPORTED, no KMS call.
    struct wlr_drm_connector *conn = new_conn(&drm, &crtc);
    drm.cursor_plane_commit_enabled = false;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_UNSUPPORTED);
    drm.cursor_plane_commit_enabled = true;
    conn->cursor_enabled = false;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_UNSUPPORTED);
    conn->cursor_enabled = true;
    conn->crtc = NULL;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_UNSUPPORTED);
    conn->crtc = &crtc;
    assert(atomic_calls == 0 && probe_calls == 0);

    // 2. A full commit is imminent/in flight -> OK without a cursor commit.
    conn->output.needs_frame = true;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_OK);
    conn->output.needs_frame = false;
    conn->pending_page_flip = (struct wlr_drm_page_flip *)1;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_OK);
    conn->pending_page_flip = NULL;
    assert(atomic_calls == 0);

    // 3. Probe failure is sticky and logged once.
    probe_result = 0;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_UNSUPPORTED);
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_UNSUPPORTED);
    assert(probe_calls == 1 && atomic_calls == 0);
    probe_result = 1;
    free(conn);

    // 4. Successful commit installs an out-fence and snapshots the position.
    conn = new_conn(&drm, &crtc);
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_OK);
    assert(probe_calls == 2 && atomic_calls == 1);
    assert(conn->cursor_fence_fd >= 0 && conn->cursor_fence_source != NULL);
    assert(conn->cursor_committed_x == 100 && conn->cursor_committed_visible);

    // 5. A move while the fence is in flight -> BUSY, never a second commit and
    //    never a fallback (the stored position is carried by convergence).
    conn->cursor_x = 200;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_BUSY);
    assert(atomic_calls == 1);
    drm_connector_cursor_plane_converge(conn); // fence still in flight: no-op
    assert(atomic_calls == 1);

    // 6. Fence signals -> callback cleans up and converges the stored move.
    signal_fence(loop);
    assert(atomic_calls == 2 && conn->cursor_committed_x == 200);
    assert(conn->cursor_fence_fd >= 0); // a fresh fence for the converged commit
    // 7. No further delta -> convergence is a no-op and the fence is reaped.
    signal_fence(loop);
    assert(atomic_calls == 2 && conn->cursor_fence_fd == -1 && conn->cursor_fence_source == NULL);

    // 8. Transient EBUSY keeps the fast path alive; other errors disable it.
    commit_result = 0; commit_errno = EBUSY;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_BUSY);
    commit_result = 1;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_OK);
    signal_fence(loop);
    commit_result = 0; commit_errno = EINVAL;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_UNSUPPORTED);
    commit_result = 1;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_UNSUPPORTED);
    assert(!conn->cursor_plane_commit_supported);
    free(conn);

    // 9. Legacy DRM uses the immediate move ioctl only for a shown cursor.
    drm.iface = &legacy_iface;
    conn = new_conn(&drm, &crtc);
    conn->cursor_committed_visible = true;
    int atomic_before = atomic_calls;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_OK);
    assert(move_calls == 1 && atomic_calls == atomic_before);
    conn->cursor_committed_visible = false;
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_UNSUPPORTED);
    conn->cursor_committed_visible = true;
    conn->cursor_x = -1000; // off-screen: visibility transition needs full commit
    assert(drm_connector_commit_cursor_plane(&conn->output) == WLR_OUTPUT_CURSOR_COMMIT_UNSUPPORTED);
    free(conn);

    wl_event_loop_destroy(loop);
    if (signal_fd >= 0) close(signal_fd);
    puts("PASS cursor-plane: unsupported guards, imminent-commit OK, sticky probe, out-fence tracking");
    puts("PASS cursor-plane: BUSY never falls back, fence-signal convergence, EBUSY vs fatal errors, legacy ioctl");
    return 0;
}