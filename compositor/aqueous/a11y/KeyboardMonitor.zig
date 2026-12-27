// SPDX-License-Identifier: GPL-3.0-only
//! Pure keyboard-monitoring state machine for the accessibility plan.
//!
//! A compositor integration registers one handle per D-Bus sender, configures
//! that sender, and calls `processKey` with its group-coalesced snapshot. The
//! callback is synchronous and receives the sender handle and event payload;
//! it can be null when only the dispatch decision is needed.
//!
//! The caller supplies the default seat's shared logical keyboard stream.
//! Press decisions are keyed by hardware keycode and survive ungrab and sender
//! removal. Removing a sender removes its future watches/grabs, but never
//! changes the decision for a press that was already consumed.
//!
//! All storage is inline and bounded. In particular, the idle path returns
//! before constructing targets or events and performs no allocation. If all
//! pressed-key slots contain swallowed presses, a new press fails open rather
//! than forgetting a swallowed release; existing swallowed presses are never
//! evicted to make room.

const KeyboardMonitor = @This();

const std = @import("std");
const types = @import("types.zig");

pub const ClientId = types.ClientId;
pub const Decision = types.Decision;
pub const KeySnapshot = types.KeySnapshot;
pub const KeyEvent = types.KeyEvent;
pub const Keystroke = types.Keystroke;

pub const EventCallback = *const fn (
    context: ?*anyopaque,
    client: ClientId,
    event: KeyEvent,
) void;

pub const max_clients = 16;
pub const max_modifier_grabs = 16;
pub const max_keystroke_grabs = 32;
/// Matches the group-coalesced pressed-key bound used by KeyboardGroup.
pub const max_pressed_keys = 32;
pub const max_modifier_timings = max_clients * max_modifier_grabs;

const Client = struct {
    active: bool = false,
    generation: u32 = 0,
    watched: bool = false,
    grab_all: bool = false,
    modifiers: [max_modifier_grabs]u32 = undefined,
    modifier_count: usize = 0,
    keystrokes: [max_keystroke_grabs]Keystroke = undefined,
    keystroke_count: usize = 0,
};

const PressedKey = struct {
    active: bool = false,
    keycode: u32 = 0,
    decision: Decision = .pass,
    /// Set only for a swallowed first press of a grabbed modifier.
    modifier_keysym: u32 = 0,
};

const ModifierTiming = struct {
    active: bool = false,
    keysym: u32 = 0,
    timestamp_ms: u32 = 0,
};

clients: [max_clients]Client = @splat(.{}),
pressed: [max_pressed_keys]PressedKey = @splat(.{}),
modifier_timings: [max_modifier_timings]ModifierTiming = @splat(.{}),
client_count: usize = 0,
pressed_count: usize = 0,

pub fn init(self: *KeyboardMonitor) void {
    self.* = .{};
}

pub fn grabActive(self: *const KeyboardMonitor) bool {
    for (&self.clients) |*client| if (client.active and client.grab_all) return true;
    return false;
}

pub fn needsProcessing(self: *const KeyboardMonitor) bool {
    return self.pressed_count != 0 or self.hasInterestedClient();
}

pub fn watcherCount(self: *const KeyboardMonitor) usize {
    var count: usize = 0;
    for (&self.clients) |*client| if (client.active and (client.watched or client.grab_all)) {
        count += 1;
    };
    return count;
}

/// Register a bounded sender slot. The returned generation makes stale D-Bus
/// cleanup distinguishable from a newer owner of the same slot.
pub fn registerClient(self: *KeyboardMonitor) error{ ClientLimit, ClientIdExhausted }!ClientId {
    var id_exhausted = false;
    for (&self.clients, 0..) |*client, index| {
        if (client.active) continue;
        const generation = client.generation +% 1;
        if (generation == 0) {
            id_exhausted = true;
            continue;
        }
        client.* = .{ .active = true, .generation = generation };
        self.client_count += 1;
        return .{ .slot = @intCast(index), .generation = generation };
    }
    if (id_exhausted) return error.ClientIdExhausted;
    return error.ClientLimit;
}

