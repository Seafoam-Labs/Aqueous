#!/usr/bin/env python3
"""Hermetic AT-SPI discovery test using two private D-Bus daemons."""
import ctypes
import os
from pathlib import Path
import select
import subprocess
import tempfile
import time

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

ROOT = Path(__file__).resolve().parents[1]
ACCESSIBLE = 'org.a11y.atspi.Accessible'
COMPONENT = 'org.a11y.atspi.Component'
PROPERTIES = 'org.freedesktop.DBus.Properties'
ROOT_PATH = '/org/a11y/atspi/accessible/root'
APP_NAME = 'org.example.AqueousTest'
APP_ID = 'org.example.AqueousTest'
FOREIGN_APP_NAME = 'org.example.ForeignTest'
TOP_PATH = '/one'
FOREIGN_PATH = '/foreign'


class Candidate(ctypes.Structure):
    _fields_ = [
        ('path', ctypes.c_char * 512), ('name', ctypes.c_char * 256),
        ('app_id', ctypes.c_char * 256), ('role', ctypes.c_uint32),
        ('has_name', ctypes.c_bool), ('has_app_id', ctypes.c_bool),
        ('has_extents', ctypes.c_bool), ('x', ctypes.c_int32),
        ('y', ctypes.c_int32), ('width', ctypes.c_int32),
        ('height', ctypes.c_int32),
    ]


class Application(ctypes.Structure):
    _fields_ = [
        ('bus_name', ctypes.c_char * 256), ('root_path', ctypes.c_char * 512),
        ('app_id', ctypes.c_char * 256), ('pid', ctypes.c_int32),
        ('has_pid', ctypes.c_bool), ('has_app_id', ctypes.c_bool),
        ('complete', ctypes.c_bool), ('candidates', Candidate * 16),
        ('candidate_count', ctypes.c_size_t),
    ]


class Snapshot(ctypes.Structure):
    _fields_ = [('apps', Application * 16), ('app_count', ctypes.c_size_t),
                ('complete', ctypes.c_bool)]


SNAPSHOT_CB = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.POINTER(Snapshot))
DISCONNECTED_CB = ctypes.CFUNCTYPE(None, ctypes.c_void_p)


class Callbacks(ctypes.Structure):
    _fields_ = [('user', ctypes.c_void_p), ('snapshot', SNAPSHOT_CB),
                ('disconnected', DISCONNECTED_CB)]


def text(value):
    return bytes(value).split(b'\0', 1)[0].decode()


def start_daemon():
    process = subprocess.Popen(
        ['dbus-daemon', '--session', '--nofork', '--print-address=1'],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1,
    )
    ready, _, _ = select.select([process.stdout], [], [], 5)
    if not ready:
        process.kill()
        raise AssertionError('private D-Bus daemon did not print an address')
    address = process.stdout.readline().strip()
    if not address:
        process.kill()
        raise AssertionError('private D-Bus daemon returned an empty address')
    return process, address


class BusAddress(dbus.service.Object):
    def __init__(self, bus, address):
        super().__init__(bus, '/org/a11y/bus')
        self.address = address

    @dbus.service.method(dbus_interface='org.a11y.Bus', in_signature='', out_signature='s')
    def GetAddress(self):
        return self.address


