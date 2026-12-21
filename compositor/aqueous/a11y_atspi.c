// SPDX-License-Identifier: GPL-3.0-only
#define _POSIX_C_SOURCE 200809L
#include "a11y_atspi.h"

#include <errno.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <time.h>
#include <systemd/sd-bus.h>

#define AQ_REGISTRY_NAME "org.a11y.atspi.Registry"
#define AQ_REGISTRY_ROOT "/org/a11y/atspi/accessible/root"
#define AQ_NULL_PATH "/org/a11y/atspi/null"
#define AQ_ACCESSIBLE_IFACE "org.a11y.atspi.Accessible"
#define AQ_COMPONENT_IFACE "org.a11y.atspi.Component"
#define AQ_DBUS_NAME "org.freedesktop.DBus"
#define AQ_DBUS_PATH "/org/freedesktop/DBus"
#define AQ_BUS_NAME "org.a11y.Bus"
#define AQ_BUS_PATH "/org/a11y/bus"
#define AQ_BUS_IFACE "org.a11y.Bus"
#define AQ_PROPERTIES_IFACE "org.freedesktop.DBus.Properties"

#define AQ_CALL_TIMEOUT_USEC 250000
#define AQ_CONNECT_TIMEOUT_MS 5000
#define AQ_ENUMERATION_TIMEOUT_MS 15000
#define AQ_REFRESH_INTERVAL_MS 5000
#define AQ_MAX_RETRIES 8

#define AQ_ROLE_DIALOG 16
#define AQ_ROLE_FRAME 23
#define AQ_ROLE_INTERNAL_FRAME 28
#define AQ_ROLE_WINDOW 69

typedef enum {
    AQ_MODE_SESSION,
    AQ_MODE_ENUMERATING,
    AQ_MODE_RETRY,
    AQ_MODE_IDLE,
} AqMode;

typedef enum {
    AQ_STAGE_ROLE,
    AQ_STAGE_ROLE_NAME,
    AQ_STAGE_NAME,
    AQ_STAGE_APP_ID,
    AQ_STAGE_EXTENTS,
    AQ_STAGE_CHILDREN,
    AQ_STAGE_DONE,
} AqNodeStage;

typedef enum {
    AQ_CALL_GET_ADDRESS,
    AQ_CALL_ROOT_CHILDREN,
    AQ_CALL_PID,
    AQ_CALL_ROLE,
    AQ_CALL_ROLE_NAME,
    AQ_CALL_NAME,
    AQ_CALL_APP_ID,
    AQ_CALL_EXTENTS,
    AQ_CALL_CHILDREN,
} AqCallKind;

typedef struct {
    AqA11yAtSpiCandidate candidate;
    size_t depth;
    AqNodeStage stage;
    bool root;
    bool toplevel;
    bool traverse;
    bool role_unknown;
} AqNode;

typedef struct {
    AqA11yAtSpiApplication public;
    AqNode nodes[AQ_ATSPI_MAX_NODES_PER_APP];
    size_t node_count;
    size_t current_node;
    bool pid_done;
    bool done;
} AqApp;

typedef struct {
    sd_bus_slot *slot;
    AqCallKind kind;
    int app_index;
    int node_index;
    uint64_t generation;
    bool active;
    bool done;
} AqCall;

struct AqA11yAtSpi {
    sd_bus *bus;
    sd_bus_slot *name_match;
    AqCall call;
    AqA11yAtSpiCallbacks callbacks;

    char session_address[AQ_ATSPI_MAX_ADDRESS];
    char atspi_address[AQ_ATSPI_MAX_ADDRESS];
    char discovered_address[AQ_ATSPI_MAX_ADDRESS];
    bool has_session_address;
    bool has_atspi_address;
    bool direct_atspi;

    AqMode mode;
    bool started;
    bool need_root;
    bool root_done;
    bool enumeration_complete;
    bool retry_requested;
    bool refresh_requested;
    bool refresh_again;
    bool address_call_started;
    bool address_ready;
    bool disconnected_notified;
    bool name_match_failed;
    uint64_t generation;
    uint64_t enumeration_generation;
    unsigned retry_count;

    /* Keep the last emitted names available while a root reload is in flight. */
    char tracked_names[AQ_ATSPI_MAX_APPS][AQ_ATSPI_MAX_BUS_NAME];
    size_t tracked_name_count;

    AqApp apps[AQ_ATSPI_MAX_APPS];
    size_t app_count;
    size_t current_app;
    AqA11yAtSpiSnapshot snapshot;

    uint64_t retry_at;
    uint64_t refresh_at;
    uint64_t enumeration_deadline;
    uint64_t connect_deadline;
};

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) < 0) return 0;
    return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;
}

