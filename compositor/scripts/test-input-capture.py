#!/usr/bin/env python3
"""Private InputCapture acceptance: real Pearl backend + headless Aqueous +
real xdg-desktop-portal contract shapes + a passive libei receiver.

Never uses the host display, input devices or session bus. Requires a
diagnostic compositor build (-Dinput-capture-testing=true) and the Pearl
portal backend binary.
"""
import argparse
import ctypes
import faulthandler
faulthandler.enable()
import os
from pathlib import Path
import select
import socket
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
PEARL = ROOT.parent.parent / 'pearl'

IC = 'org.freedesktop.impl.portal.InputCapture'
SESSION_IFACE = 'org.freedesktop.impl.portal.Session'
DESKTOP = '/org/freedesktop/portal/desktop'


def load_libei():
    lib = ctypes.CDLL('libei.so.1')
    def sig(name, restype, *argtypes):
        f = getattr(lib, name)
        f.restype = restype
        f.argtypes = argtypes
        return f
    p = ctypes.c_void_p
    return lib, {
        'new_receiver': sig('ei_new_receiver', p, p),
        'setup_fd': sig('ei_setup_backend_fd', ctypes.c_int, p, ctypes.c_int),
        'get_fd': sig('ei_get_fd', ctypes.c_int, p),
        'dispatch': sig('ei_dispatch', ctypes.c_int, p),
        'get_event': sig('ei_get_event', p, p),
        'event_type': sig('ei_event_get_type', ctypes.c_int, p),
        'event_unref': sig('ei_event_unref', p, p),
        'event_device': sig('ei_event_get_device', p, p),
        'event_seat': sig('ei_event_get_seat', p, p),
        'sequence': sig('ei_event_emulating_get_sequence', ctypes.c_uint32, p),
        'dx': sig('ei_event_pointer_get_dx', ctypes.c_double, p),
        'dy': sig('ei_event_pointer_get_dy', ctypes.c_double, p),
        'key': sig('ei_event_keyboard_get_key', ctypes.c_uint32, p),
        'key_press': sig('ei_event_keyboard_get_key_is_press', ctypes.c_bool, p),
        'bind': sig('ei_seat_bind_capabilities', None, p),
        'seat_ref': sig('ei_seat_ref', p, p),
        'device_ref': sig('ei_device_ref', p, p),
        'seat_unref': sig('ei_seat_unref', p, p),
        'device_unref': sig('ei_device_unref', p, p),
        'unref': sig('ei_unref', p, p),
    }