class AccessibleObject(dbus.service.Object):
    def __init__(self, bus, path, role, name=None, app_id=None, children=(), extents=None,
                 child_bus=APP_NAME):
        super().__init__(bus, path)
        self.role = role
        self.name = name
        self.app_id = app_id
        self.children = list(children)
        self.child_bus = child_bus
        self.extents = extents
        self.role_error = False
        self.role_name_error = False
        self.hold_children = False
        self.pending_children = []

    @dbus.service.method(dbus_interface=ACCESSIBLE, in_signature='', out_signature='u')
    def GetRole(self):
        if self.role_error:
            raise dbus.exceptions.DBusException('not-a-role', name='org.example.RoleError')
        return self.role

    @dbus.service.method(dbus_interface=ACCESSIBLE, in_signature='', out_signature='s')
    def GetRoleName(self):
        if self.role_name_error:
            # An error body is a string, but it is not a successful role name.
            raise dbus.exceptions.DBusException('window', name='org.example.RoleNameError')
        return {16: 'dialog', 23: 'frame', 28: 'internal-frame', 69: 'window'}.get(self.role, 'panel')

    def child_references(self):
        return dbus.Array([
            dbus.Struct((self.child_bus, path), signature='so') for path in self.children
        ], signature='(so)')

    @dbus.service.method(dbus_interface=ACCESSIBLE, in_signature='', out_signature='a(so)',
                         async_callbacks=('reply_handler', 'error_handler'))
    def GetChildren(self, reply_handler, error_handler):
        if self.hold_children:
            self.pending_children.append(reply_handler)
            return
        reply_handler(self.child_references())

    def release_children(self):
        pending, self.pending_children = self.pending_children, []
        for reply_handler in pending:
            reply_handler(self.child_references())

    @dbus.service.method(dbus_interface=PROPERTIES, in_signature='ss', out_signature='v')
    def Get(self, interface, prop):
        if interface != ACCESSIBLE:
            raise dbus.exceptions.DBusException('unknown interface')
        if prop == 'Name' and self.name is not None:
            return dbus.String(self.name, variant_level=1)
        if prop == 'AccessibleId' and self.app_id is not None:
            return dbus.String(self.app_id, variant_level=1)
        raise dbus.exceptions.DBusException('unknown property')

    @dbus.service.method(dbus_interface=COMPONENT, in_signature='u', out_signature='(iiii)')
    def GetExtents(self, coord_type):
        if self.extents is None:
            raise dbus.exceptions.DBusException('no extents')
        return self.extents


class Registry(dbus.service.Object):
    def __init__(self, bus, path):
        super().__init__(bus, path)
        self.hold_children = False
        self.pending_children = []

    def children(self):
        return dbus.Array([
            dbus.Struct((APP_NAME, ROOT_PATH), signature='so')
        ], signature='(so)')

    @dbus.service.method(dbus_interface=ACCESSIBLE, in_signature='', out_signature='a(so)',
                         async_callbacks=('reply_handler', 'error_handler'))
    def GetChildren(self, reply_handler, error_handler):
        if self.hold_children:
            self.pending_children.append(reply_handler)
            return
        reply_handler(self.children())

    def release_children(self):
        pending, self.pending_children = self.pending_children, []
        for reply_handler in pending:
            reply_handler(self.children())


ZIG_API_SOURCE = ROOT / 'aqueous/a11y/AtSpiCApi.zig'
SDBUS_HEADER = ROOT / 'aqueous/sdbus.h'


def compile_library(output, temporary):
    translated = subprocess.run([
        'zig', 'translate-c', '-lc', '-lsystemd', str(SDBUS_HEADER),
    ], check=True, stdout=subprocess.PIPE)
    sdbus_module = temporary / 'sdbus.zig'
    sdbus_module.write_bytes(translated.stdout)
    subprocess.run([
        'zig', 'build-lib', '-dynamic', '-lc', '-lsystemd',
        '--dep', 'sdbus',
        '-Mroot=' + str(ZIG_API_SOURCE),
        '-Msdbus=' + str(sdbus_module),
        '-femit-bin=' + str(output),
    ], check=True)