static uint64_t deadline_after(uint64_t delay_ms) {
    uint64_t now = monotonic_ms();
    if (UINT64_MAX - now < delay_ms) return UINT64_MAX;
    return now + delay_ms;
}

static int copy_string(char *destination, size_t capacity, const char *source) {
    size_t length;
    if (!destination || capacity == 0 || !source) return -EINVAL;
    length = strlen(source);
    if (length >= capacity) return -EMSGSIZE;
    memcpy(destination, source, length + 1);
    return 0;
}

static bool role_is_toplevel(uint32_t role) {
    return role == AQ_ROLE_FRAME || role == AQ_ROLE_WINDOW ||
        role == AQ_ROLE_DIALOG || role == AQ_ROLE_INTERNAL_FRAME;
}

static uint32_t role_from_name(const char *name) {
    if (!name || !name[0] || strcmp(name, "unknown") == 0 || strcmp(name, "invalid") == 0) return 0;
    if (strcmp(name, "frame") == 0) return AQ_ROLE_FRAME;
    if (strcmp(name, "window") == 0) return AQ_ROLE_WINDOW;
    if (strcmp(name, "dialog") == 0) return AQ_ROLE_DIALOG;
    if (strcmp(name, "internal-frame") == 0 || strcmp(name, "internal_frame") == 0 ||
        strcmp(name, "internal frame") == 0) return AQ_ROLE_INTERNAL_FRAME;
    if (strcmp(name, "application") == 0) return 75;
    if (strcmp(name, "panel") == 0) return 39;
    return 0;
}

static void notify_disconnected(AqA11yAtSpi *t) {
    if (t->disconnected_notified) return;
    t->disconnected_notified = true;
    if (t->callbacks.disconnected) t->callbacks.disconnected(t->callbacks.user);
}

static void cancel_call(AqA11yAtSpi *t) {
    sd_bus_slot *slot = t->call.slot;
    t->call.slot = NULL;
    t->call.active = false;
    t->call.done = false;
    t->generation += 1;
    if (slot) sd_bus_slot_unref(slot);
}

static void schedule_refresh(AqA11yAtSpi *t) {
    t->refresh_requested = true;
    t->refresh_again = true;
    if (t->mode != AQ_MODE_ENUMERATING && t->mode != AQ_MODE_IDLE) return;

    /* Invalidate the old walk before cancelling its only async slot. */
    cancel_call(t);
    t->mode = AQ_MODE_IDLE;
    t->need_root = true;
    t->root_done = false;
    t->enumeration_deadline = 0;
    t->refresh_at = monotonic_ms();
}

static void close_bus(AqA11yAtSpi *t) {
    cancel_call(t);
    if (t->name_match) {
        sd_bus_slot_unref(t->name_match);
        t->name_match = NULL;
    }
    if (t->bus) {
        sd_bus_close(t->bus);
        sd_bus_unref(t->bus);
        t->bus = NULL;
    }
}

static int open_bus(const char *address, sd_bus **result) {
    sd_bus *bus = NULL;
    int r = sd_bus_new(&bus);
    if (r < 0) return r;
    r = sd_bus_set_address(bus, address);
    if (r >= 0) r = sd_bus_set_bus_client(bus, 1);
    if (r >= 0) r = sd_bus_set_method_call_timeout(bus, AQ_CALL_TIMEOUT_USEC);
    if (r >= 0) r = sd_bus_start(bus);
    if (r < 0) {
        sd_bus_unref(bus);
        return r;
    }
    *result = bus;
    return 0;
}

static int on_call_reply(sd_bus_message *m, void *userdata, sd_bus_error *error);
static int on_name_owner_changed(sd_bus_message *m, void *userdata, sd_bus_error *error);
static int on_name_match_installed(sd_bus_message *m, void *userdata, sd_bus_error *error);

static int start_call(AqA11yAtSpi *t, AqCallKind kind, int app_index, int node_index,
        const char *destination, const char *path, const char *interface_name,
        const char *member, const char *types, ...) {
    sd_bus_message *message = NULL;
    int r;
    if (!t || !t->bus || t->call.active) return -EBUSY;
    r = sd_bus_message_new_method_call(t->bus, &message, destination, path, interface_name, member);
    if (r >= 0 && types) {
        va_list ap;
        va_start(ap, types);
        r = sd_bus_message_appendv(message, types, ap);
        va_end(ap);
    }
    if (r < 0) {
        if (message) sd_bus_message_unref(message);
        return r;
    }

    t->call.kind = kind;
    t->call.app_index = app_index;
    t->call.node_index = node_index;
    t->call.generation = t->generation;
    t->call.active = true;
    t->call.done = false;
    r = sd_bus_call_async(t->bus, &t->call.slot, message, on_call_reply, t, AQ_CALL_TIMEOUT_USEC);
    sd_bus_message_unref(message);
    if (r < 0) {
        if (t->call.slot) sd_bus_slot_unref(t->call.slot);
        t->call.slot = NULL;
        t->call.active = false;
    }
    return r;
}

