#!/usr/bin/env python3
"""Real GTK4 AT-SPI identity/coordinate test in a private headless session.

Requires a compositor built with -Dinput-activity-testing=true, GTK4 development
files, at-spi2-core, and python-dbus.  It never uses the host session bus,
accessibility bus or display.
"""
import argparse
import ast
import os
import re
import select
import shlex
import shutil
import socket
import subprocess
import tempfile
import time
from pathlib import Path

import dbus
import dbus.mainloop.glib
from gi.repository import GLib

from ipc_test_client import Client as IpcClient

ROOT = Path(__file__).resolve().parents[1]
MANAGER = 'org.freedesktop.a11y.Manager'
PATH = '/org/freedesktop/a11y/Manager'
POINTER = 'org.freedesktop.a11y.PointerLocator'
APP_ID = 'org.aqueous.A11yProbe'
NO_BRIDGE_APP_ID = 'org.aqueous.NoA11yProbe'
QT_APP_ID = 'org.aqueous.QtA11yProbe'
QT_TITLE = 'Aqueous Qt A11y Probe'
ATSPI_LAUNCHER = Path('/usr/lib/at-spi-bus-launcher')
ATSPI_REGISTRY = Path('/usr/lib/at-spi2-registryd')


def wait_for(check, timeout=10, message='condition timed out'):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(.03)
    raise AssertionError(message)


def compile_fixture(work):
    if shutil.which('cc') is None or shutil.which('pkg-config') is None:
        return None
    if subprocess.run(['pkg-config', '--exists', 'gtk4']).returncode != 0:
        return None
    executable = work / 'a11y-gtk-client'
    flags = shlex.split(subprocess.check_output(['pkg-config', '--cflags', '--libs', 'gtk4'], text=True))
    subprocess.run([
        'cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-O2',
        str(ROOT / 'scripts/fixtures/a11y-gtk-client.c'), *flags, '-o', str(executable),
    ], check=True)
    return executable


def compile_qt_fixture(work):
    if shutil.which('c++') is None or shutil.which('pkg-config') is None:
        return None
    if subprocess.run(['pkg-config', '--exists', 'Qt6Widgets']).returncode != 0:
        return None
    executable = work / 'a11y-qt-client'
    flags = shlex.split(subprocess.check_output(['pkg-config', '--cflags', '--libs', 'Qt6Widgets'], text=True))
    subprocess.run([
        'c++', '-std=c++17', '-fPIC', '-Wall', '-Wextra', '-Werror', '-O2',
        str(ROOT / 'scripts/fixtures/a11y-qt-client.cpp'), *flags, '-o', str(executable),
    ], check=True)
    return executable


