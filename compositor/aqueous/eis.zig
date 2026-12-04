// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

//! Hand-written extern bindings for the subset of libeis (libeis-1.0 >= 1.3)
//! used by input capture. libeis is a C platform library (like wlroots and
//! GTK); only the integration boundary is declared here. The compositor is
//! the EIS server: it publishes devices and sends captured events to the
//! passive libei client that received the connection fd from the portal.
//!
//! Ownership rules (from libeis.h):
//! - eis_new returns a context with refcount 1; eis_unref drops it.
//! - eis_backend_fd_add_client returns a fresh fd owned by the caller.
//! - eis_device_new_keymap dups the keymap fd; the caller may close its copy.
//! - eis_get_event returns a referenced event; eis_event_unref releases it.
//! - Regions/keymaps/devices created with *_new are returned with refcount 1.

pub const Eis = opaque {};
pub const EisClient = opaque {};
pub const EisSeat = opaque {};
pub const EisDevice = opaque {};
pub const EisRegion = opaque {};
pub const EisKeymap = opaque {};
pub const EisEvent = opaque {};

// enum eis_event_type
pub const EVENT_CLIENT_CONNECT: c_int = 1;
pub const EVENT_CLIENT_DISCONNECT: c_int = 2;
pub const EVENT_SEAT_BIND: c_int = 3;
pub const EVENT_DEVICE_CLOSED: c_int = 4;
pub const EVENT_DEVICE_READY: c_int = 5;
pub const EVENT_SEAT_DEVICE_REQUESTED: c_int = 6;
pub const EVENT_PONG: c_int = 90;
pub const EVENT_SYNC: c_int = 91;
pub const EVENT_FRAME: c_int = 100;
pub const EVENT_DEVICE_START_EMULATING: c_int = 200;
pub const EVENT_DEVICE_STOP_EMULATING: c_int = 201;

// enum eis_device_capability
pub const CAP_POINTER: c_int = 1 << 0;
pub const CAP_POINTER_ABSOLUTE: c_int = 1 << 1;
pub const CAP_KEYBOARD: c_int = 1 << 2;
pub const CAP_TOUCH: c_int = 1 << 3;
pub const CAP_SCROLL: c_int = 1 << 4;
pub const CAP_BUTTON: c_int = 1 << 5;

// enum eis_device_type
pub const DEVICE_TYPE_VIRTUAL: c_int = 1;
pub const DEVICE_TYPE_PHYSICAL: c_int = 2;

// enum eis_keymap_type
pub const KEYMAP_TYPE_XKB: c_int = 1;

pub extern fn eis_new(user_data: ?*anyopaque) ?*Eis;
pub extern fn eis_ref(eis: *Eis) ?*Eis;
pub extern fn eis_unref(eis: *Eis) ?*Eis;
pub extern fn eis_setup_backend_fd(eis: *Eis) c_int;
pub extern fn eis_backend_fd_add_client(eis: *Eis) c_int;
pub extern fn eis_get_fd(eis: *Eis) c_int;
pub extern fn eis_dispatch(eis: *Eis) c_int;
pub extern fn eis_get_event(eis: *Eis) ?*EisEvent;
pub extern fn eis_event_unref(event: *EisEvent) ?*EisEvent;
pub extern fn eis_event_get_type(event: *EisEvent) c_int;
pub extern fn eis_event_get_client(event: *EisEvent) ?*EisClient;
pub extern fn eis_event_get_seat(event: *EisEvent) ?*EisSeat;
pub extern fn eis_event_get_device(event: *EisEvent) ?*EisDevice;
pub extern fn eis_event_seat_has_capability(event: *EisEvent, cap: c_int) bool;

pub extern fn eis_client_connect(client: *EisClient) void;
pub extern fn eis_client_disconnect(client: *EisClient) void;
pub extern fn eis_client_set_user_data(client: *EisClient, data: ?*anyopaque) void;
pub extern fn eis_client_get_user_data(client: *EisClient) ?*anyopaque;
pub extern fn eis_client_new_seat(client: *EisClient, name: [*:0]const u8) ?*EisSeat;
pub extern fn eis_client_is_sender(client: *EisClient) bool;

