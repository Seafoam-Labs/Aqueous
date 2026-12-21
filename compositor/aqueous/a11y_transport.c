// SPDX-License-Identifier: GPL-3.0-only
#define _POSIX_C_SOURCE 200809L
#include "a11y_transport.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <time.h>
#include <unistd.h>
#include <systemd/sd-bus.h>
#include <systemd/sd-bus-vtable.h>

#define AQ_A11Y_PATH "/org/freedesktop/a11y/Manager"
#define AQ_A11Y_NAME "org.freedesktop.a11y.Manager"
#define AQ_A11Y_KEYBOARD_IFACE "org.freedesktop.a11y.KeyboardMonitor"
#define AQ_A11Y_POINTER_IFACE "org.freedesktop.a11y.PointerLocator"
#define AQ_A11Y_DBUS_NAME "org.freedesktop.DBus"
#define AQ_A11Y_DBUS_PATH "/org/freedesktop/DBus"
#define AQ_A11Y_MAXMessages 32
#define AQ_A11Y_MAX_QUEUED_WRITES 64
#define AQ_A11Y_MAX_MODIFIERS 16
#define AQ_A11Y_MAX_KEYSTROKES 32
#define AQ_A11Y_MAX_PENDING_CALLS 16
#define AQ_A11Y_CREDENTIAL_TIMEOUT_USEC 500000
#define AQ_A11Y_SESSION_MAX 256
#define AQ_A11Y_NAME_REPLY_PRIMARY_OWNER 1u
#define AQ_A11Y_NAME_REPLY_ALREADY_OWNER 4u

typedef struct AqA11yPendingCall {
    struct AqA11yTransport *transport;
    sd_bus_message *message;
    sd_bus_slot *credentials_slot;
    AqA11yMethod call;
    uint32_t modifiers[AQ_A11Y_MAX_MODIFIERS];
    AqA11yKeystroke keystrokes[AQ_A11Y_MAX_KEYSTROKES];
    char session[AQ_A11Y_SESSION_MAX];
    uint32_t uid;
    pid_t pid;
    int process_fd;
    AqA11yResult credential_result;
    bool have_uid;
    bool have_pid;
    bool is_pointer;
    bool active;
    bool done;
    bool cancelled;
} AqA11yPendingCall;

struct AqA11yTransport {
    sd_bus *bus;
    sd_bus_slot *keyboard_object;
    sd_bus_slot *pointer_object;

    sd_bus_slot *manager_match;
    sd_bus_slot *sender_match;
    sd_bus_slot *name_slot;
    AqA11yCallbacks callbacks;
    const char *own_name;
    uid_t owner_uid;
    bool connected;
    bool needs_start;
    bool name_owned;
    bool bus_lost_notified;
    bool starting;
    bool destroying;
    bool name_request_pending;
    bool name_retry_when_free;
    bool name_retry_requested;
    bool match_failed;
    uint64_t dropped_signals;
    AqA11yPendingCall pending[AQ_A11Y_MAX_PENDING_CALLS];
};

static void cancel_all_pending(AqA11yTransport *t);
static void finalize_pending(AqA11yTransport *t, AqA11yPendingCall *p);
static void reap_pending(AqA11yTransport *t);
static void release_slots(AqA11yTransport *t);
static int start_name_request(AqA11yTransport *t);
static void service_name_request(AqA11yTransport *t);
static int on_name_request(sd_bus_message *m, void *userdata, sd_bus_error *error);
static int on_match_installed(sd_bus_message *m, void *userdata, sd_bus_error *error);

static void notify_name_lost(AqA11yTransport *t) {
    if (!t) return;
    t->name_owned = false;
    cancel_all_pending(t);
    if (!t->bus_lost_notified) {
        t->bus_lost_notified = true;
        if (t->callbacks.bus_lost) t->callbacks.bus_lost(t->callbacks.user);
    }
}

static void notify_bus_lost(AqA11yTransport *t) {
    if (!t) return;
    t->connected = false;
    notify_name_lost(t);
}

static void pending_dispose(AqA11yPendingCall *p) {
    if (!p) return;
    sd_bus_slot *slot = p->credentials_slot;
    sd_bus_message *message = p->message;
    int process_fd = p->process_fd;

    /* Invalidate the callback userdata before dropping the slot reference. */
    memset(p, 0, sizeof(*p));
    p->process_fd = -1;
    if (slot) sd_bus_slot_unref(slot);
    if (process_fd >= 0) close(process_fd);
    if (message) sd_bus_message_unref(message);
}