class Child:
    def __init__(self, argv, env, log, **kwargs):
        self.log_path = log
        self.log = log.open('w+')
        self.proc = subprocess.Popen([str(a) for a in argv], env=env, stdout=self.log, stderr=self.log, **kwargs)

    def text(self):
        self.log.seek(0)
        return self.log.read()

    def wait_text(self, needle, timeout=10):
        def ready():
            assert self.proc.poll() is None, self.text()
            return needle in self.text()
        wait_for(ready, timeout, f'{needle} not observed; log:\n{self.text()}')

    def close(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
        self.log.close()


def read_address(process):
    ready, _, _ = select.select([process.stdout], [], [], 5)
    if not ready:
        raise AssertionError('private D-Bus daemon did not print an address')
    address = process.stdout.readline().strip()
    if not address:
        raise AssertionError('private D-Bus daemon returned an empty address')
    return address


def bus_has(address, name):
    result = subprocess.run(['busctl', '--address=' + address, 'list'],
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return result.returncode == 0 and name in result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compositor', type=Path, default=ROOT / 'zig-out/bin/aqueous')
    args = parser.parse_args()
    compositor_path = args.compositor.resolve()

    if not ATSPI_LAUNCHER.exists() or not ATSPI_REGISTRY.exists() or shutil.which('busctl') is None or shutil.which('gdbus') is None:
        print('SKIP: AT-SPI helper tools are unavailable', flush=True)
        return

    with tempfile.TemporaryDirectory(prefix='aqueous-a11y-gtk-') as temporary:
        base = Path(temporary)
        fixture = compile_fixture(base)
        if fixture is None:
            print('SKIP: GTK4 development files are unavailable', flush=True)
            return
        qt_fixture = compile_qt_fixture(base)
        runtime = base / 'runtime'
        runtime.mkdir(mode=0o700)
        for name in ('config', 'home', 'state', 'cache'):
            (base / name).mkdir(mode=0o700)
        config_dir = base / 'config' / 'aqueous'
        config_dir.mkdir(parents=True)
        wm = base / 'wm.toml'
        wm.write_text('[accessibility]\nscreen_reader = "enabled"\n')
        (config_dir / 'rules.toml').write_text(
            '[[window]]\napp_id = "%s"\nfloating = true\nwidth = 480\nheight = 320\n'
            '[[window]]\napp_id = "%s"\nfloating = true\nwidth = 320\nheight = 200\n'
            '[[window]]\napp_id = "%s"\nfloating = true\nwidth = 360\nheight = 220\n'
            % (APP_ID, NO_BRIDGE_APP_ID, QT_APP_ID)
        )

        daemon = subprocess.Popen(
            ['dbus-daemon', '--session', '--nofork', '--print-address=1'],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1,
        )
        children = []
        compositor = None
        gtk = None
        gtk_no_bridge = None
        qt = None
        ipc = None
        bus = None
        try:
            address = read_address(daemon)
            env = {k: v for k, v in os.environ.items() if not k.startswith(('AQUEOUS_', 'WLR_'))}
            for key in ('DISPLAY', 'WAYLAND_DISPLAY', 'WAYLAND_SOCKET', 'LD_PRELOAD',
                        'DBUS_SESSION_BUS_ADDRESS', 'XDG_SESSION_ID', 'AT_SPI_BUS_ADDRESS'):
                env.pop(key, None)
            env.update(
                XDG_RUNTIME_DIR=str(runtime), XDG_CONFIG_HOME=str(base / 'config'),
                HOME=str(base / 'home'), XDG_STATE_HOME=str(base / 'state'),
                XDG_CACHE_HOME=str(base / 'cache'), XDG_CONFIG_DIRS=str(base / 'config'),
                WLR_BACKENDS='headless', WLR_HEADLESS_OUTPUTS='2', WLR_RENDERER='pixman',
                AQUEOUS_CONFIG=str(wm), AQUEOUS_NESTED='1', AQUEOUS_A11Y_SESSION='1',
                AQUEOUS_A11Y_BUS_ADDRESS=address, AQUEOUS_SCREEN_READER='enabled',
                AQUEOUS_A11Y_ENABLED='1', AQUEOUS_A11Y_PRODUCTION='0',
                DBUS_SESSION_BUS_ADDRESS=address, AT_SPI_BUS_ADDRESS='',
            )

            atspi_launcher = Child([ATSPI_LAUNCHER, '--launch-immediately'], env, base / 'atspi-launcher.log')
            children.append(atspi_launcher)
            wait_for(lambda: bus_has(address, 'org.a11y.Bus'), message='org.a11y.Bus did not appear')
            atspi_address = ast.literal_eval(subprocess.check_output([
                'gdbus', 'call', '--address', address, '--dest', 'org.a11y.Bus',
                '--object-path', '/org/a11y/bus', '--method', 'org.a11y.Bus.GetAddress',
            ], text=True))[0]
            env['AT_SPI_BUS_ADDRESS'] = atspi_address
            atspi_registry = Child([ATSPI_REGISTRY], dict(env, AT_SPI_BUS_ADDRESS=atspi_address),
                                   base / 'atspi-registry.log')
            children.append(atspi_registry)
            wait_for(lambda: bus_has(atspi_address, 'org.a11y.atspi.Registry'),
                     message='org.a11y.atspi.Registry did not appear')

            control, child_control = socket.socketpair()
            control.settimeout(3)
            compositor = Child(
                [compositor_path, '-no-xwayland', '-log-level', 'debug',
                 '-input-activity-test-fd', str(child_control.fileno()), '-c', 'true'],
                env, base / 'compositor.log', pass_fds=[child_control.fileno()],
            )
            children.append(compositor)
            child_control.close()

            wayland = wait_for(
                lambda: next((p for p in runtime.glob('wayland-*') if p.is_socket()), None),
                message='no Wayland socket:\n' + compositor.text(),
            )
            env['WAYLAND_DISPLAY'] = wayland.name
            ipc_path = wait_for(
                lambda: next(iter(runtime.glob('**/ipc.sock')), None),
                message='no IPC socket:\n' + compositor.text(),
            )
            ipc = IpcClient(str(ipc_path))
            def session():
                return next(r for r in ipc.snapshot()['upsert'] if r.get('kind') == 'session')
            wait_for(lambda: session().get('a11y_manager') == 'active',
                     message='manager did not acquire private bus name:\n' + compositor.text())

            dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
            bus = dbus.bus.BusConnection(address)
            pointer = dbus.Interface(bus.get_object(MANAGER, PATH), POINTER)

            gtk_env = dict(env, WAYLAND_DISPLAY=wayland.name, GDK_BACKEND='wayland',
                           GSK_RENDERER='cairo', GTK_A11Y='atspi', DBUS_SESSION_BUS_ADDRESS=address,
                           AT_SPI_BUS_ADDRESS=atspi_address)
            gtk = Child([fixture, APP_ID], gtk_env, base / 'gtk.log',
                        stdin=subprocess.PIPE, text=True, bufsize=1)
            gtk.wait_text('READY')

            def windows(app_id):
                return [r for r in ipc.snapshot()['upsert']
                        if r.get('kind') == 'window' and r.get('app_id') == app_id]

            def window(app_id):
                found = windows(app_id)
                return found[0] if found else None

            win = wait_for(lambda: window(APP_ID), message='GTK window did not map:\n' + compositor.text())
            wait_for(lambda: win['visible'], message='GTK window never became visible')

            def inject(command):
                control.sendall((command + '\n').encode())
                reply = control.recv(64)
                assert reply == b'ok\n', (command, reply, compositor.text())

            def query():
                try:
                    app_data, rel_x, rel_y = pointer.QueryPointer()
                    return dict(app_data), float(rel_x), float(rel_y)
                except dbus.DBusException as error:
                    if 'UnknownToplevel' in str(error) or 'UnknownToplevel' in error.get_dbus_name():
                        return None
                    raise

            def warp_center(rect):
                inject(f"warp {rect['x'] + rect['width'] // 2} {rect['y'] + rect['height'] // 2}")

            warp_center(win['geometry'])
            result = wait_for(
                lambda: (q := query()) and q[0].get('pid') == gtk.proc.pid and
                        q[0].get('app-dbus-name') and q[0].get('toplevel-object-path') and q,
                message='real GTK identity was not resolved:\n' + compositor.text(),
            )
            app_data, rel_x, rel_y = result
            assert int(app_data['pid']) == gtk.proc.pid, app_data
            assert str(app_data['app-dbus-name']).startswith(':'), app_data
            main_path = str(app_data['toplevel-object-path'])
            assert main_path.startswith('/') and main_path != '/org/a11y/atspi/null', app_data
            geometry = win['geometry']
            assert 0 <= rel_x <= geometry['width'], (rel_x, geometry)
            assert 0 <= rel_y <= geometry['height'], (rel_y, geometry)
            print(f'PASS: real GTK toplevel identity pid={gtk.proc.pid} path={main_path} rel=({rel_x:.1f},{rel_y:.1f})')

            # A fixture-created second seat is outside the accessibility
            # contract and must not change default-seat pointer identity.
            inject('seatkey 30 1')
            wait_for(lambda: session().get('default_seat') is None,
                     message='second seat did not change the default-seat diagnostic')
            warp_center(window(APP_ID)['geometry'])
            seat_result = wait_for(
                lambda: (q := query()) and q[0].get('pid') == gtk.proc.pid and
                        q[0].get('toplevel-object-path') == main_path and q,
                message='second seat altered default-seat pointer identity',
            )
            assert str(seat_result[0]['app-dbus-name']) == str(app_data['app-dbus-name']), seat_result
            inject('seatkey 30 0')
            inject('seatdestroy')
            wait_for(lambda: session().get('default_seat') == 'default',
                     message='default-seat diagnostic did not recover')
            warp_center(window(APP_ID)['geometry'])
            wait_for(lambda: (q := query()) and q[0].get('pid') == gtk.proc.pid and
                             q[0].get('toplevel-object-path') == main_path,
                     message='pointer identity failed after second seat destruction')
            print('PASS: non-default seat does not alter default-seat pointer identity')

            # Metadata changes invalidate the cached identity and resolve again.
            gtk.proc.stdin.write('title Aqueous A11y Probe Renamed\n')
            gtk.proc.stdin.flush()
            gtk.wait_text('OK')
            wait_for(lambda: (w := window(APP_ID)) and w['title'] == 'Aqueous A11y Probe Renamed',
                     message='GTK title change not observed')
            renamed = wait_for(
                lambda: (q := query()) and q[0].get('app-dbus-name') and q[0].get('toplevel-object-path') and q,
                message='renamed GTK identity was not resolved:\n' + compositor.text(),
            )
            assert str(renamed[0]['toplevel-object-path']) == main_path, (renamed, main_path)

            # A modal dialog resolves as the same application with a distinct
            # toplevel path.
            gtk.proc.stdin.write('dialog\n')
            gtk.proc.stdin.flush()
            gtk.wait_text('DIALOG_READY')
            dialog = wait_for(lambda: next((r for r in ipc.snapshot()['upsert']
                                            if r.get('kind') == 'window' and r.get('app_id') == APP_ID
                                            and r.get('title') == 'Aqueous A11y Dialog'), None),
                              message='GTK dialog did not map')
            warp_center(dialog['geometry'])
            dialog_result = wait_for(
                lambda: (q := query()) and q[0].get('pid') == gtk.proc.pid and
                        q[0].get('app-dbus-name') and q[0].get('toplevel-object-path') and q,
                message='GTK dialog identity was not resolved:\n' + compositor.text(),
            )
            assert str(dialog_result[0]['app-dbus-name']) == str(app_data['app-dbus-name'])
            assert str(dialog_result[0]['toplevel-object-path']) != main_path, dialog_result
            gtk.proc.stdin.write('dialog-close\n')
            gtk.proc.stdin.flush()
            wait_for(lambda: not any(r.get('title') == 'Aqueous A11y Dialog'
                                     for r in ipc.snapshot()['upsert'] if r.get('kind') == 'window'))

            # A popup is a client surface without its own toplevel identity; it
            # retains the application identity and PID while its coordinates
            # are relative to the popup surface, never guessing a toplevel path.
            def popup_geometry():
                match = re.search(r'POPUP_READY ([0-9.-]+) ([0-9.-]+) ([0-9.-]+) ([0-9.-]+)', gtk.text())
                return tuple(float(v) for v in match.groups()) if match else None

            gtk.proc.stdin.write('popup\n')
            gtk.proc.stdin.flush()
            px, py, pw, ph = wait_for(popup_geometry, message='popup geometry not reported:\n' + gtk.text())
            assert pw > 0 and ph > 0, (px, py, pw, ph)
            w = window(APP_ID)
            inject(f"warp {int(w['geometry']['x'] + px + pw / 2)} {int(w['geometry']['y'] + py + ph / 2)}")
            popup_result = wait_for(
                lambda: (q := query()) and q[0].get('pid') == gtk.proc.pid and
                        q[0].get('app-dbus-name') and 'toplevel-object-path' not in q[0] and q,
                message='GTK popup did not resolve conservatively:\n' + compositor.text(),
            )
            assert 0 <= popup_result[1] <= 2000 and 0 <= popup_result[2] <= 2000, popup_result
            print(f'PASS: GTK popup app identity without guessed toplevel path rel=({popup_result[1]:.1f},{popup_result[2]:.1f})')
            gtk.proc.stdin.write('popup-close\n')
            gtk.proc.stdin.flush()
            time.sleep(.1)

            # An application without an AT-SPI bridge degrades to PID only;
            # it must not invent an application or toplevel path.
            no_bridge_env = dict(gtk_env, GTK_A11Y='none')
            gtk_no_bridge = Child([fixture, NO_BRIDGE_APP_ID], no_bridge_env,
                                  base / 'gtk-no-bridge.log', stdin=subprocess.PIPE, text=True, bufsize=1)
            gtk_no_bridge.wait_text('READY')
            no_bridge = wait_for(lambda: window(NO_BRIDGE_APP_ID), message='no-bridge GTK window did not map')
            warp_center(no_bridge['geometry'])
            no_bridge_result = wait_for(
                lambda: (q := query()) and q[0].get('pid') == gtk_no_bridge.proc.pid and q,
                message='no-bridge GTK fallback failed:\n' + compositor.text(),
            )
            assert int(no_bridge_result[0]['pid']) == gtk_no_bridge.proc.pid, no_bridge_result
            assert 'app-dbus-name' not in no_bridge_result[0], no_bridge_result
            assert 'toplevel-object-path' not in no_bridge_result[0], no_bridge_result
            print('PASS: no-bridge application degrades to PID-only fallback')
            gtk_no_bridge.proc.stdin.write('quit\n')
            gtk_no_bridge.proc.stdin.flush()
            gtk_no_bridge.proc.wait(timeout=5)
            gtk_no_bridge.close()
            gtk_no_bridge = None
            wait_for(lambda: not window(NO_BRIDGE_APP_ID), message='no-bridge GTK window did not close')

            # Scaling and rotation preserve identity and produce positive,
            # bounded relative coordinates for the real GTK surface.
            outputs = [r for r in ipc.snapshot()['upsert'] if r.get('kind') == 'output']
            assert len(outputs) >= 2, outputs
            current = window(APP_ID)
            main_output = next(o for o in outputs if o['id'] == current['output'])
            for scale, transform in [(1.0, 'normal'), (1.25, '90'), (1.5, '180'), (2.0, '270')]:
                subprocess.run(['wlr-randr', '--output', main_output['name'],
                                '--scale', str(scale), '--transform', transform],
                               env=env, check=True, capture_output=True)
                wait_for(lambda s=scale, t=transform: next((r for r in ipc.snapshot()['upsert']
                                                           if r.get('kind') == 'output' and
                                                           r.get('id') == main_output['id'] and
                                                           r.get('scale') == s and r.get('transform') == t), None),
                         message=f'output scale={scale} transform={transform} not observed')
                transformed_debug = {}
                def transformed_ready():
                    w = window(APP_ID)
                    transformed_debug.update(window=w, app_windows=windows(APP_ID))
                    if not w or not w.get('visible') or not w.get('geometry'):
                        return False
                    warp_center(w['geometry'])
                    q = query()
                    transformed_debug.update(query=q)
                    return bool(q and q[0].get('pid') == gtk.proc.pid and
                                q[0].get('toplevel-object-path') == main_path and q)
                try:
                    wait_for(transformed_ready, timeout=10,
                             message='real GTK identity/coordinates failed after scale/rotation: '
                                     f'{transformed_debug}')
                except AssertionError as error:
                    raise AssertionError(str(error) + '\n' + compositor.text()[-4000:]) from None
                transformed = transformed_debug['query']
                assert 0 <= transformed[1] <= 4000 and 0 <= transformed[2] <= 4000, transformed
                print(f'PASS: scale={scale} transform={transform} identity/coordinates rel=({transformed[1]:.1f},{transformed[2]:.1f})')

            # Restore the primary output and verify identity across outputs,
            # minimize/restore and a workspace move.
            subprocess.run(['wlr-randr', '--output', main_output['name'], '--scale', '1', '--transform', 'normal'],
                           env=env, check=True, capture_output=True)
            wait_for(lambda: next((r for r in ipc.snapshot()['upsert']
                                   if r.get('kind') == 'output' and r.get('id') == main_output['id'] and
                                   r.get('scale') == 1 and r.get('transform') == 'normal'), None),
                     message='primary output was not restored')
            second_output = next(o for o in outputs if o['id'] != main_output['id'])
            subprocess.run(['wlr-randr', '--output', second_output['name'], '--scale', '1.5', '--transform', '90'],
                           env=env, check=True, capture_output=True)
            wait_for(lambda: next((r for r in ipc.snapshot()['upsert']
                                   if r.get('kind') == 'output' and r.get('id') == second_output['id'] and
                                   r.get('scale') == 1.5 and r.get('transform') == '90'), None),
                     message='second output configuration not observed')
            ipc.command('window.move', {'id': win['id'], 'output': second_output['id']})
            wait_for(lambda: (w := window(APP_ID)) and w.get('output') == second_output['id'] and
                             w.get('visible') and w.get('geometry'),
                     message='window did not move to the second output')
            def query_on_current_window(expected_path=main_path):
                w = window(APP_ID)
                if not w or not w.get('visible') or not w.get('geometry'):
                    return False
                warp_center(w['geometry'])
                q = query()
                return bool(q and q[0].get('pid') == gtk.proc.pid and
                            q[0].get('toplevel-object-path') == expected_path and q)
            wait_for(query_on_current_window, message='identity failed on second output')
            print('PASS: multiple outputs preserve GTK identity')

            ipc.command('window.minimized', {'id': win['id'], 'value': True})
            wait_for(lambda: (w := window(APP_ID)) and w.get('minimized') and not w.get('visible'),
                     message='window did not minimize')
            ipc.command('window.minimized', {'id': win['id'], 'value': False})
            wait_for(lambda: (w := window(APP_ID)) and not w.get('minimized') and w.get('visible'),
                     message='window did not restore')
            wait_for(query_on_current_window, message='identity failed after minimize/restore')
            print('PASS: minimize/restore preserves GTK identity')

            w = window(APP_ID)
            inactive = next(r for r in ipc.snapshot()['upsert']
                            if r.get('kind') == 'workspace' and r.get('output') == w['output'] and
                            not r.get('active'))
            ipc.command('window.move', {'id': win['id'], 'workspace': inactive['id']})
            wait_for(lambda: (w := window(APP_ID)) and not w.get('visible'),
                     message='window did not leave the active workspace')
            ipc.command('workspace.activate', {'id': inactive['id']})
            wait_for(lambda: (w := window(APP_ID)) and w.get('visible') and
                             next((r for r in ipc.snapshot()['upsert']
                                   if r.get('kind') == 'workspace' and r.get('id') == inactive['id'] and
                                   r.get('active')), None),
                     message='inactive workspace did not activate')
            wait_for(query_on_current_window, message='identity failed after workspace move')
            print('PASS: workspace move preserves GTK identity')

            # Registry disappearance clears discovered identity; querying a
            # mapped window then degrades to PID instead of retaining a stale path.
            atspi_registry.close()
            warp_center(window(APP_ID)['geometry'])
            wait_for(
                lambda: (q := query()) and q[0].get('pid') == gtk.proc.pid and
                        not q[0].get('toplevel-object-path'),
                timeout=15,
                message='AT-SPI registry loss did not clear toplevel identity:\n' + compositor.text(),
            )
            print('PASS: AT-SPI registry disappearance invalidates identity')

            # Existing GTK clients do not re-register after a registry loss;
            # closing the old window and starting a client against a restarted
            # registry must resolve fresh identity instead of staying stale.
            gtk.proc.stdin.write('quit\n')
            gtk.proc.stdin.flush()
            gtk.proc.wait(timeout=5)
            gtk.close()
            gtk = None
            wait_for(lambda: not window(APP_ID), message='closed GTK window was not removed')
            restarted_registry = Child(
                [ATSPI_REGISTRY], dict(env, AT_SPI_BUS_ADDRESS=atspi_address),
                base / 'atspi-registry-restarted.log',
            )
            children.append(restarted_registry)
            wait_for(lambda: bus_has(atspi_address, 'org.a11y.atspi.Registry'),
                     message='restarted org.a11y.atspi.Registry did not appear')
            gtk = Child([fixture, APP_ID], gtk_env, base / 'gtk-restarted.log',
                        stdin=subprocess.PIPE, text=True, bufsize=1)
            gtk.wait_text('READY')
            restarted_win = wait_for(lambda: window(APP_ID), message='restarted GTK window did not map')
            ipc.command('window.activate', {'id': restarted_win['id'], 'seat': 'default'})
            wait_for(lambda: (w := window(APP_ID)) and w.get('visible'),
                     message='restarted GTK window never became visible')
            warp_center(window(APP_ID)['geometry'])
            restarted = wait_for(
                lambda: (q := query()) and q[0].get('pid') == gtk.proc.pid and
                        q[0].get('app-dbus-name') and q[0].get('toplevel-object-path') and q,
                timeout=20,
                message='restarted AT-SPI registry did not resolve a new client:\n' + compositor.text()[-4000:],
            )
            assert int(restarted[0]['pid']) == gtk.proc.pid, restarted
            print('PASS: AT-SPI registry restart resolves new client identity')

            if qt_fixture is None:
                print('SKIP: Qt6 Widgets development files are unavailable', flush=True)
            else:
                qt_env = dict(gtk_env, QT_QPA_PLATFORM='wayland', QT_ACCESSIBILITY='1',
                              QT_LINUX_ACCESSIBILITY_ALWAYS_ON='1',
                              QT_WAYLAND_DISABLE_WINDOWDECORATION='1')
                qt = Child([qt_fixture], qt_env, base / 'qt.log')
                qt.wait_text('READY')
                qt_win = wait_for(
                    lambda: next((r for r in ipc.snapshot()['upsert']
                                  if r.get('kind') == 'window' and
                                  (r.get('app_id') == QT_APP_ID or r.get('title') == QT_TITLE)), None),
                    message='Qt window did not map:\n' + qt.text() + '\n' + compositor.text()[-3000:],
                )
                ipc.command('window.activate', {'id': qt_win['id'], 'seat': 'default'})
                wait_for(lambda: (w := next((r for r in ipc.snapshot()['upsert']
                                            if r.get('kind') == 'window' and r.get('id') == qt_win['id']), None))
                                 and w.get('visible'), message='Qt window never became visible')
                warp_center(qt_win['geometry'])
                qt_result = wait_for(
                    lambda: (q := query()) and q[0].get('pid') == qt.proc.pid and
                            q[0].get('app-dbus-name') and q[0].get('toplevel-object-path') and q,
                    timeout=20,
                    message='real Qt identity was not resolved:\n' + qt.text() +
                            '\n' + compositor.text()[-2000:],
                )
                assert int(qt_result[0]['pid']) == qt.proc.pid, qt_result
                qt_path = str(qt_result[0]['toplevel-object-path'])
                print(f'PASS: optional Qt6 AT-SPI identity pid={qt.proc.pid} path={qt_path}')
            print('PASS: real GTK4 AT-SPI identity, dialog, fallback, transform, invalidation and restart', flush=True)
            if qt_fixture is not None:
                print('PASS: optional Qt6 identity and toolkit matrix', flush=True)
        finally:
            if ipc is not None:
                ipc.close()
            if bus is not None:
                bus.close()
            for child in (gtk, gtk_no_bridge, qt):
                if child is not None:
                    try:
                        if child.proc.poll() is None:
                            child.proc.stdin.write('quit\n')
                            child.proc.stdin.flush()
                            child.proc.wait(timeout=3)
                    except Exception:
                        pass
                    child.close()
            for child in reversed(children):
                try:
                    child.close()
                except Exception:
                    pass
            daemon.terminate()
            try:
                daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                daemon.kill()


if __name__ == '__main__':
    main()