static void reap_call(AqA11yAtSpi *t) {
    sd_bus_slot *slot;
    if (!t->call.active || !t->call.done) return;
    slot = t->call.slot;
    t->call.slot = NULL;
    t->call.active = false;
    t->call.done = false;
    if (slot) sd_bus_slot_unref(slot);
}

static void request_retry(AqA11yAtSpi *t) {
    t->retry_requested = true;
}

static void begin_retry(AqA11yAtSpi *t) {
    uint64_t delay;
    if (t->call.active) return;
    close_bus(t);
    notify_disconnected(t);
    t->retry_requested = false;
    t->address_ready = false;
    t->address_call_started = false;
    t->need_root = false;
    t->root_done = false;
    t->app_count = 0;
    t->current_app = 0;
    t->mode = AQ_MODE_RETRY;
    t->retry_count += 1;
    if (t->retry_count > AQ_MAX_RETRIES) {
        t->retry_count = 0;
        delay = 30000;
    } else {
        delay = 250;
        for (unsigned i = 1; i < t->retry_count && delay < 5000; i++) delay *= 2;
        if (delay > 5000) delay = 5000;
    }
    t->retry_at = deadline_after(delay);
}

static void init_app(AqA11yAtSpi *t, size_t index, const char *bus_name, const char *root_path) {
    AqApp *app = &t->apps[index];
    AqNode *root;
    memset(app, 0, sizeof(*app));
    if (copy_string(app->public.bus_name, sizeof(app->public.bus_name), bus_name) < 0 ||
        copy_string(app->public.root_path, sizeof(app->public.root_path), root_path) < 0) {
        app->public.complete = false;
        t->enumeration_complete = false;
        return;
    }
    app->public.complete = true;
    app->node_count = 1;
    root = &app->nodes[0];
    memset(root, 0, sizeof(*root));
    root->root = true;
    root->stage = AQ_STAGE_ROLE;
    root->traverse = true;
    if (copy_string(root->candidate.path, sizeof(root->candidate.path), root_path) < 0)
        t->enumeration_complete = false;
}

static void start_enumeration(AqA11yAtSpi *t) {
    cancel_call(t);
    t->enumeration_generation = t->generation;
    t->refresh_requested = false;
    t->refresh_again = false;
    memset(t->apps, 0, sizeof(t->apps));
    t->app_count = 0;
    t->current_app = 0;
    t->need_root = true;
    t->root_done = false;
    t->enumeration_complete = true;
    t->enumeration_deadline = deadline_after(AQ_ENUMERATION_TIMEOUT_MS);
    t->mode = AQ_MODE_ENUMERATING;
}

static int on_name_match_installed(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    AqA11yAtSpi *t = userdata;
    if (!t) return 0;
    if (!m || sd_bus_message_is_method_error(m, NULL) != 0)
        t->name_match_failed = true;
    return 0;
}

static int connect_atspi(AqA11yAtSpi *t, const char *address) {
    int r;
    close_bus(t);
    r = open_bus(address, &t->bus);
    if (r < 0) {
        request_retry(t);
        return r;
    }
    t->name_match_failed = false;
    r = sd_bus_add_match_async(t->bus, &t->name_match,
            "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged'",
            on_name_owner_changed, on_name_match_installed, t);
    if (r < 0) {
        close_bus(t);
        request_retry(t);
        return r;
    }
    t->disconnected_notified = false;
    start_enumeration(t);
    return 0;
}

static int connect_session(AqA11yAtSpi *t) {
    int r;
    if (!t->has_session_address) {
        request_retry(t);
        return -EINVAL;
    }
    close_bus(t);
    r = open_bus(t->session_address, &t->bus);
    if (r < 0) {
        request_retry(t);
        return r;
    }
    t->mode = AQ_MODE_SESSION;
    t->address_call_started = false;
    t->address_ready = false;
    t->connect_deadline = deadline_after(AQ_CONNECT_TIMEOUT_MS);
    t->disconnected_notified = false;
    return 0;
}

static bool is_tracked_name(const AqA11yAtSpi *t, const char *name) {
    if (!name || !name[0]) return false;
    for (size_t i = 0; i < t->tracked_name_count; i++) {
        if (strcmp(name, t->tracked_names[i]) == 0) return true;
    }
    for (size_t i = 0; i < t->app_count && i < AQ_ATSPI_MAX_APPS; i++) {
        if (strcmp(name, t->apps[i].public.bus_name) == 0) return true;
    }
    return false;
}