static void dispose_all_pending(AqA11yTransport *t) {
    if (!t) return;
    for (size_t i = 0; i < AQ_A11Y_MAX_PENDING_CALLS; i++) {
        if (t->pending[i].active) pending_dispose(&t->pending[i]);
    }
}

static void cancel_all_pending(AqA11yTransport *t) {
    if (!t) return;
    for (size_t i = 0; i < AQ_A11Y_MAX_PENDING_CALLS; i++) {
        AqA11yPendingCall *p = &t->pending[i];
        if (!p->active) continue;
        p->cancelled = true;
        p->done = true;
    }
}

static void cancel_pending_sender(AqA11yTransport *t, const char *sender) {
    if (!t || !sender) return;
    for (size_t i = 0; i < AQ_A11Y_MAX_PENDING_CALLS; i++) {
        AqA11yPendingCall *p = &t->pending[i];
        if (p->active && p->call.sender && strcmp(p->call.sender, sender) == 0) {
            p->cancelled = true;
            p->done = true;
        }
    }
}

static void reap_pending(AqA11yTransport *t) {
    if (!t) return;
    for (size_t i = 0; i < AQ_A11Y_MAX_PENDING_CALLS; i++) {
        AqA11yPendingCall *p = &t->pending[i];
        if (!p->active || (!p->done && !p->cancelled)) continue;
        if (!p->cancelled && !t->destroying && t->connected && t->name_owned)
            finalize_pending(t, p);
        pending_dispose(p);
    }
}

static void release_slots(AqA11yTransport *t) {
    if (!t) return;
    if (t->keyboard_object) {
        sd_bus_slot_unref(t->keyboard_object);
        t->keyboard_object = NULL;
    }
    if (t->pointer_object) {
        sd_bus_slot_unref(t->pointer_object);
        t->pointer_object = NULL;
    }
    if (t->manager_match) {
        sd_bus_slot_unref(t->manager_match);
        t->manager_match = NULL;
    }
    if (t->sender_match) {
        sd_bus_slot_unref(t->sender_match);
        t->sender_match = NULL;
    }
    if (t->name_slot) {
        sd_bus_slot_unref(t->name_slot);
        t->name_slot = NULL;
    }
    t->name_request_pending = false;
    t->name_retry_requested = false;
}

static void set_name_owned(AqA11yTransport *t, bool owned) {
    if (!t) return;
    bool was_owned = t->name_owned;
    t->name_owned = owned;
    if (was_owned == owned) return;

    if (!owned) {
        /* A replacement and a disappearance both revoke the old manager's
         * state. Keep the connection and matches so a later acquisition can
         * be reported to the manager. */
        cancel_all_pending(t);
        if (t->callbacks.manager_changed)
            t->callbacks.manager_changed(t->callbacks.user, false);
        else
            notify_name_lost(t);
    } else {
        t->bus_lost_notified = false;
        if (t->callbacks.manager_changed)
            t->callbacks.manager_changed(t->callbacks.user, true);
    }
}

static int on_manager_changed(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    AqA11yTransport *t = userdata;
    if (!t || t->starting || t->destroying) return 0;
    const char *name = NULL;
    const char *old_owner = NULL;
    const char *new_owner = NULL;
    if (sd_bus_message_rewind(m, 1) < 0 ||
        sd_bus_message_read(m, "sss", &name, &old_owner, &new_owner) < 0 ||
        !name || !old_owner || !new_owner) return 0;
    if (strcmp(name, AQ_A11Y_NAME) != 0) return 0;

    bool now_owned = t->own_name && new_owner[0] && strcmp(new_owner, t->own_name) == 0;
    if (!now_owned && new_owner[0] == 0 && t->name_retry_when_free &&
        !t->name_request_pending)
        t->name_retry_requested = true;
    set_name_owned(t, now_owned);
    return 0;
}

static int on_match_installed(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    AqA11yTransport *t = userdata;
    if (!t || t->destroying) return 0;
    if (!m || sd_bus_message_is_method_error(m, NULL) != 0)
        t->match_failed = true;
    return 0;
}