/// Remove a sender's watches and grabs. Pressed-key decisions are intentionally
/// retained so a later release of an already swallowed press stays swallowed.
pub fn removeClient(self: *KeyboardMonitor, id: ClientId) bool {
    if (id.slot >= max_clients) return false;
    const index: usize = id.slot;
    const client = &self.clients[index];
    if (!client.active or client.generation != id.generation) return false;

    client.active = false;
    client.watched = false;
    client.grab_all = false;
    client.modifier_count = 0;
    client.keystroke_count = 0;
    self.client_count -= 1;
    self.pruneModifierTimings();
    return true;
}

pub fn watchKeyboard(self: *KeyboardMonitor, id: ClientId) error{UnknownClient}!void {
    const client = self.findClient(id) orelse return error.UnknownClient;
    client.watched = true;
}

pub fn unwatchKeyboard(self: *KeyboardMonitor, id: ClientId) error{UnknownClient}!void {
    const client = self.findClient(id) orelse return error.UnknownClient;
    client.watched = false;
}

/// Grab all keys. Like WatchKeyboard, this also opts the sender into KeyEvent
/// delivery; it does not require a separate watch call.
pub fn grabKeyboard(self: *KeyboardMonitor, id: ClientId) error{UnknownClient}!void {
    const client = self.findClient(id) orelse return error.UnknownClient;
    client.grab_all = true;
}

/// Disable grab-all only. Per-sender modifier and keystroke grabs remain active.
pub fn ungrabKeyboard(self: *KeyboardMonitor, id: ClientId) error{UnknownClient}!void {
    const client = self.findClient(id) orelse return error.UnknownClient;
    client.grab_all = false;
}

/// Atomically replace both per-sender grab lists. Invalid oversized requests
/// leave the previous lists untouched.
pub fn setKeyGrabs(
    self: *KeyboardMonitor,
    id: ClientId,
    modifiers: []const u32,
    keystrokes: []const Keystroke,
) error{ UnknownClient, TooManyModifierGrabs, TooManyKeystrokeGrabs }!void {
    const client = self.findClient(id) orelse return error.UnknownClient;
    if (modifiers.len > max_modifier_grabs) return error.TooManyModifierGrabs;
    if (keystrokes.len > max_keystroke_grabs) return error.TooManyKeystrokeGrabs;

    std.mem.copyForwards(u32, client.modifiers[0..modifiers.len], modifiers);
    std.mem.copyForwards(Keystroke, client.keystrokes[0..keystrokes.len], keystrokes);
    client.modifier_count = modifiers.len;
    client.keystroke_count = keystrokes.len;
    self.pruneModifierTimings();
}

/// Process one default-seat logical keyboard snapshot and synchronously emit
/// targeted events.
/// `.grab` and `.modifier_first` both consume normal dispatch; use
/// `Decision.consumes()` for the compositor's `update_state` decision.
pub fn processKey(
    self: *KeyboardMonitor,
    snapshot: KeySnapshot,
    context: ?*anyopaque,
    callback: ?EventCallback,
) Decision {
    // This is the hot idle path. All storage is inline, and returning here
    // avoids even constructing a target list or an event payload.
    if (self.pressed_count == 0 and
        (self.client_count == 0 or !self.hasInterestedClient())) return .pass;

    const existing_index = self.pressedIndex(snapshot.keycode);

    // Snapshot recipients before changing press state. Besides keeping callback
    // delivery targeted to the event's start state, this permits a callback to
    // unregister a sender without invalidating the iteration below.
    var targets: [max_clients]ClientId = undefined;
    const target_count = self.collectTargets(snapshot, targets[0..]);
    const event = KeyEvent.fromSnapshot(snapshot);

    var decision: Decision = .pass;
    if (snapshot.released) {
        if (existing_index) |index| {
            // Releases always follow the press decision, not the current grab
            // configuration. This is what makes ungrab/disconnect safe.
            decision = self.pressed[index].decision;
            self.removePressedAt(index);
        }
    } else if (existing_index) |index| {
        // Group coalescing can produce a duplicate press while a key is held.
        // Keep the original decision rather than re-evaluating a changing grab.
        decision = self.pressed[index].decision;
    } else {
        const grabbed_modifier = self.isGrabbedModifier(snapshot.keysym);
        const double_press = grabbed_modifier and self.isDoublePress(snapshot);
        if (double_press) {
            decision = .pass;
        } else if (self.anyClientShouldGrab(snapshot)) {
            decision = if (grabbed_modifier) .modifier_first else .grab;
        }

        const modifier_keysym = if (decision == .modifier_first) snapshot.keysym else 0;
        const inserted = self.insertPressed(.{
            .active = true,
            .keycode = snapshot.keycode,
            .decision = decision,
            .modifier_keysym = modifier_keysym,
        });
        if (!inserted) {
            // There is no safe release record left to write. Fail open rather
            // than returning a grabbed press whose release would be passed.
            decision = .pass;
        } else if (decision == .modifier_first or double_press) {
            // Refresh on every newly observed modifier press, including the
            // normally processed second press, matching the reference timing.
            self.noteModifierPress(snapshot.keysym, snapshot.timestamp_ms);
        }
    }

    if (callback) |emit| {
        for (targets[0..target_count]) |target| emit(context, target, event);
    }
    return decision;
}