static void remember_snapshot_names(AqA11yAtSpi *t) {
    t->tracked_name_count = 0;
    for (size_t i = 0; i < t->app_count && i < AQ_ATSPI_MAX_APPS; i++) {
        const char *name = t->apps[i].public.bus_name;
        if (!name[0] || t->tracked_name_count >= AQ_ATSPI_MAX_APPS) continue;
        if (copy_string(t->tracked_names[t->tracked_name_count],
                sizeof(t->tracked_names[t->tracked_name_count]), name) < 0) {
            t->enumeration_complete = false;
            continue;
        }
        t->tracked_name_count += 1;
    }
}

static void emit_snapshot(AqA11yAtSpi *t) {
    if (t->mode != AQ_MODE_ENUMERATING) return;
    if (t->enumeration_generation != t->generation ||
        t->refresh_requested || t->refresh_again) {
        schedule_refresh(t);
        return;
    }

    size_t count = 0;
    memset(&t->snapshot, 0, sizeof(t->snapshot));
    for (size_t i = 0; i < t->app_count && count < AQ_ATSPI_MAX_APPS; i++) {
        if (!t->apps[i].public.complete) t->enumeration_complete = false;
        t->snapshot.apps[count++] = t->apps[i].public;
    }
    t->snapshot.app_count = count;
    remember_snapshot_names(t);
    t->snapshot.complete = t->enumeration_complete;
    t->disconnected_notified = false;
    t->mode = AQ_MODE_IDLE;
    t->need_root = false;
    t->root_done = true;
    t->enumeration_deadline = 0;
    t->retry_count = 0;
    t->refresh_at = deadline_after(AQ_REFRESH_INTERVAL_MS);
    if (t->callbacks.snapshot) t->callbacks.snapshot(t->callbacks.user, &t->snapshot);
}

static void add_candidate(AqApp *app, AqNode *node) {
    if (app->public.candidate_count >= AQ_ATSPI_MAX_CANDIDATES_PER_APP) {
        app->public.complete = false;
        return;
    }
    app->public.candidates[app->public.candidate_count++] = node->candidate;
}

static int add_node(AqApp *app, size_t parent_index, const char *path) {
    AqNode *parent = &app->nodes[parent_index];
    AqNode *node;
    if (!path || !path[0] || strcmp(path, AQ_NULL_PATH) == 0) return 0;
    if (strlen(path) >= AQ_ATSPI_MAX_PATH) {
        app->public.complete = false;
        return -EMSGSIZE;
    }
    for (size_t i = 0; i < app->node_count; i++) {
        if (strcmp(app->nodes[i].candidate.path, path) == 0) return 0;
    }
    if (app->node_count >= AQ_ATSPI_MAX_NODES_PER_APP) {
        app->public.complete = false;
        return -ENOSPC;
    }
    node = &app->nodes[app->node_count++];
    memset(node, 0, sizeof(*node));
    node->depth = parent->depth + 1;
    node->stage = AQ_STAGE_ROLE;
    node->traverse = true;
    if (copy_string(node->candidate.path, sizeof(node->candidate.path), path) < 0) {
        app->node_count -= 1;
        app->public.complete = false;
        return -EMSGSIZE;
    }
    return 0;
}

static int read_string_variant(sd_bus_message *m, char *destination, size_t capacity,
        bool *present) {
    const char *value = NULL;
    int r = sd_bus_message_enter_container(m, 'v', "s");
    if (r < 0) return r;
    r = sd_bus_message_read(m, "s", &value);
    if (r >= 0) {
        if (!value || copy_string(destination, capacity, value) < 0) {
            *present = false;
            destination[0] = 0;
        } else {
            *present = true;
        }
    }
    int exit_r = sd_bus_message_exit_container(m);
    if (r >= 0) r = exit_r;
    return r;
}

static void finish_unknown_role(AqApp *app, AqNode *node) {
    node->role_unknown = true;
    node->toplevel = false;
    /* The application root is not itself a toplevel candidate. Its role is
     * optional; an unknown descendant role, on the other hand, means the
     * bounded walk may have missed a candidate and must suppress paths. */
    if (!node->root) app->public.complete = false;
    if (node->root) {
        node->stage = AQ_STAGE_APP_ID;
    } else {
        node->traverse = node->depth < AQ_ATSPI_MAX_DEPTH;
        node->stage = AQ_STAGE_CHILDREN;
    }
}

static void after_role(AqApp *app, AqNode *node) {
    (void)app;
    if (node->toplevel) {
        node->stage = AQ_STAGE_NAME;
    } else if (node->root) {
        node->stage = AQ_STAGE_APP_ID;
    } else {
        node->traverse = node->depth < AQ_ATSPI_MAX_DEPTH;
        node->stage = AQ_STAGE_CHILDREN;
    }
}