static int on_name_request(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    AqA11yTransport *t = userdata;
    if (!t || t->destroying) return 0;
    t->name_request_pending = false;
    if (!t->connected) return 0;

    bool acquired = false;
    if (m && sd_bus_message_is_method_error(m, NULL) == 0) {
        uint32_t reply = 0;
        if (sd_bus_message_read(m, "u", &reply) >= 0) {
            acquired = reply == AQ_A11Y_NAME_REPLY_PRIMARY_OWNER ||
                reply == AQ_A11Y_NAME_REPLY_ALREADY_OWNER;
            if (!acquired)
                fprintf(stderr, "aqueous a11y transport name request %s: reply=%u; waiting for name release\n",
                        AQ_A11Y_NAME, reply);
        } else {
            fprintf(stderr, "aqueous a11y transport malformed name request reply for %s\n", AQ_A11Y_NAME);
        }
    } else {
        fprintf(stderr, "aqueous a11y transport could not acquire %s; waiting for name release\n",
                AQ_A11Y_NAME);
    }

    if (acquired) {
        t->name_retry_when_free = false;
        t->name_retry_requested = false;
        set_name_owned(t, true);
    } else {
        /* Do not poll or repeatedly fight an existing owner. A replacement is
         * revoked through NameOwnerChanged; a failed initial acquisition waits
         * for the name to become free and then requests it again. */
        t->name_retry_when_free = true;
    }
    return 0;
}

static int start_name_request(AqA11yTransport *t) {
    if (!t || !t->bus || !t->connected || t->destroying) return -ENOTCONN;
    if (t->name_request_pending || t->name_slot) return 0;
    t->name_request_pending = true;
    int r = sd_bus_request_name_async(t->bus, &t->name_slot, AQ_A11Y_NAME,
            SD_BUS_NAME_ALLOW_REPLACEMENT, on_name_request, t);
    if (r < 0) {
        if (t->name_slot) {
            sd_bus_slot_unref(t->name_slot);
            t->name_slot = NULL;
        }
        t->name_request_pending = false;
    }
    return r;
}

static void service_name_request(AqA11yTransport *t) {
    if (!t) return;
    if (t->name_slot && !t->name_request_pending) {
        sd_bus_slot *slot = t->name_slot;
        t->name_slot = NULL;
        sd_bus_slot_unref(slot);
    }
    if (!t->name_retry_requested || !t->connected || t->destroying ||
        t->name_owned || t->name_request_pending) return;
    t->name_retry_requested = false;
    int r = start_name_request(t);
    if (r < 0)
        fprintf(stderr, "aqueous a11y transport could not request %s: %s\n",
                AQ_A11Y_NAME, strerror(-r));
}

static int on_sender_changed(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    AqA11yTransport *t = userdata;
    if (!t || t->starting || t->destroying) return 0;
    const char *name = NULL;
    const char *old_owner = NULL;
    const char *new_owner = NULL;
    if (sd_bus_message_rewind(m, 1) < 0 ||
        sd_bus_message_read(m, "sss", &name, &old_owner, &new_owner) < 0 ||
        !name || !old_owner || !new_owner) return 0;

    /* Only a unique name's own disappearance/replacement revokes a sender.
     * A well-known name changing owners does not disconnect its old peer. */
    if (name[0] != ':' || strcmp(name, old_owner) != 0 ||
        strcmp(old_owner, new_owner) == 0) return 0;
    cancel_pending_sender(t, name);
    if (t->callbacks.sender_gone) t->callbacks.sender_gone(t->callbacks.user, name);
    return 0;
}

static int reply_error(sd_bus_message *m, AqA11yResult result) {
    switch (result) {
    case AQ_A11Y_ACCESS_DENIED:
        return sd_bus_reply_method_errorf(m, "org.freedesktop.DBus.Error.AccessDenied", "Access denied");
    case AQ_A11Y_LIMIT:
        return sd_bus_reply_method_errorf(m, "org.freedesktop.DBus.Error.LimitsExceeded", "Accessibility request limit exceeded");
    case AQ_A11Y_UNKNOWN_TOPLEVEL:
        return sd_bus_reply_method_errorf(m, "org.freedesktop.a11y.UnknownToplevel", "Cannot get client a11y information");
    case AQ_A11Y_UNAVAILABLE:
        return sd_bus_reply_method_errorf(m, "org.freedesktop.DBus.Error.ServiceUnknown", "Accessibility manager is unavailable");
    case AQ_A11Y_OK:
    case AQ_A11Y_FAILED:
        return sd_bus_reply_method_errorf(m, "org.freedesktop.DBus.Error.Failed", "Accessibility request failed");
    }
    return sd_bus_reply_method_errorf(m, "org.freedesktop.DBus.Error.Failed", "Accessibility request failed");
}