fn findClient(self: *KeyboardMonitor, id: ClientId) ?*Client {
    if (id.slot >= max_clients) return null;
    const index: usize = id.slot;
    const client = &self.clients[index];
    if (!client.active or client.generation != id.generation) return null;
    return client;
}

fn hasInterestedClient(self: *const KeyboardMonitor) bool {
    for (&self.clients) |*client| {
        if (!client.active) continue;
        if (client.watched or client.grab_all or
            client.modifier_count != 0 or client.keystroke_count != 0) return true;
    }
    return false;
}

fn isGrabbedModifier(self: *const KeyboardMonitor, keysym: u32) bool {
    for (&self.clients) |*client| {
        if (!client.active) continue;
        for (client.modifiers[0..client.modifier_count]) |modifier| {
            if (modifier == keysym) return true;
        }
    }
    return false;
}

fn isModifierHeld(self: *const KeyboardMonitor, keysym: u32) bool {
    for (&self.pressed) |*pressed| {
        if (pressed.active and pressed.decision == .modifier_first and
            pressed.modifier_keysym == keysym) return true;
    }
    return false;
}

fn clientShouldGrab(
    self: *const KeyboardMonitor,
    client: *const Client,
    snapshot: KeySnapshot,
) bool {
    if (client.grab_all) return true;
    for (client.modifiers[0..client.modifier_count]) |modifier| {
        if (modifier == snapshot.keysym or self.isModifierHeld(modifier)) return true;
    }
    for (client.keystrokes[0..client.keystroke_count]) |grab| {
        if (types.keystrokeMatches(grab, snapshot)) return true;
    }
    return false;
}

fn anyClientShouldGrab(self: *const KeyboardMonitor, snapshot: KeySnapshot) bool {
    for (&self.clients) |*client| {
        if (client.active and self.clientShouldGrab(client, snapshot)) return true;
    }
    return false;
}

fn collectTargets(
    self: *const KeyboardMonitor,
    snapshot: KeySnapshot,
    targets: []ClientId,
) usize {
    var count: usize = 0;
    for (&self.clients, 0..) |*client, index| {
        if (!client.active) continue;
        // Grabbers receive their grabbed events even without WatchKeyboard.
        if (!client.watched and !self.clientShouldGrab(client, snapshot)) continue;
        targets[count] = .{ .slot = @intCast(index), .generation = client.generation };
        count += 1;
    }
    return count;
}

fn pressedIndex(self: *const KeyboardMonitor, keycode: u32) ?usize {
    for (&self.pressed, 0..) |*pressed, index| {
        if (pressed.active and pressed.keycode == keycode) return index;
    }
    return null;
}

fn removePressedAt(self: *KeyboardMonitor, index: usize) void {
    std.debug.assert(self.pressed[index].active);
    self.pressed[index].active = false;
    self.pressed_count -= 1;
}