static void after_app_id(AqApp *app, AqNode *node) {
    (void)app;
    if (node->toplevel) {
        node->stage = AQ_STAGE_EXTENTS;
    } else {
        node->traverse = node->depth < AQ_ATSPI_MAX_DEPTH;
        node->stage = AQ_STAGE_CHILDREN;
    }
}

static int on_name_owner_changed(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    AqA11yAtSpi *t = userdata;
    const char *name = NULL;
    const char *old_owner = NULL;
    const char *new_owner = NULL;
    if (sd_bus_message_read(m, "sss", &name, &old_owner, &new_owner) < 0 ||
        !name || !old_owner || !new_owner) return 1;
    bool tracked = strcmp(name, AQ_REGISTRY_NAME) == 0 ||
        is_tracked_name(t, name) || is_tracked_name(t, old_owner);
    if (tracked) {
        /* Cancel the old walk before notifying the consumer, so its invalidation
         * cannot be followed by a snapshot from the cancelled generation. */
        schedule_refresh(t);
        /* Revoke cached identities when an owner disappears or is replaced.
         * Initial acquisition only schedules discovery. */
        if (new_owner[0] == 0 || old_owner[0] != 0) notify_disconnected(t);
    }
    return 1;
}

static int on_call_reply(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    if (!m) return 0;
    AqA11yAtSpi *t = userdata;
    AqCall *call = &t->call;
    if (!call->active || call->generation != t->generation) return 0;
    /* The callback error out-parameter is not a substitute for inspecting the
     * reply message. In particular, never parse an error body as a value. */
    bool has_error = sd_bus_message_is_method_error(m, NULL) != 0;

    if (call->kind == AQ_CALL_GET_ADDRESS) {
        if (has_error) {
            request_retry(t);
            goto done;
        }
        const char *address = NULL;
        if (sd_bus_message_read(m, "s", &address) < 0 || !address || !address[0] ||
            copy_string(t->discovered_address, sizeof(t->discovered_address), address) < 0) {
            request_retry(t);
            goto done;
        }
        if (copy_string(t->atspi_address, sizeof(t->atspi_address), t->discovered_address) >= 0)
            t->has_atspi_address = true;
        t->address_ready = true;
        t->address_call_started = false;
        goto done;
    }

    if (call->kind == AQ_CALL_ROOT_CHILDREN) {
        if (has_error) {
            request_retry(t);
            goto done;
        }
        t->app_count = 0;
        bool root_invalid = false;
        size_t root_count = 0;
        int r = sd_bus_message_enter_container(m, 'a', "(so)");
        if (r < 0) {
            request_retry(t);
            goto done;
        }
        while (true) {
            const char *bus_name = NULL;
            const char *path = NULL;
            r = sd_bus_message_read(m, "(so)", &bus_name, &path);
            if (r < 0) {
                root_invalid = true;
                break;
            }
            if (r == 0) break;
            root_count += 1;
            if (root_count > AQ_ATSPI_MAX_APPS) {
                root_invalid = true;
                break;
            }
            if (!bus_name || !bus_name[0] || !path || !path[0] || strcmp(path, AQ_NULL_PATH) == 0) {
                root_invalid = true;
                continue;
            }
            if (t->app_count >= AQ_ATSPI_MAX_APPS ||
                strlen(bus_name) >= AQ_ATSPI_MAX_BUS_NAME || strlen(path) >= AQ_ATSPI_MAX_PATH) {
                root_invalid = true;
                continue;
            }
            size_t index = t->app_count++;
            init_app(t, index, bus_name, path);
        }
        sd_bus_message_exit_container(m);
        if (root_invalid) {
            request_retry(t);
            goto done;
        }
        t->need_root = false;
        t->root_done = true;
        t->current_app = 0;
        goto done;
    }

    if (call->app_index < 0 || (size_t)call->app_index >= t->app_count) goto done;
    AqApp *app = &t->apps[call->app_index];

    if (call->kind == AQ_CALL_PID) {
        uint32_t pid = 0;
        if (has_error || sd_bus_message_read(m, "u", &pid) < 0 || pid == 0 || pid > INT32_MAX) {
            app->public.complete = false;
            app->public.pid = 0;
            app->public.has_pid = false;
            app->done = true;
        } else {
            app->public.pid = (int32_t)pid;
            app->public.has_pid = true;
            app->pid_done = true;
        }
        goto done;
    }

    if (call->node_index < 0 || (size_t)call->node_index >= app->node_count) goto done;
    AqNode *node = &app->nodes[call->node_index];

    if (call->kind == AQ_CALL_ROLE) {
        uint32_t role = 0;
        if (has_error || sd_bus_message_read(m, "u", &role) < 0 || role == 0) {
            node->role_unknown = true;
            node->stage = AQ_STAGE_ROLE_NAME;
        } else {
            node->candidate.role = role;
            node->toplevel = role_is_toplevel(role);
            after_role(app, node);
        }
        goto done;
    }

    if (call->kind == AQ_CALL_ROLE_NAME) {
        const char *role_name = NULL;
        if (!has_error && sd_bus_message_read(m, "s", &role_name) >= 0) {
            uint32_t role = role_from_name(role_name);
            if (role != 0) {
                node->candidate.role = role;
                node->toplevel = role_is_toplevel(role);
                node->role_unknown = false;
                after_role(app, node);
                goto done;
            }
        }
        finish_unknown_role(app, node);
        goto done;
    }

    if (call->kind == AQ_CALL_NAME) {
        if (!has_error) {
            bool present = false;
            if (read_string_variant(m, node->candidate.name, sizeof(node->candidate.name), &present) >= 0 && present) {
                node->candidate.has_name = true;
            }
        }
        node->stage = AQ_STAGE_APP_ID;
        goto done;
    }

    if (call->kind == AQ_CALL_APP_ID) {
        if (!has_error) {
            bool present = false;
            if (read_string_variant(m, node->candidate.app_id, sizeof(node->candidate.app_id), &present) >= 0 && present && node->candidate.app_id[0] != 0) {
                node->candidate.has_app_id = true;
                if (node->root) {
                    if (copy_string(app->public.app_id, sizeof(app->public.app_id), node->candidate.app_id) >= 0)
                        app->public.has_app_id = true;
                }
            }
        }
        after_app_id(app, node);
        goto done;
    }

    if (call->kind == AQ_CALL_EXTENTS) {
        int32_t x = 0, y = 0, width = 0, height = 0;
        if (!has_error && sd_bus_message_read(m, "(iiii)", &x, &y, &width, &height) >= 0) {
            node->candidate.has_extents = true;
            node->candidate.x = x;
            node->candidate.y = y;
            node->candidate.width = width;
            node->candidate.height = height;
        }
        add_candidate(app, node);
        node->stage = AQ_STAGE_DONE;
        goto done;
    }

    if (call->kind == AQ_CALL_CHILDREN) {
        if (has_error) {
            /* Keep the application/PID fallback, but withhold every path
             * because this subtree could not be proven complete. */
            app->public.complete = false;
            node->stage = AQ_STAGE_DONE;
            goto done;
        }
        int r = sd_bus_message_enter_container(m, 'a', "(so)");
        if (r < 0) {
            app->public.complete = false;
            node->stage = AQ_STAGE_DONE;
            goto done;
        }
        size_t child_count = 0;
        while (true) {
            const char *child_bus = NULL;
            const char *child_path = NULL;
            r = sd_bus_message_read(m, "(so)", &child_bus, &child_path);
            if (r < 0) {
                app->public.complete = false;
                break;
            }
            if (r == 0) break;
            child_count += 1;
            if (child_count > AQ_ATSPI_MAX_CHILDREN) {
                app->public.complete = false;
                break;
            }
            if (!child_path || !child_path[0]) {
                app->public.complete = false;
                continue;
            }
            if (strcmp(child_path, AQ_NULL_PATH) == 0) continue;
            if (node->depth >= AQ_ATSPI_MAX_DEPTH) {
                app->public.complete = false;
                continue;
            }
            /* A (so) reference can name another process or bus. Never query
             * its path on the application bus and discard child_bus. Keep the
             * app/PID fallback, but honestly mark the unvisited subtree incomplete. */
            if (!child_bus || !child_bus[0] ||
                strcmp(child_bus, app->public.bus_name) != 0) {
                app->public.complete = false;
                continue;
            }
            if (add_node(app, (size_t)call->node_index, child_path) < 0)
                app->public.complete = false;
        }
        sd_bus_message_exit_container(m);
        node->stage = AQ_STAGE_DONE;
        goto done;
    }

done:
    call->done = true;
    return 0;
}