def main():
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    daemons = []
    connections = []
    library = None
    handle = None
    snapshots = []
    disconnected = []

    @SNAPSHOT_CB
    def on_snapshot(_user, snapshot):
        value = snapshot.contents
        apps = []
        for index in range(value.app_count):
            app = value.apps[index]
            candidates = []
            for candidate_index in range(app.candidate_count):
                candidate = app.candidates[candidate_index]
                candidates.append({
                    'path': text(candidate.path), 'name': text(candidate.name),
                    'app_id': text(candidate.app_id), 'role': candidate.role,
                    'extents': (candidate.x, candidate.y, candidate.width, candidate.height)
                    if candidate.has_extents else None,
                })
            apps.append({
                'bus_name': text(app.bus_name), 'pid': app.pid,
                'has_pid': bool(app.has_pid), 'complete': bool(app.complete),
                'app_id': text(app.app_id), 'candidates': candidates,
            })
        snapshots.append({'apps': apps, 'complete': bool(value.complete)})

    @DISCONNECTED_CB
    def on_disconnected(_user):
        disconnected.append(True)

    callbacks = Callbacks(None, on_snapshot, on_disconnected)
    try:
        with tempfile.TemporaryDirectory(prefix='aqueous-atspi-') as temporary:
            library_path = Path(temporary) / 'liba11y_atspi.so'
            compile_library(library_path, Path(temporary))
            library = ctypes.CDLL(str(library_path))
            library.aq_a11y_atspi_create.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.POINTER(Callbacks)]
            library.aq_a11y_atspi_create.restype = ctypes.c_void_p
            library.aq_a11y_atspi_start.argtypes = [ctypes.c_void_p]
            library.aq_a11y_atspi_process.argtypes = [ctypes.c_void_p]
            library.aq_a11y_atspi_refresh.argtypes = [ctypes.c_void_p]
            library.aq_a11y_atspi_destroy.argtypes = [ctypes.c_void_p]

            session_daemon, session_address = start_daemon()
            daemons.append(session_daemon)
            atspi_daemon, atspi_address = start_daemon()
            daemons.append(atspi_daemon)
            session = dbus.bus.BusConnection(session_address)
            atspi = dbus.bus.BusConnection(atspi_address)
            app_bus = dbus.bus.BusConnection(atspi_address)
            connections.extend((session, atspi, app_bus))
            session.request_name('org.a11y.Bus')
            BusAddress(session, atspi_address)
            atspi.request_name('org.a11y.atspi.Registry')
            registry = Registry(atspi, ROOT_PATH)
            app_bus.request_name(APP_NAME)
            root_app = AccessibleObject(app_bus, ROOT_PATH, 75, app_id=APP_ID,
                                        children=(TOP_PATH,))
            top = AccessibleObject(app_bus, TOP_PATH, 23, name='Editor', app_id=APP_ID,
                                   extents=(10, 20, 300, 200))

            def wait_for_snapshot(predicate=None):
                context = GLib.MainContext.default()
                deadline = time.monotonic() + 15

                def ready():
                    return bool(snapshots) and (predicate is None or predicate(snapshots[-1]))

                while time.monotonic() < deadline and not ready():
                    while context.pending():
                        context.iteration(False)
                    library.aq_a11y_atspi_process(handle)
                    time.sleep(.005)
                if not ready():
                    raise AssertionError(f'timed out waiting for AT-SPI snapshot: {snapshots[-1:]}')

            def pump_until(predicate, message):
                context = GLib.MainContext.default()
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline and not predicate():
                    while context.pending():
                        context.iteration(False)
                    library.aq_a11y_atspi_process(handle)
                    time.sleep(.005)
                if not predicate():
                    raise AssertionError(message)

            def check_snapshot():
                snapshot = snapshots[-1]
                assert snapshot['complete'], snapshot
                assert len(snapshot['apps']) == 1, snapshot
                app = snapshot['apps'][0]
                assert app['bus_name'] == APP_NAME and app['has_pid'], app
                assert app['pid'] == os.getpid(), (app, os.getpid())
                assert app['app_id'] == APP_ID and app['complete'], app
                assert len(app['candidates']) == 1, app
                candidate = app['candidates'][0]
                assert candidate['path'] == TOP_PATH and candidate['name'] == 'Editor', candidate
                assert candidate['role'] == 23 and candidate['extents'] == (10, 20, 300, 200), candidate

            if library.aq_a11y_atspi_create(None, None, ctypes.byref(callbacks)):
                raise AssertionError('NULL addresses must not open the host user bus')
            handle = library.aq_a11y_atspi_create(session_address.encode(), None, ctypes.byref(callbacks))
            if not handle:
                raise AssertionError('AT-SPI transport creation failed')
            if library.aq_a11y_atspi_start(handle) < 0:
                raise AssertionError('AT-SPI transport start failed')
            wait_for_snapshot()
            check_snapshot()
            print('PASS: private GetAddress, registry traversal, PID, properties, roles, and extents')

            library.aq_a11y_atspi_destroy(handle)
            handle = None
            snapshots.clear()
            handle = library.aq_a11y_atspi_create(None, atspi_address.encode(), ctypes.byref(callbacks))
            if not handle or library.aq_a11y_atspi_start(handle) < 0:
                raise AssertionError('direct AT-SPI address transport failed')
            wait_for_snapshot()
            check_snapshot()
            print('PASS: direct AT_SPI_BUS_ADDRESS discovery without a session-bus fallback')

            snapshots.clear()
            disconnected.clear()
            root_app.hold_children = True
            library.aq_a11y_atspi_refresh(handle)
            pump_until(lambda: bool(root_app.pending_children),
                       'timed out waiting for a held root child reply')
            app_bus.release_name(APP_NAME)
            pump_until(lambda: bool(disconnected),
                       'application disappearance was not observed during enumeration')
            root_app.hold_children = False
            root_app.release_children()
            wait_for_snapshot()
            assert all(not app['has_pid'] and not app['candidates']
                       for snapshot in snapshots for app in snapshot['apps']), snapshots
            print('PASS: owner invalidation cancels and suppresses the old enumeration')

            app_bus.request_name(APP_NAME)
            snapshots.clear()
            library.aq_a11y_atspi_refresh(handle)
            wait_for_snapshot(lambda snapshot: any(
                app['has_pid'] and app['candidates'] for app in snapshot['apps']))
            check_snapshot()

            snapshots.clear()
            disconnected.clear()
            top.role_error = True
            top.role_name_error = True
            library.aq_a11y_atspi_refresh(handle)
            wait_for_snapshot()
            error_snapshot = snapshots[-1]
            assert not error_snapshot['complete'], error_snapshot
            assert len(error_snapshot['apps']) == 1, error_snapshot
            error_app = error_snapshot['apps'][0]
            assert error_app['has_pid'] and error_app['pid'] == os.getpid(), error_app
            assert not error_app['complete'] and not error_app['candidates'], error_app
            top.role_error = False
            top.role_name_error = False
            snapshots.clear()
            library.aq_a11y_atspi_refresh(handle)
            wait_for_snapshot()
            check_snapshot()
            print('PASS: D-Bus error bodies are not parsed as roles or other values')

            # Qt exposes a top-level QWidget as a depth-one filler; it is the
            # only non-frame/window/dialog role accepted as a toplevel.
            top.role = 20
            snapshots.clear()
            library.aq_a11y_atspi_refresh(handle)
            wait_for_snapshot()
            filler_snapshot = snapshots[-1]
            assert filler_snapshot['complete'], filler_snapshot
            assert len(filler_snapshot['apps']) == 1, filler_snapshot
            filler_candidates = filler_snapshot['apps'][0]['candidates']
            assert len(filler_candidates) == 1, filler_candidates
            assert filler_candidates[0]['path'] == TOP_PATH, filler_candidates
            assert filler_candidates[0]['name'] == 'Editor', filler_candidates
            assert filler_candidates[0]['role'] == 20, filler_candidates
            top.role = 23
            snapshots.clear()
            library.aq_a11y_atspi_refresh(handle)
            wait_for_snapshot()
            check_snapshot()
            print('PASS: depth-one filler role is accepted as a Qt-style toplevel')

            foreign_bus = dbus.bus.BusConnection(atspi_address)
            connections.append(foreign_bus)
            foreign_bus.request_name(FOREIGN_APP_NAME)
            AccessibleObject(foreign_bus, FOREIGN_PATH, 23, name='Foreign',
                             extents=(1, 2, 3, 4))
            # If child_bus is discarded, this decoy is returned as the child.
            AccessibleObject(app_bus, FOREIGN_PATH, 23, name='Wrong',
                             extents=(5, 6, 7, 8))
            root_app.children = [FOREIGN_PATH]
            root_app.child_bus = FOREIGN_APP_NAME
            snapshots.clear()
            disconnected.clear()
            library.aq_a11y_atspi_refresh(handle)
            wait_for_snapshot()
            foreign_snapshot = snapshots[-1]
            assert not foreign_snapshot['complete'], foreign_snapshot
            assert len(foreign_snapshot['apps']) == 1, foreign_snapshot
            foreign_app = foreign_snapshot['apps'][0]
            assert foreign_app['has_pid'] and foreign_app['pid'] == os.getpid(), foreign_app
            assert not foreign_app['complete'], foreign_app
            assert not foreign_app['candidates'], foreign_app
            root_app.children = [TOP_PATH]
            root_app.child_bus = APP_NAME
            snapshots.clear()
            library.aq_a11y_atspi_refresh(handle)
            wait_for_snapshot()
            check_snapshot()
            print('PASS: foreign (so) children are incomplete, not queried on the app bus')

            snapshots.clear()
            disconnected.clear()
            app_bus.close()
            wait_for_snapshot()
            assert disconnected, 'application disappearance did not invalidate the transport'
            assert not snapshots[-1]['apps'] or not snapshots[-1]['apps'][0]['has_pid'], snapshots[-1]
            print('PASS: AT-SPI application disappearance invalidation')
    finally:
        if handle is not None and library is not None:
            library.aq_a11y_atspi_destroy(handle)
        for connection in connections:
            connection.close()
        for daemon in daemons:
            daemon.terminate()
            try:
                daemon.wait(timeout=5)
            except subprocess.TimeoutExpired:
                daemon.kill()


if __name__ == '__main__':
    main()
