#!/usr/bin/env python3
"""Directional focus must skip minimized windows.

A minimized window keeps stale geometry and cannot receive focus. Before the
fix, directionalNeighbor could select it as the nearest neighbor, stalling
focus_left/right on an unreachable window. This spawns three scrolling columns,
minimizes the leftmost, and asserts directional focus reaches the visible
neighbors instead of getting stuck.
"""
import json
import os
from pathlib import Path
import queue
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(os.environ.get('AQUEOUS_COMPOSITOR_BIN', ROOT / 'zig-out/bin/aqueous'))
CTL = Path(os.environ.get('AQUEOUSCTL_BIN', ROOT / 'zig-out/bin/aqueousctl'))
KEY_H, KEY_L, KEY_N, SUPER = 35, 38, 49, 64


def wait_for(check, timeout=8):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(.04)
    raise AssertionError('condition timed out')


with tempfile.TemporaryDirectory(prefix='aqueous-focus-minimized-') as temporary:
    base = Path(temporary)
    protocols = {
        'xdg-shell': '/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml',
        'xdg-activation': '/usr/share/wayland-protocols/staging/xdg-activation/xdg-activation-v1.xml',
        'shortcuts': '/usr/share/wayland-protocols/unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml',
        'virtual-keyboard': ROOT / 'protocol/upstream/virtual-keyboard-unstable-v1.xml',
        'layer-shell': ROOT / 'protocol/upstream/wlr-layer-shell-unstable-v1.xml',
        'session-lock': '/usr/share/wayland-protocols/staging/ext-session-lock/ext-session-lock-v1.xml',
        'aqueous-shell': ROOT / 'protocol/aqueous-shell-v1.xml',
        'ext-workspace': ROOT / 'protocol/upstream/ext-workspace-v1.xml',
        'pointer-constraints': '/usr/share/wayland-protocols/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml',
    }
    generated = []
    for name, xml in protocols.items():
        subprocess.run(['wayland-scanner', 'client-header', str(xml), str(base / f'{name}-client-protocol.h')], check=True)
        code = base / f'{name}.c'
        subprocess.run(['wayland-scanner', 'private-code', str(xml), str(code)], check=True)
        generated.append(str(code))
    fixture = base / 'shell-client'
    subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-I' + str(base),
                    str(ROOT / 'scripts/fixtures/shell-client.c'), *generated,
                    '-lwayland-client', '-lxkbcommon', '-o', str(fixture)], check=True)

    runtime = base / 'runtime'
    runtime.mkdir(mode=0o700)
    (base / 'config').mkdir()
    (base / 'home').mkdir()
    wm = base / 'wm.toml'
    wm.write_text((ROOT / 'scripts/fixtures/scrolling-viewport-wm.toml').read_text() +
                  '\n[input]\nfocus_at_boundary = "stop"\nfocus_follows_mouse = false\n')
    env = {k: v for k, v in os.environ.items() if not k.startswith('AQUEOUS_')}
    env.update(XDG_RUNTIME_DIR=str(runtime), XDG_CONFIG_HOME=str(base / 'config'),
               HOME=str(base / 'home'), WLR_BACKENDS='headless',
               WLR_HEADLESS_OUTPUTS='1', WLR_RENDERER='pixman', AQUEOUS_CONFIG=str(wm))
    for key in ('WAYLAND_DISPLAY', 'DISPLAY', 'LD_PRELOAD', 'DBUS_SESSION_BUS_ADDRESS'):
        env.pop(key, None)
    children = []
    log = (base / 'compositor.log').open('w+')
    compositor = subprocess.Popen([str(BIN), '-no-xwayland', '-log-level', 'debug', '-c', 'true'],
                                  env=env, stdout=log, stderr=log)
    children.append(compositor)
    try:
        def ready():
            assert compositor.poll() is None, 'compositor exited'
            return next((p for p in runtime.glob('wayland-*') if p.is_socket()), None)
        env['WAYLAND_DISPLAY'] = wait_for(ready).name

        def ctl(*args):
            result = subprocess.run([str(CTL), *args, '--json'], env=env, timeout=5,
                                    stdout=subprocess.PIPE, stderr=log, check=True)
            return json.loads(result.stdout)

        def records(kind):
            return [r for r in ctl('shell', 'snapshot')['upsert'] if r['kind'] == kind]

        def window(wid):
            return next(w for w in records('window') if w['id'] == wid)

        def focused():
            return records('seat')[0]['window']

        def probe(role):
            process = subprocess.Popen([str(fixture), role], env=env, stdin=subprocess.PIPE,
                                       stdout=subprocess.PIPE, stderr=log, text=True)
            children.append(process)
            messages = queue.Queue()

            def read():
                for line in process.stdout:
                    messages.put(line.strip())
            threading.Thread(target=read, daemon=True).start()
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                try:
                    if messages.get(timeout=.1) == 'ready':
                        return process
                except queue.Empty:
                    pass
            raise AssertionError(f'{role} probe not ready')

        def spawn():
            known = {w['id'] for w in records('window')}
            probe('window')
            window_new = wait_for(lambda: next((w for w in records('window') if w['id'] not in known), None))
            wait_for(lambda: focused() == window_new['id'])
            return window_new['id']

        inputs = probe('input')

        def send(code, mods=SUPER):
            inputs.stdin.write(f'chord {code} {mods}\n')
            inputs.stdin.flush()

        # Three scrolling columns, left to right: a, b, c. Focus lands on c.
        a, b, c = spawn(), spawn(), spawn()
        ordered = sorted((a, b, c), key=lambda wid: window(wid)['geometry']['x'])
        assert ordered == [a, b, c], ordered

        # Minimize the leftmost column while it is focused.
        ctl('window', 'activate', '--id', a)
        wait_for(lambda: focused() == a)
        send(KEY_N)  # toggle_minimize
        wait_for(lambda: window(a)['layout'] == 'minimized' and focused() != a)

        # From the rightmost column, focus_left must reach the visible middle
        # column, not stall on the minimized leftmost one.
        ctl('window', 'activate', '--id', c)
        wait_for(lambda: focused() == c)
        send(KEY_H)
        wait_for(lambda: focused() == b)
        time.sleep(.15)
        assert focused() == b, focused()

        # The minimized column is unreachable: focus_left stops at b.
        send(KEY_H)
        time.sleep(.3)
        assert focused() == b, focused()

        # focus_right still moves normally among visible columns.
        send(KEY_L)
        wait_for(lambda: focused() == c)
        assert focused() == c, focused()
        print('PASS: directional focus skips minimized windows', flush=True)
    except BaseException:
        log.seek(0)
        print(log.read()[-6000:])
        raise
    finally:
        for child in reversed(children):
            if child.poll() is None:
                child.terminate()
        for child in children:
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        log.close()