static void pump(AqA11yAtSpi *t) {
    if (!t->started || t->call.active) return;
    if (t->retry_requested) {
        begin_retry(t);
        return;
    }

    if (t->mode == AQ_MODE_RETRY) {
        if (monotonic_ms() < t->retry_at) return;
        if (t->direct_atspi || (t->has_atspi_address && t->retry_count < 2)) {
            connect_atspi(t, t->direct_atspi ? t->atspi_address : t->atspi_address);
        } else {
            connect_session(t);
        }
        return;
    }

    if (t->mode == AQ_MODE_SESSION) {
        if (t->address_ready) {
            t->address_ready = false;
            connect_atspi(t, t->discovered_address);
            return;
        }
        if (monotonic_ms() >= t->connect_deadline) {
            request_retry(t);
            begin_retry(t);
            return;
        }
        if (!t->address_call_started) {
            t->address_call_started = true;
            if (start_call(t, AQ_CALL_GET_ADDRESS, -1, -1, AQ_BUS_NAME, AQ_BUS_PATH,
                    AQ_BUS_IFACE, "GetAddress", NULL) < 0) {
                request_retry(t);
                begin_retry(t);
            }
        }
        return;
    }

    if (t->mode == AQ_MODE_IDLE) {
        if (!t->refresh_requested && monotonic_ms() < t->refresh_at) return;
        t->refresh_requested = false;
        t->refresh_again = false;
        if (!t->bus) {
            request_retry(t);
            begin_retry(t);
            return;
        }
        start_enumeration(t);
        return;
    }

    if (t->mode != AQ_MODE_ENUMERATING) return;
    if (monotonic_ms() >= t->enumeration_deadline) {
        request_retry(t);
        begin_retry(t);
        return;
    }
    if (t->need_root) {
        if (start_call(t, AQ_CALL_ROOT_CHILDREN, -1, -1, AQ_REGISTRY_NAME, AQ_REGISTRY_ROOT,
                AQ_ACCESSIBLE_IFACE, "GetChildren", NULL) < 0) {
            request_retry(t);
            begin_retry(t);
        }
        return;
    }

    while (t->current_app < t->app_count) {
        AqApp *app = &t->apps[t->current_app];
        if (app->done) {
            t->current_app += 1;
            continue;
        }
        if (!app->pid_done) {
            if (start_call(t, AQ_CALL_PID, (int)t->current_app, -1, AQ_DBUS_NAME, AQ_DBUS_PATH,
                    AQ_DBUS_NAME, "GetConnectionUnixProcessID", "s", app->public.bus_name) < 0) {
                request_retry(t);
                begin_retry(t);
            }
            return;
        }
        if (app->current_node >= app->node_count) {
            app->done = true;
            if (!app->public.complete) t->enumeration_complete = false;
            t->current_app += 1;
            continue;
        }
        AqNode *node = &app->nodes[app->current_node];
        if (node->stage == AQ_STAGE_DONE) {
            app->current_node += 1;
            continue;
        }

        const char *destination = app->public.bus_name;
        const char *path = node->candidate.path;
        int r = -EINVAL;
        switch (node->stage) {
        case AQ_STAGE_ROLE:
            r = start_call(t, AQ_CALL_ROLE, (int)t->current_app, (int)app->current_node,
                    destination, path, AQ_ACCESSIBLE_IFACE, "GetRole", NULL);
            break;
        case AQ_STAGE_ROLE_NAME:
            r = start_call(t, AQ_CALL_ROLE_NAME, (int)t->current_app, (int)app->current_node,
                    destination, path, AQ_ACCESSIBLE_IFACE, "GetRoleName", NULL);
            break;
        case AQ_STAGE_NAME:
            r = start_call(t, AQ_CALL_NAME, (int)t->current_app, (int)app->current_node,
                    destination, path, AQ_PROPERTIES_IFACE, "Get", "ss", AQ_ACCESSIBLE_IFACE, "Name");
            break;
        case AQ_STAGE_APP_ID:
            r = start_call(t, AQ_CALL_APP_ID, (int)t->current_app, (int)app->current_node,
                    destination, path, AQ_PROPERTIES_IFACE, "Get", "ss", AQ_ACCESSIBLE_IFACE, "AccessibleId");
            break;
        case AQ_STAGE_EXTENTS:
            r = start_call(t, AQ_CALL_EXTENTS, (int)t->current_app, (int)app->current_node,
                    destination, path, AQ_COMPONENT_IFACE, "GetExtents", "u", (uint32_t)0);
            break;
        case AQ_STAGE_CHILDREN:
            r = start_call(t, AQ_CALL_CHILDREN, (int)t->current_app, (int)app->current_node,
                    destination, path, AQ_ACCESSIBLE_IFACE, "GetChildren", NULL);
            break;
        case AQ_STAGE_DONE:
            break;
        }
        if (r < 0) {
            request_retry(t);
            begin_retry(t);
        }
        return;
    }

    if (t->root_done) emit_snapshot(t);
}

