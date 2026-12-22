// SPDX-License-Identifier: GPL-3.0-only
//! The sd-bus vtable struct contains C bitfields, which translate-c emits as
//! an opaque type, and the vtable macros cannot be translated. Keep just the
//! static vtable tables and method trampolines here; everything else calls
//! sd-bus directly from Zig.

#include <errno.h>
#include <systemd/sd-bus.h>
#include <systemd/sd-bus-vtable.h>

#define AQ_A11Y_PATH "/org/freedesktop/a11y/Manager"
#define AQ_A11Y_KEYBOARD_IFACE "org.freedesktop.a11y.KeyboardMonitor"
#define AQ_A11Y_POINTER_IFACE "org.freedesktop.a11y.PointerLocator"

typedef int (*AqA11yVtableMethodCallback)(void *user, sd_bus_message *message,
        int is_pointer);

typedef struct {
    void *user;
    AqA11yVtableMethodCallback callback;
} AqA11yVtableContext;

static int handle_keyboard(sd_bus_message *message, void *userdata,
        sd_bus_error *error) {
    (void)error;
    AqA11yVtableContext *context = userdata;
    if (!context || !context->callback) return 0;
    return context->callback(context->user, message, 0);
}

static int handle_pointer(sd_bus_message *message, void *userdata,
        sd_bus_error *error) {
    (void)error;
    AqA11yVtableContext *context = userdata;
    if (!context || !context->callback) return 0;
    return context->callback(context->user, message, 1);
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

int aq_a11y_vtables_register(sd_bus *bus, AqA11yVtableContext *context,
        sd_bus_slot **keyboard_slot, sd_bus_slot **pointer_slot) {
    if (!bus || !context || !keyboard_slot || !pointer_slot) return -EINVAL;
    *keyboard_slot = NULL;
    *pointer_slot = NULL;
    int r = sd_bus_add_object_vtable(bus, keyboard_slot, AQ_A11Y_PATH,
            AQ_A11Y_KEYBOARD_IFACE, keyboard_vtable, context);
    if (r < 0) return r;
    return sd_bus_add_object_vtable(bus, pointer_slot, AQ_A11Y_PATH,
            AQ_A11Y_POINTER_IFACE, pointer_vtable, context);
}