fn insertPressed(self: *KeyboardMonitor, pressed: PressedKey) bool {
    if (self.pressed_count >= max_pressed_keys) {
        // A passed press can be forgotten safely: its release is passed even
        // if a grab starts before that release. Never evict a swallowed press.
        var eviction_index: ?usize = null;
        for (self.pressed, 0..) |slot, index| {
            if (slot.active and slot.decision == .pass) {
                eviction_index = index;
                break;
            }
        }
        const index = eviction_index orelse return false;
        self.removePressedAt(index);
    }

    for (&self.pressed) |*slot| {
        if (slot.active) continue;
        slot.* = pressed;
        self.pressed_count += 1;
        return true;
    }
    return false;
}

fn modifierTimingIndex(self: *const KeyboardMonitor, keysym: u32) ?usize {
    for (&self.modifier_timings, 0..) |*timing, index| {
        if (timing.active and timing.keysym == keysym) return index;
    }
    return null;
}

fn isDoublePress(self: *const KeyboardMonitor, snapshot: KeySnapshot) bool {
    const index = self.modifierTimingIndex(snapshot.keysym) orelse return false;
    const timing = self.modifier_timings[index];
    return types.withinRepeatDelay(snapshot.timestamp_ms, timing.timestamp_ms, snapshot.repeat_delay_ms);
}

fn noteModifierPress(self: *KeyboardMonitor, keysym: u32, timestamp_ms: u32) void {
    if (self.modifierTimingIndex(keysym)) |index| {
        self.modifier_timings[index].timestamp_ms = timestamp_ms;
        return;
    }
    for (&self.modifier_timings) |*timing| {
        if (timing.active) continue;
        timing.* = .{ .active = true, .keysym = keysym, .timestamp_ms = timestamp_ms };
        return;
    }

    // This is only a double-press cache, so a full cache may evict an entry;
    // pressed-key release decisions are stored separately and are never here.
    self.modifier_timings[0] = .{ .active = true, .keysym = keysym, .timestamp_ms = timestamp_ms };
}

fn pruneModifierTimings(self: *KeyboardMonitor) void {
    var index: usize = 0;
    while (index < self.modifier_timings.len) : (index += 1) {
        const timing = self.modifier_timings[index];
        if (timing.active and !self.isGrabbedModifier(timing.keysym)) {
            self.modifier_timings[index].active = false;
        }
    }
}

const RecordedEvent = struct {
    client: ClientId,
    event: KeyEvent,
};

const EventLog = struct {
    items: [128]RecordedEvent = undefined,
    len: usize = 0,

    fn emit(context: ?*anyopaque, client: ClientId, event: KeyEvent) void {
        const self: *EventLog = @ptrCast(@alignCast(context.?));
        std.debug.assert(self.len < self.items.len);
        self.items[self.len] = .{ .client = client, .event = event };
        self.len += 1;
    }

    fn clear(self: *EventLog) void {
        self.len = 0;
    }
};

fn testKey(
    keycode: u32,
    keysym: u32,
    released: bool,
    timestamp_ms: u32,
    modifier_mask: u32,
) KeySnapshot {
    return .{
        .keycode = keycode,
        .keysym = keysym,
        .timestamp_ms = timestamp_ms,
        .repeat_delay_ms = 400,
        .modifier_mask = modifier_mask,
        .released = released,
    };
}

fn process(monitor: *KeyboardMonitor, log: *EventLog, snapshot: KeySnapshot) Decision {
    return monitor.processKey(snapshot, log, EventLog.emit);
}

test "watch observes without consuming and grab-all consumes and reports" {
    var monitor: KeyboardMonitor = .{};
    var log: EventLog = .{};
    const watcher = try monitor.registerClient();
    try monitor.watchKeyboard(watcher);

    var snapshot = testKey(30, 'a', false, 100, 0);
    snapshot.unichar = 'a';
    try std.testing.expectEqual(Decision.pass, process(&monitor, &log, snapshot));
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqualDeep(watcher, log.items[0].client);
    try std.testing.expectEqual(@as(u16, 30), log.items[0].event.keycode);
    try std.testing.expectEqual(@as(u32, 'a'), log.items[0].event.keysym);
    try std.testing.expectEqual(@as(u32, 'a'), log.items[0].event.unichar);

    log.clear();
    snapshot.released = true;
    try std.testing.expectEqual(Decision.pass, process(&monitor, &log, snapshot));
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expect(log.items[0].event.released);

    try monitor.unwatchKeyboard(watcher);
    const grabber = try monitor.registerClient();
    try monitor.grabKeyboard(grabber);
    log.clear();
    snapshot = testKey(31, 'b', false, 200, 0);
    try std.testing.expectEqual(Decision.grab, process(&monitor, &log, snapshot));
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqualDeep(grabber, log.items[0].client);

    log.clear();
    snapshot.released = true;
    try std.testing.expectEqual(Decision.grab, process(&monitor, &log, snapshot));
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqualDeep(grabber, log.items[0].client);
}