AqA11yAtSpi *aq_a11y_atspi_create(const char *session_address,
        const char *atspi_address, const AqA11yAtSpiCallbacks *callbacks) {
    if (!callbacks) return NULL;
    bool has_session = session_address && session_address[0];
    bool has_atspi = atspi_address && atspi_address[0];
    if (!has_session && !has_atspi) return NULL;
    AqA11yAtSpi *t = calloc(1, sizeof(*t));
    if (!t) return NULL;
    t->callbacks = *callbacks;
    t->has_session_address = has_session;
    t->has_atspi_address = has_atspi;
    t->direct_atspi = has_atspi;
    if (has_session && copy_string(t->session_address, sizeof(t->session_address), session_address) < 0) {
        free(t);
        return NULL;
    }
    if (has_atspi) {
        if (copy_string(t->atspi_address, sizeof(t->atspi_address), atspi_address) < 0) {
            free(t);
            return NULL;
        }
        if (copy_string(t->discovered_address, sizeof(t->discovered_address), atspi_address) < 0) {
            free(t);
            return NULL;
        }
    }
    t->mode = AQ_MODE_RETRY;
    return t;
}

void aq_a11y_atspi_destroy(AqA11yAtSpi *t) {
    if (!t) return;
    t->started = false;
    close_bus(t);
    free(t);
}