static int read_key_grabs(sd_bus_message *m, AqA11yMethod *call,
        uint32_t *modifiers, AqA11yKeystroke *keystrokes) {
    int r = sd_bus_message_enter_container(m, 'a', "u");
    if (r < 0) return r;
    call->modifier_count = 0;
    while (true) {
        uint32_t modifier = 0;
        r = sd_bus_message_read(m, "u", &modifier);
        if (r < 0) goto fail;
        if (r == 0) break;
        if (call->modifier_count >= AQ_A11Y_MAX_MODIFIERS) {
            r = -EBADMSG;
            goto fail;
        }
        modifiers[call->modifier_count++] = modifier;
    }
    r = sd_bus_message_exit_container(m);
    if (r < 0) return r;

    r = sd_bus_message_enter_container(m, 'a', "(uu)");
    if (r < 0) return r;
    call->keystroke_count = 0;
    while (true) {
        uint32_t keysym = 0;
        uint32_t mask = 0;
        r = sd_bus_message_read(m, "(uu)", &keysym, &mask);
        if (r < 0) goto fail;
        if (r == 0) break;
        if (call->keystroke_count >= AQ_A11Y_MAX_KEYSTROKES) {
            r = -EBADMSG;
            goto fail;
        }
        keystrokes[call->keystroke_count].keysym = keysym;
        keystrokes[call->keystroke_count].modifier_mask = mask;
        call->keystroke_count += 1;
    }
    return sd_bus_message_exit_container(m);
fail:
    sd_bus_message_exit_container(m);
    return r;
}

static int append_variant_string(sd_bus_message *reply, const char *key,
        char type, const char *value) {
    int r = sd_bus_message_open_container(reply, 'e', "sv");
    if (r < 0) return r;
    r = sd_bus_message_append(reply, "s", key);
    if (r >= 0) r = sd_bus_message_open_container(reply, 'v', (char[]){ type, 0 });
    if (r >= 0) r = sd_bus_message_append(reply, (char[]){ type, 0 }, value);
    if (r >= 0) r = sd_bus_message_close_container(reply);
    if (r >= 0) r = sd_bus_message_close_container(reply);
    return r;
}

static int append_variant_pid(sd_bus_message *reply, int32_t pid) {
    int r = sd_bus_message_open_container(reply, 'e', "sv");
    if (r < 0) return r;
    r = sd_bus_message_append(reply, "s", "pid");
    if (r >= 0) r = sd_bus_message_open_container(reply, 'v', "i");
    if (r >= 0) r = sd_bus_message_append(reply, "i", pid);
    if (r >= 0) r = sd_bus_message_close_container(reply);
    if (r >= 0) r = sd_bus_message_close_container(reply);
    return r;
}

static int reply_pointer(AqA11yTransport *t, AqA11yPendingCall *p,
        const AqA11yPointerResult *result) {
    sd_bus_message *reply = NULL;
    int r = sd_bus_message_new_method_return(p->message, &reply);
    if (r >= 0) r = sd_bus_message_open_container(reply, 'a', "{sv}");
    if (r >= 0 && result->app_dbus_name)
        r = append_variant_string(reply, "app-dbus-name", 's', result->app_dbus_name);
    if (r >= 0 && result->toplevel_object_path)
        r = append_variant_string(reply, "toplevel-object-path", 'o', result->toplevel_object_path);
    if (r >= 0 && result->has_pid) r = append_variant_pid(reply, result->pid);
    if (r >= 0) r = sd_bus_message_close_container(reply);
    if (r >= 0) r = sd_bus_message_append(reply, "dd", result->rel_x, result->rel_y);
    if (r >= 0) r = sd_bus_send(t->bus, reply, NULL);
    if (reply) sd_bus_message_unref(reply);
    if (r < 0) {
        if (t->callbacks.pointer_failed && p->call.sender)
            t->callbacks.pointer_failed(t->callbacks.user, p->call.sender);
        return r;
    }
    return 1;
}

static void lookup_session(AqA11yPendingCall *p) {
    if (p->process_fd < 0) return;

    /* The broker supplied a pidfd, so this local logind lookup cannot be
     * redirected by PID reuse. UID/PID are cross-checked against the broker
     * result before the session is exposed to the manager. No augmented
     * sender credentials or process environment are used for authorization. */
    sd_bus_creds *creds = NULL;
    int r = sd_bus_creds_new_from_pidfd(&creds, p->process_fd,
            SD_BUS_CREDS_PID | SD_BUS_CREDS_UID | SD_BUS_CREDS_SESSION);
    if (r < 0) return;
    pid_t local_pid = 0;
    uid_t local_uid = 0;
    const char *session = NULL;
    if (sd_bus_creds_get_pid(creds, &local_pid) >= 0 && local_pid == p->pid &&
        sd_bus_creds_get_uid(creds, &local_uid) >= 0 && (uint32_t)local_uid == p->uid &&
        sd_bus_creds_get_session(creds, &session) >= 0 && session && session[0]) {
        size_t length = strlen(session);
        if (length < sizeof(p->session)) {
            memcpy(p->session, session, length + 1);
            p->call.session = p->session;
        }
    }
    sd_bus_creds_unref(creds);
}