test "SetKeyGrabs replaces modifier and keystroke sets atomically" {
    var monitor: KeyboardMonitor = .{};
    const client = try monitor.registerClient();
    const shift_l = 0xffe1;
    const ctrl_mask = 0x4;
    try monitor.setKeyGrabs(client, &.{shift_l}, &.{
        .{ .keysym = 'a', .modifier_mask = ctrl_mask },
    });

    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, false, 1000, 0), null, null));
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, true, 1001, 0), null, null));
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', false, 1002, ctrl_mask), null, null));
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', true, 1003, ctrl_mask), null, null));

    const too_many: [max_modifier_grabs + 1]u32 = @splat(1);
    try std.testing.expectError(error.TooManyModifierGrabs, monitor.setKeyGrabs(client, &too_many, &.{}));
    // A rejected replacement did not erase the old modifier grab.
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, false, 1500, 0), null, null));
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, true, 1501, 0), null, null));

    try monitor.setKeyGrabs(client, &.{}, &.{});
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'a', false, 1600, ctrl_mask), null, null));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'a', true, 1601, ctrl_mask), null, null));
}

test "held grabbed modifier grabs chords and preserves both releases" {
    var monitor: KeyboardMonitor = .{};
    const client = try monitor.registerClient();
    const shift_l = 0xffe1;
    try monitor.setKeyGrabs(client, &.{shift_l}, &.{});

    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, false, 1000, 0), null, null));
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', false, 1001, 1), null, null));
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', true, 1002, 1), null, null));
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, true, 1003, 0), null, null));
}

test "grabbed modifier double press passes only within the repeat-delay window" {
    var monitor: KeyboardMonitor = .{};
    const client = try monitor.registerClient();
    const shift_l = 0xffe1;
    try monitor.setKeyGrabs(client, &.{shift_l}, &.{});

    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, false, 1000, 0), null, null));
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, true, 1100, 0), null, null));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(42, shift_l, false, 1200, 0), null, null));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(42, shift_l, true, 1300, 0), null, null));

    // The second press refreshed the timing window; this press is too late.
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, false, 1700, 0), null, null));
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, true, 1800, 0), null, null));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(42, shift_l, false, 1850, 0), null, null));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(42, shift_l, true, 1900, 0), null, null));
}

test "release stays grabbed after ungrab and after sender disconnect" {
    var monitor: KeyboardMonitor = .{};
    const client = try monitor.registerClient();
    try monitor.grabKeyboard(client);

    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', false, 100, 0), null, null));
    try monitor.ungrabKeyboard(client);
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', true, 101, 0), null, null));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'a', false, 102, 0), null, null));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'a', true, 103, 0), null, null));

    const disconnected = try monitor.registerClient();
    try monitor.grabKeyboard(disconnected);
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(31, 'b', false, 200, 0), null, null));
    try std.testing.expect(monitor.removeClient(disconnected));
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(31, 'b', true, 201, 0), null, null));
    try std.testing.expectError(error.UnknownClient, monitor.watchKeyboard(disconnected));
    try std.testing.expect(!monitor.removeClient(disconnected));
}

test "ungrab leaves per-sender keystroke grabs active" {
    var monitor: KeyboardMonitor = .{};
    const client = try monitor.registerClient();
    const ctrl_mask = 0x4;
    try monitor.setKeyGrabs(client, &.{}, &.{
        .{ .keysym = 'a', .modifier_mask = ctrl_mask },
    });
    try monitor.grabKeyboard(client);

    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', false, 100, ctrl_mask), null, null));
    try monitor.ungrabKeyboard(client);
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', true, 101, ctrl_mask), null, null));
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', false, 102, ctrl_mask), null, null));
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(30, 'a', true, 103, ctrl_mask), null, null));
}

