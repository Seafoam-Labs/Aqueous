#!/usr/bin/env python3
"""Private-bus accessibility contract test; never uses the host session bus.

Requires a compositor built with -Dinput-activity-testing=true and python-dbus.
"""
import argparse
import os
from pathlib import Path
import select
import socket
import subprocess
import tempfile
import threading
import time

import dbus
import dbus.mainloop.glib
from gi.repository import GLib

from ipc_test_client import Client as IpcClient

ROOT = Path(__file__).resolve().parents[1]
MANAGER = 'org.freedesktop.a11y.Manager'
PATH = '/org/freedesktop/a11y/Manager'
KEYBOARD = 'org.freedesktop.a11y.KeyboardMonitor'
POINTER = 'org.freedesktop.a11y.PointerLocator'


def wait_for(check, timeout=8, message='condition timed out'):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(.02)
    raise AssertionError(message)


class Signals:
    def __init__(self):
        self.lock = threading.Lock()
        self.keys = []
        self.pointers = []

    def key(self, *args):
        with self.lock:
            self.keys.append(args)

    def pointer(self, *args):
        with self.lock:
            self.pointers.append(args)

    def key_count(self):
        with self.lock:
            return len(self.keys)

    def pointer_count(self):
        with self.lock:
            return len(self.pointers)

    def key_events(self):
        with self.lock:
            return list(self.keys)

    def clear_keys(self):
        with self.lock:
            self.keys.clear()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compositor', type=Path, default=ROOT / 'zig-out/bin/aqueous')
    args = parser.parse_args()
    compositor_path = args.compositor.resolve()

    with tempfile.TemporaryDirectory(prefix='aqueous-a11y-') as temporary:
        base = Path(temporary)
        runtime = base / 'runtime'
        runtime.mkdir(mode=0o700)
        for name in ('config', 'home', 'state', 'cache'):
            (base / name).mkdir(mode=0o700)
        wm = base / 'wm.toml'
        wm.write_text('[accessibility]\nscreen_reader = "enabled"\n')

        daemon = subprocess.Popen(
            ['dbus-daemon', '--session', '--nofork', '--print-address=1'],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1,
        )
        try:
            ready, _, _ = select.select([daemon.stdout], [], [], 5)
            if not ready:
                raise AssertionError('private D-Bus daemon did not print an address')
            address = daemon.stdout.readline().strip()
            if not address:
                raise AssertionError('private D-Bus daemon returned an empty address')

            env = {k: v for k, v in os.environ.items() if not k.startswith(('AQUEOUS_', 'WLR_'))}
            for key in ('DISPLAY', 'WAYLAND_DISPLAY', 'WAYLAND_SOCKET', 'LD_PRELOAD', 'DBUS_SESSION_BUS_ADDRESS', 'XDG_SESSION_ID', 'AT_SPI_BUS_ADDRESS'):
                env.pop(key, None)
            env.update(
                XDG_RUNTIME_DIR=str(runtime), XDG_CONFIG_HOME=str(base / 'config'),
                HOME=str(base / 'home'), XDG_STATE_HOME=str(base / 'state'),
                XDG_CACHE_HOME=str(base / 'cache'), XDG_CONFIG_DIRS=str(base / 'config'),
                WLR_BACKENDS='headless', WLR_HEADLESS_OUTPUTS='1', WLR_RENDERER='pixman',
                AQUEOUS_CONFIG=str(wm), AQUEOUS_NESTED='1', AQUEOUS_A11Y_SESSION='1',
                AQUEOUS_A11Y_BUS_ADDRESS=address, AQUEOUS_SCREEN_READER='enabled',
                AQUEOUS_A11Y_ENABLED='1', AQUEOUS_A11Y_PRODUCTION='0', DBUS_SESSION_BUS_ADDRESS=address,
                AT_SPI_BUS_ADDRESS='',
            )

            control, child_control = socket.socketpair()
            control.settimeout(3)
            log = (base / 'compositor.log').open('w+')
            compositor = subprocess.Popen([
                str(compositor_path), '-no-xwayland', '-log-level', 'debug',
                '-input-activity-test-fd', str(child_control.fileno()), '-c', 'true',
            ], env=env, pass_fds=[child_control.fileno()], stdout=log, stderr=log)
            child_control.close()
            ipc = None
            bus = None
            loop = None
            loop_thread = None
            try:
                def compositor_log():
                    log.seek(0)
                    return log.read()

                def alive():
                    if compositor.poll() is not None:
                        raise AssertionError('compositor exited:\n' + compositor_log())
                    return True

                wayland = wait_for(
                    lambda: alive() and next((p for p in runtime.glob('wayland-*') if p.is_socket()), None),
                    message='no Wayland socket:\n' + compositor_log(),
                )
                env['WAYLAND_DISPLAY'] = wayland.name
                ipc_path = wait_for(
                    lambda: alive() and next(runtime.glob('aqueous/*/ipc.sock'), None),
                    message='no IPC socket:\n' + compositor_log(),
                )
                ipc = IpcClient(str(ipc_path))

                def session():
                    return next(r for r in ipc.snapshot()['upsert'] if r.get('kind') == 'session')

                wait_for(lambda: session().get('a11y_manager') == 'active',
                         message='manager did not acquire private bus name:\n' + compositor_log())

                dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
                bus = dbus.bus.BusConnection(address)
                manager_object = bus.get_object(MANAGER, PATH)
                keyboard = dbus.Interface(manager_object, KEYBOARD)
                pointer = dbus.Interface(manager_object, POINTER)
                signals = Signals()
                keyboard.connect_to_signal('KeyEvent', signals.key)
                pointer.connect_to_signal('PointerPositionChanged', signals.pointer)
                loop = GLib.MainLoop()
                loop_thread = threading.Thread(target=loop.run, daemon=True)
                loop_thread.start()

                try:
                    keyboard.WatchKeyboard()
                except Exception:
                    print(compositor_log(), flush=True)
                    raise
                wait_for(lambda: session().get('a11y_watcher_count') == 1,
                         message='watch status was not published')
                log_text = compositor_log()
                assert 'exe=' in log_text and 'exe=unknown' not in log_text, log_text

                owner_path = runtime / 'aqueous' / 'a11y-screen-reader-owner'
                owner_path.parent.mkdir(parents=True, exist_ok=True)
                owner_temp = owner_path.parent / '.a11y-screen-reader-owner.integration'
                for state in ('disabled', 'starting', 'running', 'backoff', 'gave_up', 'stopped'):
                    # Mirror the owner's atomic temp-file rename so the test
                    # covers IN_MOVED_TO as well as in-place updates below.
                    owner_temp.write_text(state + '\n')
                    os.replace(owner_temp, owner_path)
                    wait_for(lambda wanted=state: session().get('a11y_screen_reader_owner') == wanted,
                             message='owner state was not published: ' + state)
                # Rewriting the same token must not dirty or publish shell state.
                baseline = ipc.snapshot()['sequence']
                owner_path.write_text('stopped\n')
                time.sleep(0.8)
                assert session().get('a11y_screen_reader_owner') == 'stopped'
                assert ipc.snapshot()['sequence'] == baseline, 'unchanged owner state republished shell state'
                owner_path.write_text('invalid\n')
                wait_for(lambda: session().get('a11y_screen_reader_owner') == 'unavailable',
                         message='invalid owner state was not rejected')
                owner_path.unlink()
                wait_for(lambda: session().get('a11y_screen_reader_owner') == 'unavailable',
                         message='missing owner state was not unavailable')

                def inject(command):
                    control.sendall((command + '\n').encode())
                    reply = control.recv(64)
                    if reply != b'ok\n':
                        raise AssertionError((command, reply, compositor_log()))

                inject('key 0 30 1')
                inject('key 0 30 0')
                wait_for(lambda: signals.key_count() >= 2, message='watch did not receive key press/release')
                with signals.lock:
                    first, second = signals.keys[:2]
                assert not bool(first[0]) and bool(second[0]), (first, second)
                assert tuple(int(v) for v in first[2:]) == (ord('a'), ord('a'), 30), first
                assert tuple(int(v) for v in second[2:]) == (ord('a'), ord('a'), 30), second

                # Two physical keyboards on the default seat are coalesced into
                # one logical keyboard: pressing the same keycode produces one
                # logical press, and the release waits for both devices.
                signals.clear_keys()
                inject('key 0 30 1')
                wait_for(lambda: len(signals.key_events()) == 1, message='first keyboard press missing')
                inject('key 2 30 1')
                time.sleep(0.15)
                assert len(signals.key_events()) == 1, signals.key_events()
                assert not bool(signals.key_events()[0][0])
                inject('key 0 30 0')
                time.sleep(0.15)
                assert len(signals.key_events()) == 1, 'release raced past the other keyboard'
                inject('key 2 30 0')
                wait_for(lambda: len(signals.key_events()) == 2, message='coalesced release missing')
                assert bool(signals.key_events()[1][0]) and int(signals.key_events()[1][4]) == 30

                # Physical keyboards in one group share modifier state.
                signals.clear_keys()
                inject('key 0 42 1')
                wait_for(lambda: len(signals.key_events()) == 1, message='physical shift press missing')
                inject('key 2 30 1')
                wait_for(lambda: len(signals.key_events()) == 2, message='shifted key missing')
                shifted = signals.key_events()[1]
                assert tuple(int(v) for v in shifted[2:4]) == (ord('A'), ord('A')), shifted
                assert bool(int(shifted[1]) & 1), shifted
                inject('key 2 30 0')
                inject('key 0 42 0')
                wait_for(lambda: len(signals.key_events()) == 4, message='physical modifier/key releases missing')

                # A virtual/on-screen keyboard keeps its own keymap and modifier
                # state but contributes to the same default-seat watcher stream.
                signals.clear_keys()
                inject('key 0 42 1')
                wait_for(lambda: len(signals.key_events()) == 1, message='physical shift re-press missing')
                inject('key 1 30 1')
                wait_for(lambda: len(signals.key_events()) == 2, message='virtual keyboard press missing')
                virtual = signals.key_events()[1]
                assert tuple(int(v) for v in virtual[2:4]) == (ord('a'), ord('a')), virtual
                inject('key 1 30 0')
                inject('key 0 42 0')
                wait_for(lambda: len(signals.key_events()) == 4, message='virtual keyboard release missing')

                # Removing a device while a key is held releases it so the
                # logical keyboard state cannot stay stuck.
                signals.clear_keys()
                inject('key 0 31 1')
                wait_for(lambda: len(signals.key_events()) == 1, message='held press missing')
                inject('remove 0')
                wait_for(lambda: len(signals.key_events()) == 2 and bool(signals.key_events()[1][0]),
                         message='device removal did not release a held key')
                assert int(signals.key_events()[1][4]) == 31, signals.key_events()
                inject('key 0 31 1')
                inject('key 0 31 0')
                wait_for(lambda: len(signals.key_events()) == 4, message='recreated keyboard did not work')

                # A protocol-created non-default seat is outside the shared
                # default-seat accessibility contract.
                signals.clear_keys()
                inject('seatkey 30 1')
                wait_for(lambda: session().get('default_seat') is None,
                         message='second seat did not change the default-seat diagnostic')
                time.sleep(0.15)
                assert signals.key_events() == [], 'second seat leaked into default-seat watcher'
                with_second_seat = pointer.QueryPointer()
                assert len(with_second_seat) == 3, with_second_seat
                inject('seatkey 30 0')
                time.sleep(0.1)
                assert signals.key_events() == [], 'second seat release leaked into watcher'

                keyboard.GrabKeyboard()
                wait_for(lambda: session().get('a11y_grab_active') is True,
                         message='grab status was not published')
                signals.clear_keys()
                inject('seatkey 31 1')
                inject('seatkey 31 0')
                time.sleep(0.1)
                assert signals.key_events() == [], 'second seat was grabbed by accessibility'
                inject('key 0 31 1')
                inject('key 0 31 0')
                wait_for(lambda: len(signals.key_events()) == 2,
                         message='grabber did not receive key events')
                inject('seatdestroy')
                wait_for(lambda: session().get('default_seat') == 'default',
                         message='default-seat diagnostic did not recover')
                without_second_seat = pointer.QueryPointer()
                assert len(without_second_seat) == 3, without_second_seat
                assert float(without_second_seat[1]) == float(with_second_seat[1])
                assert float(without_second_seat[2]) == float(with_second_seat[2])
                keyboard.UngrabKeyboard()
                wait_for(lambda: session().get('a11y_grab_active') is False,
                         message='ungrab status was not published')

                keyboard.SetKeyGrabs(
                    dbus.Array([0xFFE1], signature='u'),
                    dbus.Array([], signature='(uu)'),
                )
                # First modifier click is consumed; the second is inside the
                # repeat-delay window and follows the normal path.
                inject('key 0 42 1')
                inject('key 0 42 0')
                inject('key 0 42 1')
                inject('key 0 42 0')

                pointer_result = pointer.QueryPointer()
                assert len(pointer_result) == 3, pointer_result
                app_data, rel_x, rel_y = pointer_result
                assert set(app_data).issubset({'app-dbus-name', 'toplevel-object-path', 'pid'}), app_data
                assert float(rel_x) == float(rel_x) and float(rel_y) == float(rel_y), pointer_result
                inject('warp 11 12')
                wait_for(lambda: signals.pointer_count() == 1,
                         message='pointer query did not arm one motion signal')
                inject('warp 11 12')
                time.sleep(.2)
                assert signals.pointer_count() == 1, 'no-op motion emitted a pointer signal'
                time.sleep(.1)
                assert signals.pointer_count() == 1, 'pointer signal was not one-shot'
                pointer.QueryPointer()
                inject('warp 21 22')
                wait_for(lambda: signals.pointer_count() == 2,
                         message='second pointer query did not arm a new signal')

                # A replacement owner revokes the old manager state. Closing
                # the replacement must allow the bounded recovery path to
                # recreate the transport and reacquire the well-known name.
                replacement = dbus.bus.BusConnection(address)
                try:
                    assert int(replacement.request_name(MANAGER, 2)) == 1
                    wait_for(lambda: session().get('a11y_manager') != 'active' and
                             session().get('a11y_watcher_count') == 0,
                             message='manager name replacement did not revoke state')
                finally:
                    replacement.close()
                wait_for(lambda: session().get('a11y_manager') == 'active',
                         message='manager did not recover after name replacement',
                         timeout=12)
                # python-dbus proxies cache the previous unique owner name.
                pointer = dbus.Interface(bus.get_object(MANAGER, PATH), POINTER)
                pointer.connect_to_signal('PointerPositionChanged', signals.pointer)
                pointer.QueryPointer()
                wait_for(lambda: session().get('a11y_pointer_requester_count') == 1,
                         message='recovered pointer query did not arm a requester')
                inject('warp 31 32')
                wait_for(lambda: signals.pointer_count() >= 3,
                         message='recovered manager did not emit pointer motion: count={} log={}'.format(
                             signals.pointer_count(), compositor_log()))
                assert signals.pointer_count() == 3, signals.pointer_count()

                # Closing the persistent connection must remove its watches,
                # grabs, and any outstanding pointer requester.
                bus.close()
                bus = None
                wait_for(lambda: session().get('a11y_watcher_count') == 0 and
                         session().get('a11y_grab_active') is False,
                         message='sender disconnect did not clear keyboard state')

                # Disabling the policy immediately clears watches, grabs and
                # pointer requesters; re-enabling restarts the manager.
                policy_bus = dbus.bus.BusConnection(address)
                try:
                    policy_object = policy_bus.get_object(MANAGER, PATH)
                    policy_keyboard = dbus.Interface(policy_object, KEYBOARD)
                    policy_pointer = dbus.Interface(policy_object, POINTER)
                    policy_keyboard.WatchKeyboard()
                    policy_keyboard.GrabKeyboard()
                    policy_pointer.QueryPointer()
                    wait_for(lambda: session().get('a11y_watcher_count') == 1 and
                                     session().get('a11y_grab_active') is True and
                                     session().get('a11y_pointer_requester_count') == 1,
                             message='policy cleanup baseline was not established')
                    wm.write_text('[accessibility]\nscreen_reader = "disabled"\n')
                    ipc.command('session.reload', {})
                    wait_for(lambda: session().get('a11y_manager') == 'disabled' and
                                     session().get('a11y_screen_reader') == 'disabled' and
                                     session().get('a11y_watcher_count') == 0 and
                                     session().get('a11y_grab_active') is False and
                                     session().get('a11y_pointer_requester_count') == 0 and
                                     session().get('a11y_screen_reader_owner') == 'unavailable',
                             message='policy disable did not clear accessibility state')
                    owner_path.write_text('running\n')
                    time.sleep(0.8)
                    assert session().get('a11y_screen_reader_owner') == 'unavailable', \
                        'owner status was observed while accessibility was disabled'
                    wm.write_text('[accessibility]\nscreen_reader = "enabled"\n')
                    ipc.command('session.reload', {})
                    wait_for(lambda: session().get('a11y_manager') == 'active' and
                                     session().get('a11y_screen_reader') == 'enabled' and
                                     session().get('a11y_screen_reader_owner') == 'running',
                             message='policy re-enable did not restart the manager or owner watch')
                    owner_path.unlink()
                finally:
                    policy_bus.close()
                print('PASS: private-bus keyboard, pointer, owner/status, policy cleanup, and disconnect contracts')
            finally:
                if loop is not None:
                    loop.quit()
                if loop_thread is not None:
                    loop_thread.join(timeout=2)
                if bus is not None:
                    bus.close()
                if ipc is not None:
                    ipc.close()
                control.close()
                compositor.terminate()
                try:
                    compositor.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    compositor.kill()
                log.close()
        finally:
            daemon.terminate()
            try:
                daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                daemon.kill()


if __name__ == '__main__':
    main()