static void finalize_pending(AqA11yTransport *t, AqA11yPendingCall *p) {
    if (p->credential_result != AQ_A11Y_OK) {
        (void)reply_error(p->message, p->credential_result);
        return;
    }
    if (!p->have_uid || !p->have_pid || p->pid <= 0 || (uid_t)p->uid != t->owner_uid) {
        (void)reply_error(p->message, AQ_A11Y_ACCESS_DENIED);
        return;
    }
    p->call.uid = p->uid;
    p->call.pid = p->pid;
    lookup_session(p);

    if (p->is_pointer) {
        /* Arming without a cancellation hook could leave a requester behind
         * when reply construction or sending fails. */
        if (!t->callbacks.method || !t->callbacks.pointer || !t->callbacks.pointer_failed) {
            (void)reply_error(p->message, AQ_A11Y_FAILED);
            return;
        }
        AqA11yResult allowed = t->callbacks.method(t->callbacks.user, &p->call);
        if (allowed != AQ_A11Y_OK) {
            (void)reply_error(p->message, allowed);
            return;
        }
        AqA11yPointerResult result = {0};
        AqA11yResult queried = t->callbacks.pointer(t->callbacks.user, p->call.sender, &result);
        if (queried != AQ_A11Y_OK) {
            (void)reply_error(p->message, queried);
            return;
        }
        (void)reply_pointer(t, p, &result);
        return;
    }

    if (!t->callbacks.method) {
        (void)reply_error(p->message, AQ_A11Y_FAILED);
        return;
    }
    AqA11yResult result = t->callbacks.method(t->callbacks.user, &p->call);
    if (result != AQ_A11Y_OK) {
        (void)reply_error(p->message, result);
        return;
    }
    (void)sd_bus_reply_method_return(p->message, NULL);
}

static int read_credentials(sd_bus_message *m, AqA11yPendingCall *p) {
    int r = sd_bus_message_enter_container(m, 'a', "{sv}");
    if (r < 0) return r;
    while (true) {
        r = sd_bus_message_enter_container(m, 'e', "sv");
        if (r == 0 || r == -ENXIO) break;
        if (r < 0) return r;
        const char *key = NULL;
        r = sd_bus_message_read(m, "s", &key);
        if (r <= 0 || !key) {
            if (r >= 0) r = -EBADMSG;
            return r;
        }
        if (strcmp(key, "UnixUserID") == 0) {
            uint32_t value = 0;
            r = sd_bus_message_read(m, "v", "u", &value);
            if (r <= 0) return r < 0 ? r : -EBADMSG;
            p->uid = value;
            p->have_uid = true;
        } else if (strcmp(key, "ProcessID") == 0) {
            uint32_t value = 0;
            r = sd_bus_message_read(m, "v", "u", &value);
            if (r <= 0) return r < 0 ? r : -EBADMSG;
            if (value == 0 || value > INT32_MAX) return -ERANGE;
            p->pid = (pid_t)value;
            p->have_pid = true;
        } else if (strcmp(key, "ProcessFD") == 0) {
            int fd = -1;
            r = sd_bus_message_read(m, "v", "h", &fd);
            if (r <= 0) return r < 0 ? r : -EBADMSG;
            if (fd >= 0) {
                int duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 3);
                if (duplicate >= 0) {
                    if (p->process_fd >= 0) close(p->process_fd);
                    p->process_fd = duplicate;
                }
            }
        } else {
            r = sd_bus_message_skip(m, "v");
            if (r < 0) return r;
        }
        r = sd_bus_message_exit_container(m);
        if (r < 0) return r;
    }
    r = sd_bus_message_exit_container(m);
    if (r < 0) return r;
    if (!p->have_uid || !p->have_pid) return -ENODATA;
    return 0;
}

static int on_credentials_reply(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    AqA11yPendingCall *p = userdata;
    if (!p || !p->active || !p->transport) return 1;
    if (p->cancelled || p->transport->destroying) {
        p->done = true;
        return 1;
    }
    if (!m || sd_bus_message_is_method_error(m, NULL) != 0) {
        p->credential_result = AQ_A11Y_ACCESS_DENIED;
        p->done = true;
        return 1;
    }
    p->credential_result = read_credentials(m, p) < 0 ? AQ_A11Y_ACCESS_DENIED : AQ_A11Y_OK;
    p->done = true;
    return 1;
}