pub extern fn eis_seat_ref(seat: *EisSeat) ?*EisSeat;
pub extern fn eis_seat_unref(seat: *EisSeat) ?*EisSeat;
pub extern fn eis_seat_configure_capability(seat: *EisSeat, cap: c_int) void;
pub extern fn eis_seat_add(seat: *EisSeat) void;
pub extern fn eis_seat_remove(seat: *EisSeat) void;
pub extern fn eis_seat_set_user_data(seat: *EisSeat, data: ?*anyopaque) void;
pub extern fn eis_seat_get_user_data(seat: *EisSeat) ?*anyopaque;
pub extern fn eis_seat_new_device(seat: *EisSeat) ?*EisDevice;

pub extern fn eis_device_ref(device: *EisDevice) ?*EisDevice;
pub extern fn eis_device_unref(device: *EisDevice) ?*EisDevice;
pub extern fn eis_device_configure_type(device: *EisDevice, kind: c_int) void;
pub extern fn eis_device_configure_name(device: *EisDevice, name: [*:0]const u8) void;
pub extern fn eis_device_configure_capability(device: *EisDevice, cap: c_int) void;
pub extern fn eis_device_set_user_data(device: *EisDevice, data: ?*anyopaque) void;
pub extern fn eis_device_get_user_data(device: *EisDevice) ?*anyopaque;
pub extern fn eis_device_new_region(device: *EisDevice) ?*EisRegion;
pub extern fn eis_device_new_keymap(device: *EisDevice, kind: c_int, fd: c_int, size: usize) ?*EisKeymap;
pub extern fn eis_device_add(device: *EisDevice) void;
pub extern fn eis_device_remove(device: *EisDevice) void;
pub extern fn eis_device_resume(device: *EisDevice) void;
pub extern fn eis_device_pause(device: *EisDevice) void;

pub extern fn eis_region_set_size(region: *EisRegion, w: u32, h: u32) void;
pub extern fn eis_region_set_offset(region: *EisRegion, x: u32, y: u32) void;
pub extern fn eis_region_set_physical_scale(region: *EisRegion, scale: f64) void;
pub extern fn eis_region_add(region: *EisRegion) void;
pub extern fn eis_region_unref(region: *EisRegion) ?*EisRegion;

pub extern fn eis_keymap_add(keymap: *EisKeymap) void;
pub extern fn eis_keymap_unref(keymap: *EisKeymap) ?*EisKeymap;

pub extern fn eis_device_start_emulating(device: *EisDevice, sequence: u32) void;
pub extern fn eis_device_stop_emulating(device: *EisDevice) void;
pub extern fn eis_device_frame(device: *EisDevice, time_usec: u64) void;
pub extern fn eis_device_pointer_motion(device: *EisDevice, x: f64, y: f64) void;
pub extern fn eis_device_pointer_motion_absolute(device: *EisDevice, x: f64, y: f64) void;
pub extern fn eis_device_button_button(device: *EisDevice, button: u32, is_press: bool) void;
pub extern fn eis_device_scroll_delta(device: *EisDevice, x: f64, y: f64) void;
pub extern fn eis_device_scroll_discrete(device: *EisDevice, x: i32, y: i32) void;
pub extern fn eis_device_scroll_stop(device: *EisDevice, stop_x: bool, stop_y: bool) void;
pub extern fn eis_device_scroll_cancel(device: *EisDevice, cancel_x: bool, cancel_y: bool) void;
pub extern fn eis_device_keyboard_key(device: *EisDevice, keycode: u32, is_press: bool) void;
pub extern fn eis_device_keyboard_send_xkb_modifiers(device: *EisDevice, depressed: u32, latched: u32, locked: u32, group: u32) void;
