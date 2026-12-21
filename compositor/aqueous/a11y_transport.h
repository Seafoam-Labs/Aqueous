// SPDX-License-Identifier: GPL-3.0-only
#ifndef AQUEOUS_A11Y_TRANSPORT_H
#define AQUEOUS_A11Y_TRANSPORT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AqA11yTransport AqA11yTransport;

typedef struct {
    uint32_t keysym;
    uint32_t modifier_mask;
} AqA11yKeystroke;

typedef enum {
    AQ_A11Y_OK = 0,
    AQ_A11Y_ACCESS_DENIED = 1,
    AQ_A11Y_LIMIT = 2,
    AQ_A11Y_FAILED = 3,
    AQ_A11Y_UNKNOWN_TOPLEVEL = 4,
    AQ_A11Y_UNAVAILABLE = 5,
} AqA11yResult;

typedef struct {
    const char *sender;
    const char *interface_name;
    const char *member;
    uint32_t uid;
    pid_t pid;
    const char *session;
    const uint32_t *modifiers;
    size_t modifier_count;
    const AqA11yKeystroke *keystrokes;
    size_t keystroke_count;
} AqA11yMethod;

typedef struct {
    const char *app_dbus_name;
    const char *toplevel_object_path;
    int32_t pid;
    bool has_pid;
    double rel_x;
    double rel_y;
} AqA11yPointerResult;

typedef struct {
    void *user;
    AqA11yResult (*method)(void *user, const AqA11yMethod *method);
    AqA11yResult (*pointer)(void *user, const char *sender, AqA11yPointerResult *result);
    void (*sender_gone)(void *user, const char *sender);
    void (*bus_lost)(void *user);
    /* Well-known manager name transitions, not transport connection loss.
     * If null, bus_lost retains the legacy name-loss notification. */
    void (*manager_changed)(void *user, bool owned);
    /* Required for QueryPointer; a missing hook fails closed. Undo a pointer
     * requester when its successful query cannot be replied to. */
    void (*pointer_failed)(void *user, const char *sender);
    /* Refresh fd write interest after a signal is queued. */
    void (*events_changed)(void *user);
} AqA11yCallbacks;

/* An explicit non-empty address is required. No implicit user-bus fallback is
 * allowed, so nested/test sessions cannot inherit the host session bus. */
AqA11yTransport *aq_a11y_transport_create(const char *address, const AqA11yCallbacks *callbacks);
void aq_a11y_transport_destroy(AqA11yTransport *transport);
int aq_a11y_transport_start(AqA11yTransport *transport);

/* Process at most 32 messages without blocking on queued output. */
int aq_a11y_transport_process(AqA11yTransport *transport);
int aq_a11y_transport_get_fd(AqA11yTransport *transport);
/* Returns AQUEOUS_A11Y_FD_READ/WRITE bits. WRITE is also set while sd-bus
 * has queued output, so callers must refresh their fd source after emit*. */
int aq_a11y_transport_get_events(AqA11yTransport *transport);
/* Returns 1 and a nonnegative relative delay, or 0 when no timer is needed. */
int aq_a11y_transport_timeout_ms(AqA11yTransport *transport, int *timeout_ms);
bool aq_a11y_transport_connected(AqA11yTransport *transport);
bool aq_a11y_transport_name_owned(AqA11yTransport *transport);
uint64_t aq_a11y_transport_dropped_signals(AqA11yTransport *transport);

int aq_a11y_transport_emit_key(AqA11yTransport *transport, const char *destination,
        bool released, uint32_t state, uint32_t keysym, uint32_t unichar,
        uint16_t keycode);
int aq_a11y_transport_emit_pointer(AqA11yTransport *transport, const char *destination);

#define AQUEOUS_A11Y_FD_READ 1
#define AQUEOUS_A11Y_FD_WRITE 2

#ifdef __cplusplus
}
#endif
#endif
