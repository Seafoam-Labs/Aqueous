#!/usr/bin/env python3
"""Headless regression for scrolling admission placement rules (issue #141).

Verifies that scrolling_index converges to the configured column order
regardless of application start order, that reloads never re-sort arranged
windows, and that scrolling_position overrides the global new-window position
for a single window.

Use a diagnostic build with -Dvulkan-effects=false (pixman rendering).
"""

import json
import os
from pathlib import Path
import shlex
import socket
import subprocess
import tempfile
import time


def main():
    here = Path(__file__).resolve().parents[1]
    compositor = os.environ.get('AQUEOUS_COMPOSITOR_BIN', str(here / 'zig-out/bin/aqueous'))
    ctl = os.environ.get('AQUEOUSCTL_BIN', str(here / 'zig-out/bin/aqueousctl'))
    work = Path(tempfile.mkdtemp(prefix='aqueous-rule-scrolling-position-'))
    env = {k: v for k, v in os.environ.items() if not k.startswith(('AQUEOUS_', 'WLR_'))}
    for name in ('LD_PRELOAD', 'WAYLAND_SOCKET', 'DISPLAY', 'WAYLAND_DISPLAY', 'DBUS_SESSION_BUS_ADDRESS'):
        env.pop(name, None)
    processes, logs = [], []

    def run(*command):
        return subprocess.check_output(command, env=env, text=True, stderr=subprocess.PIPE, timeout=10)

    def launch(command, name, **extra):
        log = (work / f'{name}.log').open('w')
        logs.append(log)
        process = subprocess.Popen(command, env=dict(env, **extra), stdout=log, stderr=log, text=True)
        processes.append(process)
        return process

    def wait_for(predicate, message):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            result = predicate()
            if result:
                return result
            time.sleep(0.05)
        raise AssertionError(message)

    def windows():
        return json.loads(run(ctl, 'windows', '--json'))

    def order():
        placed = [w for w in windows() if w['app_id'].startswith('aq-pos-') and w['geometry']['width'] > 0]
        return [w['app_id'] for w in sorted(placed, key=lambda w: w['geometry']['x'])]

    def expect_order(expected):
        return wait_for(lambda: order() == expected if len(order()) == len(expected) else None,
                        f'column order {order()} != {expected}')

    def key(symbol, modifiers='SUPER'):
        run('wlrctl', 'keyboard', 'type', symbol, 'modifiers', modifiers)

    def output_request(request):
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(5)
            client.connect(str(work / 'runtime/aqueous/outputd.sock'))
            client.sendall(json.dumps(request).encode() + b'\n')
            return json.loads(client.makefile().readline())

    try:
        runtime = work / 'runtime'
        runtime.mkdir(mode=0o700)
        (work / 'config').mkdir()
        (work / 'home').mkdir()
        config = work / 'wm.toml'
        rules = work / 'rules.toml'
        config.write_text('''[layout]
default = "scrolling"
gaps_outer = 8
gaps_inner = 8
border_width = 2
[layout.options.scrolling]
column_fraction = 0.5
[struts]
top = 0
bottom = 0
left = 16
right = 24
[input]
focus_follows_mouse = false
focus_new_windows = true
[workspace_transition]
enabled = false
[keybinds]
reload_rules = "Super+R"
''')

        # Startup rules assign slots out of launch order: the strip must still
        # converge to one, two, three.
        rules.write_text('''[[window]]
app_id = "aq-pos-one"
matching = "startup"
scrolling_index = 2
[[window]]
app_id = "aq-pos-two"
matching = "startup"
scrolling_index = 1
[[window]]
app_id = "aq-pos-three"
matching = "startup"
scrolling_index = 3
''')
        protocol_dir = run('pkg-config', '--variable=pkgdatadir', 'wayland-protocols').strip()
        protocol = str(Path(protocol_dir) / 'stable/xdg-shell/xdg-shell.xml')
        run('wayland-scanner', 'client-header', protocol, str(work / 'xdg-shell-client-protocol.h'))
        run('wayland-scanner', 'private-code', protocol, str(work / 'xdg-shell-protocol.c'))
        fixture = str(work / 'reference')
        run('cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-O2', '-I' + str(work),
            str(here / 'scripts/fixtures/scrolling-vertical-reference.c'),
            str(work / 'xdg-shell-protocol.c'), '-o', fixture,
            *shlex.split(run('pkg-config', '--cflags', '--libs', 'wayland-client')))
        env.update(XDG_RUNTIME_DIR=str(runtime), XDG_CONFIG_HOME=str(work / 'config'),
                   HOME=str(work / 'home'), AQUEOUS_CONFIG=str(config), AQUEOUS_RULES=str(rules),
                   WLR_BACKENDS='headless', WLR_HEADLESS_OUTPUTS='1', WLR_RENDERER='pixman')
        server = launch([compositor, '-no-xwayland', '-log-level', 'info', '-c', 'true'], 'compositor')

        def display_socket():
            assert server.poll() is None, (work / 'compositor.log').read_text()
            return next((p.name for p in runtime.glob('wayland-*') if p.is_socket()), None)

        env['WAYLAND_DISPLAY'] = wait_for(display_socket, 'No Wayland socket')
        wait_for(lambda: (runtime / 'aqueous/outputd.sock').exists(), 'No output control socket')
        output = output_request({'op': 'list'})['outputs'][0]
        viewport = int(output['current_mode']['width'] / output['scale']) - 40 - 16
        full = viewport - 4
        run('wlrctl', 'pointer', 'move', '100', '100')

        # Launch in a scrambled order within the startup settle window. The
        # configured slots are two=1, one=2, three=3.
        launch([fixture, 'aq-pos-three', 'ff0000ff', '1'], 'three')
        launch([fixture, 'aq-pos-one', 'ffff0000', '1'], 'one')
        launch([fixture, 'aq-pos-two', 'ff00ff00', '1'], 'two')
        expect_order(['aq-pos-two', 'aq-pos-one', 'aq-pos-three'])

        # Reload with swapped indices plus a visible full-width marker on one.
        # The marker proves the reload landed; the order must not change.
        rules.write_text('''[[window]]
app_id = "aq-pos-one"
matching = "startup"
scrolling_index = 3
scrolling_full_width = true
[[window]]
app_id = "aq-pos-two"
matching = "startup"
scrolling_index = 2
[[window]]
app_id = "aq-pos-three"
matching = "startup"
scrolling_index = 1
[[window]]
app_id = "aq-pos-four"
scrolling_position = "left"
[[window]]
app_id = "aq-pos-five"
scrolling_index = 99
''')
        key('r')
        wait_for(lambda: next((w for w in windows()
                               if w['app_id'] == 'aq-pos-one' and w['geometry']['width'] == full), None),
                 f'reload did not apply the full-width marker: {windows()}')
        assert order() == ['aq-pos-two', 'aq-pos-one', 'aq-pos-three'], order()

        # Focus is on two (last launched). The left rule inserts four before
        # two's column even though the global position is append.
        launch([fixture, 'aq-pos-four', 'ffffff00', '1'], 'four')
        expect_order(['aq-pos-four', 'aq-pos-two', 'aq-pos-one', 'aq-pos-three'])
        # An oversized index clamps to the far end of the order.
        launch([fixture, 'aq-pos-five', 'ff00ffff', '1'], 'five')
        expect_order(['aq-pos-four', 'aq-pos-two', 'aq-pos-one', 'aq-pos-three', 'aq-pos-five'])
    except BaseException:
        try:
            print('--- windows ---')
            print(json.dumps(windows(), indent=1)[:4000])
        except Exception as error:
            print('windows query failed:', error)
        for log in work.glob('*.log'):
            print(f'--- {log.name} ---')
            print(log.read_text(errors='replace')[-4000:])
        raise
    finally:
        for process in processes:
            if process.poll() is None:
                process.terminate()
        for process in processes:
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
        for log in logs:
            log.close()


if __name__ == '__main__':
    main()