class EiReceiver:
    CONNECT, DISCONNECT, SEAT_ADDED, SEAT_REMOVED, DEVICE_ADDED, DEVICE_REMOVED, DEVICE_PAUSED, DEVICE_RESUMED = 1, 2, 3, 4, 5, 6, 7, 8
    FRAME, START_EMULATING, STOP_EMULATING, MOTION, KEY = 100, 200, 201, 300, 700

    def __init__(self, fd):
        self.lib, self.fn = load_libei()
        self.ctx = self.fn['new_receiver'](None)
        assert self.ctx
        assert self.fn['setup_fd'](self.ctx, fd) == 0
        self.fd = self.fn['get_fd'](self.ctx)
        self.events = []
        self.devices = []
        self.seats = []

    def pump(self, timeout=0.2):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            readable, _, _ = select.select([self.fd], [], [], max(0, deadline - time.monotonic()))
            if not readable:
                break
            if self.fn['dispatch'](self.ctx) < 0:
                break
            while True:
                ev = self.fn['get_event'](self.ctx)
                if not ev:
                    break
                kind = self.fn['event_type'](ev)
                if kind == self.SEAT_ADDED:
                    seat = self.fn['event_seat'](ev)
                    self.fn['seat_ref'](seat)
                    self.seats.append(seat)
                    # pointer | keyboard | scroll | button, NULL-terminated
                    self.fn['bind'](seat, ctypes.c_int(1), ctypes.c_int(4), ctypes.c_int(16), ctypes.c_int(32), None)
                elif kind == self.DEVICE_ADDED:
                    device = self.fn['event_device'](ev)
                    self.fn['device_ref'](device)
                    self.devices.append(device)
                elif kind == self.START_EMULATING:
                    self.events.append(('start', self.fn['sequence'](ev)))
                elif kind == self.STOP_EMULATING:
                    self.events.append(('stop', None))
                elif kind == self.MOTION:
                    self.events.append(('motion', self.fn['dx'](ev), self.fn['dy'](ev)))
                elif kind == self.KEY:
                    self.events.append(('key', self.fn['key'](ev), self.fn['key_press'](ev)))
                self.fn['event_unref'](ev)

    def wait(self, kind, timeout=5):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.pump(0.1)
            for e in self.events:
                if e[0] == kind:
                    return e
            time.sleep(0.01)
        raise AssertionError(f'libei event {kind} not received; events={self.events}')

    def close(self):
        for d in self.devices:
            self.fn['device_unref'](d)
        for s in self.seats:
            self.fn['seat_unref'](s)
        self.fn['unref'](self.ctx)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compositor', type=Path, default=ROOT / 'zig-out/bin/aqueous')
    parser.add_argument('--portal', type=Path, default=PEARL / 'zig-out/bin/xdg-desktop-portal-pearl')
    args = parser.parse_args()
    assert args.compositor.is_file(), args.compositor
    assert args.portal.is_file(), args.portal

    import gi
    gi.require_version('Gio', '2.0')
    gi.require_version('GioUnix', '2.0')
    gi.require_version('GLib', '2.0')
    from gi.repository import Gio, GLib, GioUnix

    work = Path(tempfile.mkdtemp(prefix='aqueous-input-capture-'))
    print(f'Artifacts: {work}', flush=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith(('AQUEOUS_', 'WLR_'))}
    for key in ('DISPLAY', 'WAYLAND_DISPLAY', 'WAYLAND_SOCKET', 'LD_PRELOAD', 'DBUS_SESSION_BUS_ADDRESS'):
        env.pop(key, None)
    for name in ('runtime', 'config', 'home', 'state', 'cache'):
        (work / name).mkdir(mode=0o700)
    env.update(XDG_RUNTIME_DIR=str(work / 'runtime'), XDG_CONFIG_HOME=str(work / 'config'),
               HOME=str(work / 'home'), XDG_STATE_HOME=str(work / 'state'), XDG_CACHE_HOME=str(work / 'cache'),
               XDG_CONFIG_DIRS=str(work / 'config'), WLR_BACKENDS='headless', WLR_HEADLESS_OUTPUTS='1',
               WLR_RENDERER='pixman', GDK_BACKEND='wayland', GTK_A11Y='none', GSK_RENDERER='cairo',
               GIO_USE_VFS='local', GSETTINGS_BACKEND='memory')
    bus_address = 'unix:path=' + str(work / 'runtime' / 'bus')
    (work / 'bus.conf').write_text(
        '<busconfig><type>session</type><listen>' + bus_address + '</listen>'
        '<auth>EXTERNAL</auth><policy context="default"><allow own="*"/>'
        '<allow send_destination="*"/><allow receive_sender="*"/></policy></busconfig>')
    env['DBUS_SESSION_BUS_ADDRESS'] = bus_address
    env['DBUS_SYSTEM_BUS_ADDRESS'] = 'unix:path=' + str(work / 'runtime' / 'no-system-bus')
    bus_log = (work / 'bus.log').open('w')
    bus_proc = subprocess.Popen(['dbus-daemon', '--nofork', '--config-file=' + str(work / 'bus.conf')],
                                env=env, stdout=bus_log, stderr=bus_log)
    deadline = time.monotonic() + 5
    while not (work / 'runtime' / 'bus').is_socket():
        assert time.monotonic() < deadline and bus_proc.poll() is None, 'private bus failed'
        time.sleep(0.01)

    flags = Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION
    bus = Gio.DBusConnection.new_for_address_sync(bus_address, flags, None, None)

    def pump():
        while GLib.MainContext.default().pending():
            GLib.MainContext.default().iteration(False)
    bus.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus', 'org.freedesktop.DBus', 'RequestName',
                  GLib.Variant('(su)', ('org.freedesktop.portal.Desktop', 4)), GLib.VariantType.new('(u)'), 0, 3000, None)

    backend_log = (work / 'backend.log').open('w')

    control, child_control = socket.socketpair()
    control.settimeout(5)
    comp_log = (work / 'compositor.log').open('w')
    compositor = subprocess.Popen(
        [str(args.compositor.resolve()), '-no-xwayland', '-log-level', 'error',
         '-input-capture-test-fd', str(child_control.fileno()),
         '-c', 'printf %s "$AQUEOUS_SOCKET" > "$XDG_RUNTIME_DIR/endpoint"; printf %s "$WAYLAND_DISPLAY" > "$XDG_RUNTIME_DIR/display"'],
        env=env, pass_fds=[child_control.fileno()], stdout=comp_log, stderr=comp_log)
    child_control.close()

    def wait(predicate, message, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            assert compositor.poll() is None, f'compositor exited: {(work / "compositor.log").read_text()}'
            pump()
            value = predicate()
            if value:
                return value
            time.sleep(0.02)
        raise AssertionError(message)

    endpoint = Path(wait(lambda: (work / 'runtime' / 'endpoint').read_text().strip()
                         if (work / 'runtime' / 'endpoint').exists() else None, 'compositor endpoint'))
    display = wait(lambda: (work / 'runtime' / 'display').read_text().strip()
                   if (work / 'runtime' / 'display').exists() else None, 'compositor display')
    env['AQUEOUS_SOCKET'] = str(endpoint)
    env['WAYLAND_DISPLAY'] = display
    backend = subprocess.Popen([str(args.portal.resolve())], env=env, stdout=backend_log, stderr=backend_log)

    def wait_backend(predicate, message, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            assert backend.poll() is None, f'backend exited: {(work / "backend.log").read_text()}'
            pump()
            value = predicate()
            if value:
                return value
            time.sleep(0.02)
        raise AssertionError(message)

    def inject(command):
        control.sendall((command + '\n').encode())
        assert control.recv(64) == b'ok\n', command

    inject(f'owner {backend.pid}')

    def call(iface, member, params, timeout=8000):
        pump()
        return bus.call_sync('org.freedesktop.impl.portal.desktop.pearl', DESKTOP, iface, member,
                             params, None, 0, timeout, None)

    def call_error(iface, member, params, fragment):
        try:
            call(iface, member, params)
        except GLib.Error as error:
            assert fragment in str(error), error
            return
        raise AssertionError(f'expected {fragment}')

    session_path = DESKTOP + '/session/test/capture'
    request_path = DESKTOP + '/request/test/capture'
    signals = []
    bus.signal_subscribe('org.freedesktop.impl.portal.desktop.pearl', IC, None, session_path, None,
                         Gio.DBusSignalFlags.NONE, lambda *a: signals.append((a[4], a[5].unpack()[1])))

    def wait_signal(name, timeout=8):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            pump()
            for s in signals:
                if s[0] == name:
                    return s[1]
            time.sleep(0.02)
        raise AssertionError(f'signal {name} not received; signals={signals}')

    # Authorization rides the backend's retry timer; wait for the bridge.
    def bridge_ready():
        try:
            call(IC, 'CreateSession2', GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', {})), timeout=2000)
            return True
        except GLib.Error:
            return False
    wait_backend(bridge_ready, 'InputCapture bridge never became available', timeout=20)
    print('PASS bridge authorization through the capability bootstrap', flush=True)

    # Start requires physical-keyboard approval; a virtual keyboard cannot approve.
    start_params = GLib.Variant('(oossa{sv})', (request_path, session_path, 'org.example.Capture', '',
                                                {'capabilities': GLib.Variant('u', 2)}))
    result = []
    bus.call('org.freedesktop.impl.portal.desktop.pearl', DESKTOP, IC, 'Start', start_params, None, 0, 20000, None,
             lambda conn, res, data: result.append(conn.call_finish(res)), None)
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        pump()
        if result:
            break
        time.sleep(0.02)
    assert not result, 'Start completed without approval'
    inject('key 1 28 1')  # virtual Enter must not approve
    inject('key 1 28 0')
    time.sleep(0.3)
    pump()
    assert not result, 'virtual keyboard approved capture'
    inject('key 0 1 1')   # physical Escape cancels
    inject('key 0 1 0')
    wait(lambda: result, 'Escape did not cancel Start')
    assert result[0].unpack() == (1, {}), result[0].unpack()
    print('PASS physical-keyboard-only approval and Escape cancellation', flush=True)

    # Approve a fresh session with physical Enter.
    bus.call_sync('org.freedesktop.impl.portal.desktop.pearl', session_path, SESSION_IFACE, 'Close', None, None, 0, 3000, None)
    signals.clear()
    call(IC, 'CreateSession2', GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', {})))
    result = []
    bus.call('org.freedesktop.impl.portal.desktop.pearl', DESKTOP, IC, 'Start', start_params, None, 0, 20000, None,
             lambda conn, res, data: result.append(conn.call_finish(res)), None)
    time.sleep(0.3)
    inject('key 0 28 1')
    inject('key 0 28 0')
    wait(lambda: result, 'Enter did not approve Start')
    response, results = result[0].unpack()
    assert response == 0 and results['capabilities'] == 2 and results['clipboard_enabled'] is False, (response, results)
    print('PASS Start approval, capabilities subset and clipboard default', flush=True)

    # ConnectToEIS transfers a real fd; run a passive libei receiver on it.
    reply, fd_list = bus.call_with_unix_fd_list_sync(
        'org.freedesktop.impl.portal.desktop.pearl', DESKTOP, IC, 'ConnectToEIS',
        GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', {})),
        GLib.VariantType.new('(h)'), 0, 5000, None, None)
    ei_fd = fd_list.get(reply.unpack()[0])
    receiver = EiReceiver(ei_fd)
    receiver.pump(1.0)
    assert receiver.devices, 'no EI device published'
    print('PASS ConnectToEIS fd handoff and EI handshake', flush=True)

    zones_reply = call(IC, 'GetZones', GLib.Variant('(oosa{sv})', (request_path + 'z', session_path, 'org.example.Capture', {})))
    zones_results = zones_reply.unpack()[1]
    zones = zones_results['zones']
    zone_set = zones_results['zone_set']
    assert zones and zone_set != 0, zones_results
    width, height, x, y = zones[0]
    barrier = {'barrier_id': GLib.Variant('u', 7), 'position': GLib.Variant('(iiii)', (x + width, y, x + width, y + height))}
    barriers_reply = call(IC, 'SetPointerBarriers', GLib.Variant('(oosa{sv}aa{sv}u)',
                          (request_path + 'b', session_path, 'org.example.Capture', {}, [barrier], zone_set)))
    assert barriers_reply.unpack()[1]['failed_barriers'] == [], barriers_reply.unpack()
    # Interior/shared and diagonal barriers are denied.
    bad = [
        {'barrier_id': GLib.Variant('u', 8), 'position': GLib.Variant('(iiii)', (x + 10, y + 10, x + 20, y + 20))},
        {'barrier_id': GLib.Variant('u', 9), 'position': GLib.Variant('(iiii)', (x + width + 5, y, x + width + 5, y + height))},
    ]
    bad_reply = call(IC, 'SetPointerBarriers', GLib.Variant('(oosa{sv}aa{sv}u)',
                     (request_path + 'b2', session_path, 'org.example.Capture', {}, [barrier, *bad], zone_set)))
    assert set(bad_reply.unpack()[1]['failed_barriers']) == {8, 9}, bad_reply.unpack()
    print('PASS logical zones and barrier validation', flush=True)

    assert call(IC, 'Enable', GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', {}))).unpack() == (0, {})
    inject(f'warp {x + width - 10} {y + height // 2}')
    inject('motion 50 0')
    activated = wait_signal('Activated')
    assert activated['barrier_id'] == 7 and activated['activation_id'] != 0, activated
    start = receiver.wait('start')
    assert start[1] == activated['activation_id'], (start, activated)
    # The crossing event itself is consumed by activation; the next motion is
    # forwarded to the receiver.
    inject('motion 5 0')
    motion = receiver.wait('motion')
    assert motion[1] == 5.0 and motion[2] == 0.0, motion
    print('PASS barrier activation, activation_id/EIS sequence sync and captured motion', flush=True)

    release_options = {'activation_id': GLib.Variant('u', activated['activation_id']),
                       'cursor_position': GLib.Variant('(dd)', (float(x + width - 10), float(y + height // 2)))}
    assert call(IC, 'Release', GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', release_options))).unpack() == (0, {})
    wait_signal('Deactivated')
    receiver.wait('stop')
    # Stale release ids are rejected with a portal error response, not a D-Bus error.
    stale = call(IC, 'Release', GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', release_options)))
    assert stale.unpack()[0] == 2, stale.unpack()
    print('PASS Release, cursor suggestion and stale activation rejection', flush=True)

    # Emergency chord releases an active capture and suspends the session.
    signals.clear()
    receiver.events.clear()
    inject('motion 50 0')
    wait_signal('Activated')
    receiver.wait('start')
    inject('key 0 29 1')   # Control_L
    inject('key 0 56 1')   # Alt_L
    inject('key 0 1 1')    # Escape
    inject('key 0 1 0')
    inject('key 0 56 0')
    inject('key 0 29 0')
    wait_signal('Disabled')
    print('PASS emergency Ctrl+Alt+Escape suspension', flush=True)

    # Re-enable works after suspension; Disable is explicit and silent.
    assert call(IC, 'Enable', GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', {}))).unpack() == (0, {})
    assert call(IC, 'Disable', GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', {}))).unpack() == (0, {})
    assert call(IC, 'Enable', GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', {}))).unpack() == (0, {})
    bus.call_sync('org.freedesktop.impl.portal.desktop.pearl', session_path, SESSION_IFACE, 'Close', None, None, 0, 3000, None)
    call_error(IC, 'Enable', GLib.Variant('(osa{sv})', (session_path, 'org.example.Capture', {})), 'InvalidArgument')
    print('PASS enable/disable cycles and session teardown', flush=True)

    # Keyboard capture: a caps=3 session forwards physical keys over EI.
    kb_session = DESKTOP + '/session/test/capture_kb'
    kb_signals = []
    bus.signal_subscribe('org.freedesktop.impl.portal.desktop.pearl', IC, None, kb_session, None,
                         Gio.DBusSignalFlags.NONE, lambda *a: kb_signals.append((a[4], a[5].unpack()[1])))
    call(IC, 'CreateSession2', GLib.Variant('(osa{sv})', (kb_session, 'org.example.Capture', {})))
    result = []
    bus.call('org.freedesktop.impl.portal.desktop.pearl', DESKTOP, IC, 'Start',
             GLib.Variant('(oossa{sv})', (request_path + 'kb', kb_session, 'org.example.Capture', '',
                                          {'capabilities': GLib.Variant('u', 3)})), None, 0, 20000, None,
             lambda conn, res, data: result.append(conn.call_finish(res)), None)
    time.sleep(0.3)
    inject('key 0 28 1')
    inject('key 0 28 0')
    wait(lambda: result, 'keyboard Start not approved')
    assert result[0].unpack()[1]['capabilities'] == 3
    reply, fd_list = bus.call_with_unix_fd_list_sync(
        'org.freedesktop.impl.portal.desktop.pearl', DESKTOP, IC, 'ConnectToEIS',
        GLib.Variant('(osa{sv})', (kb_session, 'org.example.Capture', {})),
        GLib.VariantType.new('(h)'), 0, 5000, None, None)
    kb_receiver = EiReceiver(fd_list.get(reply.unpack()[0]))
    kb_receiver.pump(1.0)
    zones_reply = call(IC, 'GetZones', GLib.Variant('(oosa{sv})', (request_path + 'kbz', kb_session, 'org.example.Capture', {})))
    zr = zones_reply.unpack()[1]
    w, h, zx, zy = zr['zones'][0]
    call(IC, 'SetPointerBarriers', GLib.Variant('(oosa{sv}aa{sv}u)',
         (request_path + 'kbb', kb_session, 'org.example.Capture', {},
          [{'barrier_id': GLib.Variant('u', 11), 'position': GLib.Variant('(iiii)', (zx + w, zy, zx + w, zy + h))}], zr['zone_set'])))
    assert call(IC, 'Enable', GLib.Variant('(osa{sv})', (kb_session, 'org.example.Capture', {}))).unpack() == (0, {})
    inject(f'warp {zx + w - 10} {zy + h // 2}')
    inject('motion 50 0')
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        pump()
        if any(s[0] == 'Activated' for s in kb_signals):
            break
        time.sleep(0.02)
    assert any(s[0] == 'Activated' for s in kb_signals), kb_signals
    kb_receiver.wait('start')
    inject('key 0 30 1')
    inject('key 0 30 0')
    key_event = kb_receiver.wait('key')
    assert key_event[1] == 30 and key_event[2] is True, key_event
    assert call(IC, 'Disable', GLib.Variant('(osa{sv})', (kb_session, 'org.example.Capture', {}))).unpack() == (0, {})
    bus.call_sync('org.freedesktop.impl.portal.desktop.pearl', kb_session, SESSION_IFACE, 'Close', None, None, 0, 3000, None)
    kb_receiver.close()
    print('PASS keyboard capability capture and EI key delivery', flush=True)

    # Persistence: R remembers a mode-2 grant; restore_data skips approval.
    persist_session = DESKTOP + '/session/test/capture_persist'
    call(IC, 'CreateSession2', GLib.Variant('(osa{sv})', (persist_session, 'org.example.Persist', {})))
    result = []
    bus.call('org.freedesktop.impl.portal.desktop.pearl', DESKTOP, IC, 'Start',
             GLib.Variant('(oossa{sv})', (request_path + 'p', persist_session, 'org.example.Persist', '',
                                          {'capabilities': GLib.Variant('u', 2), 'persist_mode': GLib.Variant('u', 2)})), None, 0, 20000, None,
             lambda conn, res, data: result.append(conn.call_finish(res)), None)
    time.sleep(0.3)
    inject('key 0 19 1')  # physical R remembers
    inject('key 0 19 0')
    wait(lambda: result, 'remember Start not approved')
    response, results = result[0].unpack()
    assert response == 0 and 'restore_data' in results, (response, results)
    vendor, version, private = results['restore_data']
    assert vendor == 'aqueous-input-capture' and version == 1 and isinstance(private, str) and len(private) == 64
    bus.call_sync('org.freedesktop.impl.portal.desktop.pearl', persist_session, SESSION_IFACE, 'Close', None, None, 0, 3000, None)
    restore_session = DESKTOP + '/session/test/capture_restore'
    call(IC, 'CreateSession2', GLib.Variant('(osa{sv})', (restore_session, 'org.example.Persist', {})))
    restored = call(IC, 'Start', GLib.Variant('(oossa{sv})', (request_path + 'r', restore_session, 'org.example.Persist', '',
                    {'capabilities': GLib.Variant('u', 2), 'persist_mode': GLib.Variant('u', 2),
                     'restore_data': GLib.Variant('(suv)', (vendor, version, GLib.Variant('s', private)))})))
    assert restored.unpack()[0] == 0, restored.unpack()
    # A different application identity must not ride the stored grant.
    bus.call_sync('org.freedesktop.impl.portal.desktop.pearl', restore_session, SESSION_IFACE, 'Close', None, None, 0, 3000, None)
    other_session = DESKTOP + '/session/test/capture_other'
    call(IC, 'CreateSession2', GLib.Variant('(osa{sv})', (other_session, 'org.example.Other', {})))
    result = []
    bus.call('org.freedesktop.impl.portal.desktop.pearl', DESKTOP, IC, 'Start',
             GLib.Variant('(oossa{sv})', (request_path + 'o', other_session, 'org.example.Other', '',
                                          {'capabilities': GLib.Variant('u', 2), 'persist_mode': GLib.Variant('u', 2),
                                           'restore_data': GLib.Variant('(suv)', (vendor, version, GLib.Variant('s', private)))})), None, 0, 20000, None,
             lambda conn, res, data: result.append(conn.call_finish(res)), None)
    time.sleep(0.5)
    pump()
    assert not result, 'restore crossed application identity'
    inject('key 0 1 1')
    inject('key 0 1 0')
    wait(lambda: result, 'Escape did not cancel mismatched restore')
    assert result[0].unpack()[0] == 1
    bus.call_sync('org.freedesktop.impl.portal.desktop.pearl', other_session, SESSION_IFACE, 'Close', None, None, 0, 3000, None)
    print('PASS mode-2 persistence, restore and identity-bound grants', flush=True)

    receiver.close()
    control.close()
    compositor.terminate()
    compositor.wait(timeout=5)
    backend.terminate()
    backend.wait(timeout=5)
    bus_proc.terminate()
    bus_proc.wait(timeout=5)
    print('PASS InputCapture private acceptance', flush=True)


if __name__ == '__main__':
    main()
