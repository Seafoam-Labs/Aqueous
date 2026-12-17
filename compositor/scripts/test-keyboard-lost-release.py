#!/usr/bin/env python3
"""Lost key-release recovery regression; never uses the host display.

A key whose release never arrives (dropped from the seat queue, lost over a
wireless link, or swallowed across an Xwayland grab transition while held)
must not stay swallowed forever. Keyboard.processKey reconciles a press for a
keycode the same device already reports as held by releasing the stale group
press first, so subsequent presses are delivered again.

Requires a compositor built with -Dinput-activity-testing=true (the inject
control socket). Run:
    python3 scripts/test-keyboard-lost-release.py --compositor zig-out/bin/aqueous
"""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]

# evdev keycode for 'c'; the fixture logs key delivery without the keycode, so
# the test presses a single key and counts press/release deliveries for it.
KEY_C = 46


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compositor', type=Path, default=ROOT / 'zig-out/bin/aqueous')
    args = parser.parse_args()
    work = Path(tempfile.mkdtemp(prefix='aqueous-lost-release-'))
    print(f'Artifacts: {work}', flush=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith(('AQUEOUS_', 'WLR_'))}
    for key in ('DISPLAY', 'WAYLAND_DISPLAY', 'WAYLAND_SOCKET', 'LD_PRELOAD', 'DBUS_SESSION_BUS_ADDRESS'):
        env.pop(key, None)
    for name in ('runtime', 'config', 'home', 'state', 'cache'):
        (work / name).mkdir(mode=0o700)
    env.update(XDG_RUNTIME_DIR=str(work / 'runtime'), XDG_CONFIG_HOME=str(work / 'config'),
               HOME=str(work / 'home'), XDG_STATE_HOME=str(work / 'state'), XDG_CACHE_HOME=str(work / 'cache'),
               XDG_CONFIG_DIRS=str(work / 'config'), WLR_BACKENDS='headless', WLR_HEADLESS_OUTPUTS='1',
               WLR_RENDERER='pixman')
    generated = []
    for name, xml in {
        'activity': ROOT / 'protocol/aqueous-input-activity-v1.xml',
        'xdg-shell': Path('/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml'),
        'session-lock': Path('/usr/share/wayland-protocols/staging/ext-session-lock/ext-session-lock-v1.xml'),
    }.items():
        subprocess.run(['wayland-scanner', 'client-header', xml, work / f'{name}-client-protocol.h'], check=True)
        code = work / f'{name}.c'
        subprocess.run(['wayland-scanner', 'private-code', xml, code], check=True)
        generated.append(code)
    client_binary = work / 'client'
    subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', f'-I{work}',
                    ROOT / 'scripts/fixtures/input-activity-client.c', *generated,
                    '-lwayland-client', '-o', client_binary], check=True)
    control, child_control = socket.socketpair()
    control.settimeout(5)
    logs, clients = [], []
    log = (work / 'compositor.log').open('w')
    compositor = subprocess.Popen([args.compositor.resolve(), '-no-xwayland', '-log-level', 'error',
                                   '-input-activity-test-fd', str(child_control.fileno())],
                                  env=env, pass_fds=[child_control.fileno()], stdout=log, stderr=log)
    child_control.close()

    def wait(predicate, message, timeout=5):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            assert compositor.poll() is None, f'compositor exited: {(work / "compositor.log").read_text()}'
            value = predicate()
            if value:
                return value
            time.sleep(.01)
        raise AssertionError(message)

    def inject(command):
        control.sendall((command + '\n').encode())
        assert control.recv(64) == b'ok\n', command

    def events(kind=None):
        result = []
        for line in (work / 'client.jsonl').read_text().splitlines():
            try:
                event = json.loads(line)
                if kind is None or event['event'] == kind:
                    result.append(event)
            except ValueError:
                pass
        return result

    def delivered(pressed):
        return sum(1 for e in events('key-delivered') if e.get('pressed') is pressed)

    def launch():
        out, err = (work / 'client.jsonl').open('w'), (work / 'client.log').open('w')
        logs.extend((out, err))
        child = subprocess.Popen([client_binary, '--latency'], env=env, stdin=subprocess.PIPE, stdout=out, stderr=err)
        clients.append(child)
        wait(lambda: events('connected'), 'client did not connect')
        return child

    def command(child, value):
        before = len(events('command'))
        child.stdin.write((value + '\n').encode()); child.stdin.flush()
        wait(lambda: len(events('command')) > before, f'{value}: {(work / "client.log").read_text()}')

    try:
        env['WAYLAND_DISPLAY'] = wait(lambda: next((p.name for p in (work / 'runtime').glob('wayland-*') if p.is_socket()), None), 'no display')
        ipc = wait(lambda: next((p for p in (work / 'runtime').glob('aqueous/*/ipc.sock')), None), 'no IPC')
        env['AQUEOUS_SOCKET'] = str(ipc)
        wait(lambda: (ipc.parent / 'activity.sock').exists(), 'no bootstrap')
        client = launch()
        command(client, 'window')
        wait(lambda: events('mapped'), 'client did not map')
        # The headless seat advertises no keyboard until a device exists; create
        # one (unfocused, so nothing is delivered) before focusing the client.
        inject(f'key 0 {KEY_C} 1')
        inject(f'key 0 {KEY_C} 0')
        ctl = args.compositor.resolve().parent / 'aqueousctl'

        def window():
            windows = json.loads(subprocess.check_output([ctl, 'windows', '--json'], env=env, text=True))
            return next((w for w in windows if w.get('app_id') == 'aqueous-activity-test-window'), None)
        target = wait(window, 'window was not managed')
        result = subprocess.run([ctl, 'window', 'activate', '--id', str(target['id']), '--seat', 'default', '--json'],
                                env=env, check=True, capture_output=True, text=True)
        assert json.loads(result.stdout)['ok'], result.stdout
        wait(lambda: 'focused' in window()['states'], 'window did not become focused')
        command(client, 'sync')
        wait(lambda: events('keyboard-focus'), 'client did not receive keyboard focus')

        # Let focus/priming artifacts settle, then measure deliveries relative
        # to a stable baseline so unrelated enter/leave events don't interfere.
        time.sleep(.2)
        base_p, base_r = delivered(True), delivered(False)

        # Baseline: a normal press is delivered.
        inject(f'key 0 {KEY_C} 1')
        wait(lambda: delivered(True) >= base_p + 1, 'initial press not delivered')

        # Lost release: the same device presses again without an intervening
        # release. Before the fix this press was swallowed (the group press
        # count never returned to zero), so no further press was ever delivered.
        # The fix reconciles the stale press (a release) and dispatches the new
        # press, so both a release and a press are delivered here.
        inject(f'key 0 {KEY_C} 1')
        wait(lambda: delivered(True) >= base_p + 2,
             'press after a lost release was swallowed (stuck press count)')
        wait(lambda: delivered(False) >= base_r + 1, 'stale press was not reconciled with a release')

        # The key keeps working: a real release and the next press deliver too.
        inject(f'key 0 {KEY_C} 0')
        wait(lambda: delivered(False) >= base_r + 2, 'release after reconciliation not delivered')
        inject(f'key 0 {KEY_C} 1')
        wait(lambda: delivered(True) >= base_p + 3, 'subsequent press not delivered')
        inject(f'key 0 {KEY_C} 0')
        wait(lambda: delivered(False) >= base_r + 3, 'final release not delivered')

        time.sleep(.2)
        assert delivered(True) == base_p + 3 and delivered(False) == base_r + 3, \
            f'unexpected delivery counts: pressed={delivered(True) - base_p} released={delivered(False) - base_r}'
        print('PASS: a key whose release was lost is reconciled and keeps delivering')
    finally:
        for child in clients:
            child.terminate()
        compositor.terminate()
        try:
            compositor.wait(timeout=5)
        except subprocess.TimeoutExpired:
            compositor.kill()
        control.close()
        for handle in logs:
            handle.close()
        log.close()


if __name__ == '__main__':
    main()
