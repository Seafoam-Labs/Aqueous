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

                keyboard.GrabKeyboard()
                wait_for(lambda: session().get('a11y_grab_active') is True,
                         message='grab status was not published')
                inject('key 0 31 1')
                inject('key 0 31 0')
                wait_for(lambda: signals.key_count() >= 4, message='grabber did not receive key events')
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
                print('PASS: private-bus keyboard, pointer, status, and disconnect contracts')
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