test "disconnect stops future modifier chords but not old swallowed releases" {
    var monitor: KeyboardMonitor = .{};
    const client = try monitor.registerClient();
    const shift_l = 0xffe1;
    try monitor.setKeyGrabs(client, &.{shift_l}, &.{});

    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, false, 1000, 0), null, null));
    try std.testing.expect(monitor.removeClient(client));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'a', false, 1001, 1), null, null));
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, true, 1002, 0), null, null));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'a', true, 1003, 1), null, null));
}

test "grab changes do not rewrite decisions for keys already held" {
    var monitor: KeyboardMonitor = .{};
    const client = try monitor.registerClient();
    try monitor.watchKeyboard(client);

    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'a', false, 100, 0), null, null));
    try monitor.grabKeyboard(client);
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'a', true, 101, 0), null, null));

    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(31, 'b', false, 102, 0), null, null));
    try monitor.ungrabKeyboard(client);
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(31, 'b', true, 103, 0), null, null));
}

test "no client or interested watcher is an allocation-free pass path" {
    var monitor: KeyboardMonitor = .{};
    var log: EventLog = .{};
    const snapshot = testKey(30, 'a', false, 100, 0);
    try std.testing.expectEqual(Decision.pass, process(&monitor, &log, snapshot));
    try std.testing.expectEqual(@as(usize, 0), log.len);
    try std.testing.expectEqual(@as(usize, 0), monitor.pressed_count);

    // A registered but completely inactive sender has the same cheap path.
    _ = try monitor.registerClient();
    try std.testing.expectEqual(Decision.pass, process(&monitor, &log, snapshot));
    try std.testing.expectEqual(@as(usize, 0), log.len);
    try std.testing.expectEqual(@as(usize, 0), monitor.pressed_count);
}

test "hardware keycode preserves decisions through layout changes and duplicate presses" {
    var monitor: KeyboardMonitor = .{};
    const client = try monitor.registerClient();
    try monitor.watchKeyboard(client);

    // A duplicate group-coalesced press keeps the original pass decision even
    // if the layout supplies a different keysym for the same hardware key.
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'a', false, 100, 0), null, null));
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'A', false, 101, 0), null, null));
    try monitor.grabKeyboard(client);
    try std.testing.expectEqual(Decision.pass, monitor.processKey(testKey(30, 'A', true, 102, 0), null, null));

    // The same rule applies in the consuming direction after a layout change.
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(31, 'b', false, 103, 0), null, null));
    try std.testing.expectEqual(Decision.grab, monitor.processKey(testKey(31, 'B', true, 104, 0), null, null));
}

test "client and grab bounds reject excess without partial replacement" {
    var monitor: KeyboardMonitor = .{};
    var clients: [max_clients]ClientId = undefined;
    for (0..max_clients) |index| clients[index] = try monitor.registerClient();
    try std.testing.expectError(error.ClientLimit, monitor.registerClient());

    const client = clients[0];
    const shift_l = 0xffe1;
    try monitor.setKeyGrabs(client, &.{shift_l}, &.{});
    const too_many_modifiers: [max_modifier_grabs + 1]u32 = @splat(1);
    try std.testing.expectError(error.TooManyModifierGrabs, monitor.setKeyGrabs(client, &too_many_modifiers, &.{}));
    const too_many_keystrokes: [max_keystroke_grabs + 1]Keystroke = @splat(.{ .keysym = 'a', .modifier_mask = 0 });
    try std.testing.expectError(error.TooManyKeystrokeGrabs, monitor.setKeyGrabs(client, &.{}, &too_many_keystrokes));

    // Both failed replacements preserved the original modifier list.
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, false, 1000, 0), null, null));
    try std.testing.expectEqual(Decision.modifier_first, monitor.processKey(testKey(42, shift_l, true, 1001, 0), null, null));

    try std.testing.expect(monitor.removeClient(client));
    const replacement = try monitor.registerClient();
    try std.testing.expectEqual(client.slot, replacement.slot);
    try std.testing.expect(client.generation != replacement.generation);
    try std.testing.expectError(error.UnknownClient, monitor.watchKeyboard(client));
}

test {
    _ = @import("types.zig");
}