int aq_a11y_atspi_start(AqA11yAtSpi *t) {
    if (!t || t->started || (!t->has_session_address && !t->has_atspi_address)) return -EINVAL;
    t->started = true;
    t->retry_count = 0;
    t->disconnected_notified = false;
    if (t->direct_atspi) {
        connect_atspi(t, t->atspi_address);
    } else {
        connect_session(t);
    }
    pump(t);
    return 0;
}

void aq_a11y_atspi_refresh(AqA11yAtSpi *t) {
    if (!t || !t->started) return;
    schedule_refresh(t);
}

int aq_a11y_atspi_process(AqA11yAtSpi *t) {
    if (!t || !t->started) return 0;
    pump(t);
    for (unsigned i = 0; i < AQ_ATSPI_MAX_MESSAGES && t->bus; i++) {
        sd_bus_message *message = NULL;
        int r = sd_bus_process(t->bus, &message);
        if (message) sd_bus_message_unref(message);
        reap_call(t);
        if (r < 0) {
            if (t->call.active) cancel_call(t);
            request_retry(t);
            break;
        }
        if (t->name_match_failed) {
            t->name_match_failed = false;
            if (t->call.active) cancel_call(t);
            request_retry(t);
            break;
        }
        pump(t);
        if (r == 0) break;
    }
    /* sd_bus_process() drives queued output nonblockingly. Never call
     * sd_bus_flush() here: it may block the compositor event loop. */
    pump(t);
    return 0;
}

int aq_a11y_atspi_get_fd(AqA11yAtSpi *t) {
    return t && t->bus ? sd_bus_get_fd(t->bus) : -1;
}

int aq_a11y_atspi_get_events(AqA11yAtSpi *t) {
    if (!t || !t->bus) return 0;
    int events = sd_bus_get_events(t->bus);
    if (events < 0) events = 0;
    uint64_t queued = 0;
    if (sd_bus_get_n_queued_write(t->bus, &queued) >= 0 && queued > 0)
        events |= EPOLLOUT;
    int result = 0;
    if (events & EPOLLIN) result |= AQ_ATSPI_FD_READ;
    if (events & EPOLLOUT) result |= AQ_ATSPI_FD_WRITE;
    return result;
}

static void consider_deadline(uint64_t deadline, uint64_t *best) {
    if (deadline < *best) *best = deadline;
}

int aq_a11y_atspi_timeout_ms(AqA11yAtSpi *t, int *timeout_ms) {
    if (!timeout_ms) return 0;
    *timeout_ms = -1;
    if (!t || !t->started) return 0;
    uint64_t now = monotonic_ms();
    uint64_t best = UINT64_MAX;
    if (t->refresh_requested) best = now;
    switch (t->mode) {
    case AQ_MODE_RETRY:
        consider_deadline(t->retry_at, &best);
        break;
    case AQ_MODE_SESSION:
        consider_deadline(t->connect_deadline, &best);
        break;
    case AQ_MODE_ENUMERATING:
        consider_deadline(t->enumeration_deadline, &best);
        break;
    case AQ_MODE_IDLE:
        consider_deadline(t->refresh_at, &best);
        break;
    }
    if (t->bus) {
        uint64_t absolute = UINT64_MAX;
        if (sd_bus_get_timeout(t->bus, &absolute) > 0) consider_deadline(absolute / 1000, &best);
    }
    if (best == UINT64_MAX) return 0;
    if (best <= now) {
        *timeout_ms = 0;
        return 1;
    }
    uint64_t delta = best - now;
    uint64_t ms = delta + 1;
    *timeout_ms = ms > INT_MAX ? INT_MAX : (int)ms;
    return 1;
}

bool aq_a11y_atspi_connected(AqA11yAtSpi *t) {
    return t && t->bus && (t->mode == AQ_MODE_ENUMERATING || t->mode == AQ_MODE_IDLE) &&
        sd_bus_is_ready(t->bus) > 0;
}