static int start_pending(AqA11yTransport *t, sd_bus_message *m, bool is_pointer) {
    const char *sender = sd_bus_message_get_sender(m);
    const char *member = sd_bus_message_get_member(m);
    if (!sender || sender[0] != ':' || !member)
        return reply_error(m, AQ_A11Y_FAILED);
    if (is_pointer && (!t->callbacks.pointer || !t->callbacks.pointer_failed))
        return reply_error(m, AQ_A11Y_FAILED);

    AqA11yPendingCall *p = NULL;
    for (size_t i = 0; i < AQ_A11Y_MAX_PENDING_CALLS; i++) {
        if (!t->pending[i].active) {
            p = &t->pending[i];
            break;
        }
    }
    if (!p) return reply_error(m, AQ_A11Y_LIMIT);

    memset(p, 0, sizeof(*p));
    p->process_fd = -1;
    p->transport = t;
    p->active = true;
    p->is_pointer = is_pointer;
    p->credential_result = AQ_A11Y_FAILED;
    p->message = sd_bus_message_ref(m);
    p->call = (AqA11yMethod){
        .sender = sender,
        .interface_name = is_pointer ? AQ_A11Y_POINTER_IFACE : AQ_A11Y_KEYBOARD_IFACE,
        .member = member,
        .uid = 0,
        .pid = 0,
        .session = NULL,
        .modifiers = NULL,
        .modifier_count = 0,
        .keystrokes = NULL,
        .keystroke_count = 0,
    };

    if (!is_pointer && strcmp(member, "SetKeyGrabs") == 0) {
        int r = read_key_grabs(m, &p->call, p->modifiers, p->keystrokes);
        if (r == -EBADMSG) {
            pending_dispose(p);
            return reply_error(m, AQ_A11Y_LIMIT);
        }
        if (r < 0) {
            pending_dispose(p);
            return reply_error(m, AQ_A11Y_FAILED);
        }
        p->call.modifiers = p->modifiers;
        p->call.keystrokes = p->keystrokes;
    }

    /* Authorization identity is obtained asynchronously from the broker.
     * Never use synchronous sender credential or privilege queries here: they
     * can call the bus daemon from inside a method handler. */
    sd_bus_message *request = NULL;
    int r = sd_bus_message_new_method_call(t->bus, &request, AQ_A11Y_DBUS_NAME,
            AQ_A11Y_DBUS_PATH, AQ_A11Y_DBUS_NAME, "GetConnectionCredentials");
    if (r >= 0) r = sd_bus_message_append(request, "s", sender);
    if (r >= 0)
        r = sd_bus_call_async(t->bus, &p->credentials_slot, request,
                on_credentials_reply, p, AQ_A11Y_CREDENTIAL_TIMEOUT_USEC);
    if (request) sd_bus_message_unref(request);
    if (r < 0) {
        if (p->credentials_slot) {
            sd_bus_slot_unref(p->credentials_slot);
            p->credentials_slot = NULL;
        }
        p->credential_result = AQ_A11Y_FAILED;
        p->done = true;
    }
    /* The original method reply is deferred until reap_pending(). */
    return 1;
}

static int handle_keyboard(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    AqA11yTransport *t = userdata;
    if (!t->connected || !t->name_owned) return reply_error(m, AQ_A11Y_UNAVAILABLE);
    return start_pending(t, m, false);
}

static int handle_pointer(sd_bus_message *m, void *userdata, sd_bus_error *error) {
    (void)error;
    AqA11yTransport *t = userdata;
    if (!t->connected || !t->name_owned) return reply_error(m, AQ_A11Y_UNAVAILABLE);
    return start_pending(t, m, true);
}

static const sd_bus_vtable keyboard_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("GrabKeyboard", NULL, NULL, handle_keyboard, 0),
    SD_BUS_METHOD("UngrabKeyboard", NULL, NULL, handle_keyboard, 0),
    SD_BUS_METHOD("WatchKeyboard", NULL, NULL, handle_keyboard, 0),
    SD_BUS_METHOD("UnwatchKeyboard", NULL, NULL, handle_keyboard, 0),
    SD_BUS_METHOD("SetKeyGrabs", "aua(uu)", NULL, handle_keyboard, 0),
    SD_BUS_SIGNAL("KeyEvent", "buuuq", 0),
    SD_BUS_VTABLE_END,
};

static const sd_bus_vtable pointer_vtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("QueryPointer", NULL, "a{sv}dd", handle_pointer, 0),
    SD_BUS_SIGNAL("PointerPositionChanged", NULL, 0),
    SD_BUS_VTABLE_END,
};

AqA11yTransport *aq_a11y_transport_create(const char *address, const AqA11yCallbacks *callbacks) {
    if (!callbacks) return NULL;
    AqA11yTransport *t = calloc(1, sizeof(*t));
    if (!t) return NULL;
    t->callbacks = *callbacks;
    /* This is only the comparison identity; sender identity comes from the
     * asynchronous broker reply, never from the compositor's UID. */
    t->owner_uid = getuid();
    for (size_t i = 0; i < AQ_A11Y_MAX_PENDING_CALLS; i++) t->pending[i].process_fd = -1;
    if (!address || !address[0]) goto fail;
    t->needs_start = true;
    int r = sd_bus_new(&t->bus);
    if (r < 0) goto fail;
    r = sd_bus_set_address(t->bus, address);
    if (r < 0) goto fail;
    r = sd_bus_set_bus_client(t->bus, 1);
    if (r < 0) goto fail;
    return t;
fail:
    if (t->bus) sd_bus_unref(t->bus);
    free(t);
    return NULL;
}

void aq_a11y_transport_destroy(AqA11yTransport *t) {
    if (!t) return;
    t->destroying = true;
    t->connected = false;
    t->name_owned = false;
    dispose_all_pending(t);
    release_slots(t);
    t->callbacks.user = NULL;
    if (t->bus) {
        sd_bus_close(t->bus);
        sd_bus_unref(t->bus);
        t->bus = NULL;
    }
    free(t);
}

int aq_a11y_transport_start(AqA11yTransport *t) {
    if (!t || !t->bus || t->connected || t->starting) return -EINVAL;
    int r = 0;
    t->starting = true;
    if (t->needs_start) {
        /* Explicit addresses are started without any fallback to the
         * production bus. */
        r = sd_bus_start(t->bus);
        if (r < 0) goto fail;
        t->needs_start = false;
    }
    r = sd_bus_get_unique_name(t->bus, &t->own_name);
    if (r < 0 || !t->own_name) {
        if (r >= 0) r = -ENOTCONN;
        goto fail;
    }
    t->connected = true;
    t->name_owned = false;
    t->bus_lost_notified = false;
    t->name_request_pending = false;
    t->name_retry_when_free = false;
    t->name_retry_requested = false;
    t->match_failed = false;

    r = sd_bus_add_object_vtable(t->bus, &t->keyboard_object, AQ_A11Y_PATH,
            AQ_A11Y_KEYBOARD_IFACE, keyboard_vtable, t);
    if (r < 0) goto fail;

    r = sd_bus_add_object_vtable(t->bus, &t->pointer_object, AQ_A11Y_PATH,
            AQ_A11Y_POINTER_IFACE, pointer_vtable, t);
    if (r < 0) goto fail;

    r = sd_bus_add_match_async(t->bus, &t->manager_match,
            "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged'",
            on_manager_changed, on_match_installed, t);
    if (r < 0) goto fail;

    r = sd_bus_add_match_async(t->bus, &t->sender_match,
            "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged'",
            on_sender_changed, on_match_installed, t);
    if (r < 0) goto fail;
    r = sd_bus_set_method_call_timeout(t->bus, AQ_A11Y_CREDENTIAL_TIMEOUT_USEC);
    if (r < 0) goto fail;
    r = start_name_request(t);
    if (r < 0) goto fail;
    t->starting = false;
    return 0;
fail:
    if (r >= 0) r = -EIO;
    t->connected = false;
    t->name_owned = false;
    t->own_name = NULL;
    dispose_all_pending(t);
    release_slots(t);
    t->name_retry_when_free = false;
    t->match_failed = false;
    t->starting = false;
    fprintf(stderr, "aqueous a11y transport start failed: %s\n", strerror(-r));
    return r;
}

int aq_a11y_transport_process(AqA11yTransport *t) {
    if (!t || !t->connected || !t->bus) return 0;
    for (unsigned i = 0; i < AQ_A11Y_MAXMessages; i++) {
        sd_bus_message *m = NULL;
        int r = sd_bus_process(t->bus, &m);
        if (m) sd_bus_message_unref(m);
        if (r < 0) {
            if (r == -EAGAIN) {
                service_name_request(t);
                reap_pending(t);
                return 0;
            }
            t->connected = false;
            cancel_all_pending(t);
            reap_pending(t);
            release_slots(t);
            notify_bus_lost(t);
            return r;
        }
        if (t->match_failed) {
            t->match_failed = false;
            fprintf(stderr, "aqueous a11y transport could not install manager matches\n");
            t->connected = false;
            cancel_all_pending(t);
            reap_pending(t);
            release_slots(t);
            notify_bus_lost(t);
            return -ECONNRESET;
        }
        service_name_request(t);
        reap_pending(t);
        if (r == 0) break;
    }
    service_name_request(t);
    reap_pending(t);
    /* sd_bus_process() drives queued output nonblockingly. Do not use a
     * blocking flush here: it may wait for the peer indefinitely. */
    return 0;
}

int aq_a11y_transport_get_fd(AqA11yTransport *t) {
    return t && t->bus ? sd_bus_get_fd(t->bus) : -1;
}

int aq_a11y_transport_get_events(AqA11yTransport *t) {
    if (!t || !t->bus) return 0;
    int events = sd_bus_get_events(t->bus);
    if (events < 0) events = 0;
    uint64_t queued = 0;
    if (sd_bus_get_n_queued_write(t->bus, &queued) >= 0 && queued > 0)
        events |= EPOLLOUT;
    int result = 0;
    if (events & EPOLLIN) result |= AQUEOUS_A11Y_FD_READ;
    if (events & EPOLLOUT) result |= AQUEOUS_A11Y_FD_WRITE;
    return result;
}

int aq_a11y_transport_timeout_ms(AqA11yTransport *t, int *timeout_ms) {
    if (!timeout_ms) return 0;
    *timeout_ms = -1;
    if (!t || !t->bus) return 0;
    uint64_t absolute = UINT64_MAX;
    int r = sd_bus_get_timeout(t->bus, &absolute);
    if (r <= 0 || absolute == UINT64_MAX) return 0;
    struct timespec now_ts;
    if (clock_gettime(CLOCK_MONOTONIC, &now_ts) < 0) return 0;
    uint64_t now = (uint64_t)now_ts.tv_sec * 1000000 + (uint64_t)now_ts.tv_nsec / 1000;
    if (absolute <= now) {
        *timeout_ms = 0;
        return 1;
    }
    uint64_t delta = absolute - now;
    uint64_t ms = delta / 1000 + (delta % 1000 != 0);
    *timeout_ms = ms > INT_MAX ? INT_MAX : (int)ms;
    return 1;
}

bool aq_a11y_transport_connected(AqA11yTransport *t) {
    return t && t->connected;
}

bool aq_a11y_transport_name_owned(AqA11yTransport *t) {
    return t && t->connected && t->name_owned;
}

uint64_t aq_a11y_transport_dropped_signals(AqA11yTransport *t) {
    return t ? t->dropped_signals : 0;
}

static int send_signal(AqA11yTransport *t, const char *destination,
        const char *interface_name, const char *member, const char *types, ...) {
    if (!t || !t->connected || !t->name_owned || !destination || !destination[0]) return -ESHUTDOWN;
    uint64_t queued = 0;
    if (sd_bus_get_n_queued_write(t->bus, &queued) >= 0 && queued >= AQ_A11Y_MAX_QUEUED_WRITES) {
        t->dropped_signals += 1;
        return -EBUSY;
    }
    sd_bus_message *m = NULL;
    int r = sd_bus_message_new_signal_to(t->bus, &m, destination, AQ_A11Y_PATH, interface_name, member);
    if (r < 0) return r;
    if (types) {
        va_list ap;
        va_start(ap, types);
        r = sd_bus_message_appendv(m, types, ap);
        va_end(ap);
    }
    if (r >= 0) r = sd_bus_send(t->bus, m, NULL);
    if (r == -ENOBUFS) t->dropped_signals += 1;
    sd_bus_message_unref(m);
    if (r >= 0 && t->callbacks.events_changed)
        t->callbacks.events_changed(t->callbacks.user);
    return r;
}

int aq_a11y_transport_emit_key(AqA11yTransport *t, const char *destination,
        bool released, uint32_t state, uint32_t keysym, uint32_t unichar,
        uint16_t keycode) {
    return send_signal(t, destination, AQ_A11Y_KEYBOARD_IFACE, "KeyEvent", "buuuq",
            (int)released, state, keysym, unichar, keycode);
}

int aq_a11y_transport_emit_pointer(AqA11yTransport *t, const char *destination) {
    return send_signal(t, destination, AQ_A11Y_POINTER_IFACE, "PointerPositionChanged", NULL);
}
