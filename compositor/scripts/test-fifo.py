#!/usr/bin/env python3
"""FIFO wire/cache tests and numbered-frame tests in a private Aqueous session.

Use a build with -Doutput-retry-testing=true. Hardware timing remains a separate
DRM validation; headless presentation here verifies scheduling and queue order.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import socket
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compositor', type=Path, default=ROOT / 'zig-out/bin/aqueous')
    parser.add_argument('--ctl', type=Path, help='Defaults to aqueousctl beside the selected compositor')
    parser.add_argument('--wlroots-prefix', type=Path, default=ROOT / '.deps/wlroots-render-hook')
    parser.add_argument('--renderer', choices=('pixman', 'vulkan'), default='pixman')
    parser.add_argument('--sanitize', action='store_true', help='Link unit fixture with ASan/UBSan (use a sanitized wlroots prefix)')
    parser.add_argument('--unit-only', action='store_true')
    args = parser.parse_args()
    work = Path(tempfile.mkdtemp(prefix='aqueous-fifo-tests-'))
    print(f'Artifacts: {work}', flush=True)
    env = dict(os.environ)
    prefix = args.wlroots_prefix.resolve()
    env['PKG_CONFIG_PATH'] = str(prefix / 'lib/pkgconfig')
    env['LD_LIBRARY_PATH'] = str(prefix / 'lib')
    children, files, results = [], [], []

    def run(command, **kwargs):
        return subprocess.run([str(v) for v in command], env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              timeout=30, **kwargs)

    def checked(command):
        result = run(command)
        assert result.returncode == 0, result.stdout
        return result.stdout

    def record(name, **details):
        results.append(dict(case=name, passed=True, **details))
        print(f'PASS {name}', flush=True)

    def request(**data):
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(3)
            client.connect(str(runtime / 'aqueous/outputd.sock'))
            client.sendall(json.dumps(data).encode() + b'\n')
            with client.makefile('r') as response:
                value = json.loads(response.readline())
        assert value.get('ok'), value
        return value

    def ctl(*values):
        binary = args.ctl or args.compositor.with_name('aqueousctl')
        return json.loads(checked([binary.resolve(), *values, '--json']))

    def launch(command, label):
        out, err = (work / f'{label}.jsonl').open('w'), (work / f'{label}.log').open('w')
        files.extend((out, err))
        child = subprocess.Popen([str(v) for v in command], env=env, stdin=subprocess.PIPE,
                                 stdout=out, stderr=err, start_new_session=True)
        children.append(child)
        return child

    def events(label='client'):
        return [json.loads(line) for line in (work / f'{label}.jsonl').read_text().splitlines() if line.endswith('}')]

    def wait(predicate, description, timeout=8):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            assert compositor.poll() is None, 'private compositor exited; see compositor.log'
            value = predicate()
            if value:
                return value
            time.sleep(.01)
        raise AssertionError(description)

    def burst(client, label, count=8):
        previous = max(e['frame'] for e in events(label) if e['event'] == 'submitted')
        client.stdin.write(b'b'); client.stdin.flush()
        expected = list(range(previous + 1, previous + count + 1))
        wait(lambda: len([e for e in events(label) if e['event'] == 'presented' and e['frame'] in expected]) == count,
             f'{label}: queued frames failed to present in order')
        selected = [e for e in events(label) if e['event'] in ('presented', 'discarded') and e['frame'] in expected]
        assert all(e['event'] == 'presented' for e in selected), selected
        assert [e['frame'] for e in selected] == expected, selected
        return selected

    try:
        generated = []
        for name, xml in {
            'fifo-v1': '/usr/share/wayland-protocols/staging/fifo/fifo-v1.xml',
            'xdg-shell': '/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml',
            'presentation-time': '/usr/share/wayland-protocols/stable/presentation-time/presentation-time.xml',
        }.items():
            checked(['wayland-scanner', 'client-header', xml, work / f'{name}-client-protocol.h'])
            code = work / f'{name}.c'
            checked(['wayland-scanner', 'private-code', xml, code])
            generated.append(code)
        flags = checked(['pkg-config', '--cflags', '--libs', 'wlroots-0.20', 'wayland-client', 'wayland-server']).split()
        checked(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-g',
                 *(['-fsanitize=address,undefined'] if args.sanitize else []), f'-I{work}',
                 ROOT / 'scripts/fixtures/wlroots-fifo.c', generated[0], '-o', work / 'unit', *flags])
        for case in ('normal', 'duplicate', 'dead-set', 'dead-wait', 'bypass', 'no-latch', 'occluded'):
            result = run([work / 'unit', *([] if case == 'normal' else [case])])
            (work / f'unit-{case}.log').write_text(result.stdout)
            negative = case in ('bypass', 'no-latch')
            expected_assertion = 'commits =='
            assert (result.returncode == -signal.SIGABRT and expected_assertion in result.stdout) if negative else (result.returncode == 0), result.stdout
            record(f'wire-cache-{case}', returncode=result.returncode)
        if args.unit_only:
            return
        checked(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-O2', f'-I{work}',
                 ROOT / 'scripts/fixtures/fifo-v1-client.c', *generated, '-lwayland-client', '-o', work / 'client'])
        for key in list(env):
            if key.startswith(('AQUEOUS_', 'WLR_')) or key in ('DISPLAY', 'WAYLAND_DISPLAY', 'WAYLAND_SOCKET', 'LD_PRELOAD', 'DBUS_SESSION_BUS_ADDRESS'):
                env.pop(key)
        runtime = work / 'runtime'
        runtime.mkdir(mode=0o700)
        for directory in ('home', 'config', 'cache', 'state'):
            (work / directory).mkdir()
        env.update(XDG_RUNTIME_DIR=str(runtime), HOME=str(work / 'home'),
                   XDG_CONFIG_HOME=str(work / 'config'), XDG_CACHE_HOME=str(work / 'cache'),
                   XDG_STATE_HOME=str(work / 'state'), WLR_BACKENDS='headless', WLR_HEADLESS_OUTPUTS='2',
                   WLR_RENDERER=args.renderer, WLR_SCENE_DISABLE_DIRECT_SCANOUT='1')
        for name in ('CONFIG', 'RULES', 'OUTPUTS', 'INPUT', 'LAYOUT'):
            path = work / f'{name.lower()}.toml'; path.write_text('')
            env[f'AQUEOUS_{name}'] = str(path)
        # The pacing regression's second client must stay visible above a
        # fullscreen driver: the pip layer stacks above fullscreen.
        (work / 'rules.toml').write_text('')
        (work / 'config.toml').write_text('''[layout]
default = "floating"
gaps_outer = 0
gaps_inner = 0
border_width = 0
[blur]
enabled = false
[opacity]
enabled = false
[workspace_transition]
enabled = false
[input]
focus_follows_mouse = false
''')
        (work / 'binaries.json').write_text(json.dumps({str(p): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in (args.compositor.resolve(), prefix / 'lib/libwlroots-0.20.so')}))
        compositor = launch([args.compositor.resolve(), '-no-xwayland', '-log-level', 'info', '-c', 'true'], 'compositor')
        env['WAYLAND_DISPLAY'] = wait(lambda: next((p.name for p in runtime.glob('wayland-*') if p.is_socket()), None), 'no Wayland socket')
        wait(lambda: (runtime / 'aqueous/outputd.sock').exists(), 'no output service')
        names = [o['name'] for o in request(op='list')['outputs']]
        assert len(names) == 2
        request(op='set', changes=[dict(name=names[0], mode='640x480@60', position=[0, 0]),
                                   dict(name=names[1], mode='640x480@144', position=[640, 0], scale=1.25, transform='90')])
        # Verify failure injection exists before claiming recovery coverage.
        request(op='test_output_retry', name=names[0])
        client = launch([work / 'client', 'aqueous.fifo', names[0], '8'], 'client')
        wait(lambda: any(e['event'] == 'presented' for e in events()), 'initial frame not presented')
        time.sleep(.3)
        # A client with a minimum size still needs only one flip per draw.
        def single_frame(command):
            seq = request(op='test_output_retry', name=names[0])['commit_seq']
            previous = max(e['frame'] for e in events() if e['event'] == 'submitted')
            client.stdin.write(command); client.stdin.flush()
            wait(lambda: any(e['event'] == 'presented' and e['frame'] > previous for e in events()),
                 'single FIFO frame did not present')
            time.sleep(.1)
            commits = request(op='test_output_retry', name=names[0])['commit_seq'] - seq
            assert commits == 1, (command, commits)

        single_frame(b'd')
        record('unchanged-size-hints')
        single_frame(b'w')
        record('fifo-wait-without-damage')
        samples = burst(client, 'client')
        # Headless is a simulated refresh clock, not proof of DRM latch timing.
        assert samples[-1]['ms'] - samples[0]['ms'] >= 50, samples
        record('60hz-queued-numbered-frames', samples=samples)
        fast = launch([work / 'client', 'aqueous.fifo-fast', names[1], '8'], 'fast')
        wait(lambda: any(e['event'] == 'presented' for e in events('fast')), 'fast output did not present')
        time.sleep(.3)
        record('144hz-queued-numbered-frames', samples=burst(fast, 'fast'))
        # Pacing regression: a recovering output must keep pacing its clients at
        # the refresh cadence. Six consecutive commit rejects used to silence
        # frame callbacks for the whole doubling backoff (~440 ms at 144 Hz),
        # starving FIFO present loops on this output while the other output
        # kept presenting (the fullscreen-video stutter class). Callbacks pace
        # clients; commits pace the panel.
        def concurrent_bursts():
            # Drive both outputs at once: the perturbed one must keep pacing
            # its client while the healthy one presents straight through.
            before_slow = max(e['frame'] for e in events() if e['event'] == 'submitted')
            before_fast = max(e['frame'] for e in events('fast') if e['event'] == 'submitted')
            last_ms = max(e['ms'] for e in events('fast') if e['event'] == 'presented')
            client.stdin.write(b'b'); client.stdin.flush()
            fast.stdin.write(b'b'); fast.stdin.flush()
            wait(lambda: len([e for e in events() if e['event'] == 'presented'
                              and before_slow < e['frame'] <= before_slow + 8]) == 8,
                 'slow output stalled during fast-output recovery')
            wait(lambda: len([e for e in events('fast') if e['event'] == 'presented'
                              and before_fast < e['frame'] <= before_fast + 8]) == 8,
                 'fast output stalled during recovery')
            slow_samples = [e for e in events() if e['event'] == 'presented'
                            and before_slow < e['frame'] <= before_slow + 8]
            fast_samples = [e for e in events('fast') if e['event'] == 'presented'
                            and before_fast < e['frame'] <= before_fast + 8]
            return (fast_samples[0]['ms'] - last_ms,
                    [b['ms'] - a['ms'] for a, b in zip(fast_samples, fast_samples[1:])],
                    [b['ms'] - a['ms'] for a, b in zip(slow_samples, slow_samples[1:])])

        # Six transient rejects at one refresh period each plus one period of
        # presentation latency; the old doubling ladder needed ~440 ms of
        # client silence at 144 Hz and ~1 s at 60 Hz.
        def assert_paced(first_gap, fast_gaps, slow_gaps, period_ms, first_periods=7):
            # first_gap spans the whole injected episode (panel pause); the
            # client-starvation bounds are the within-burst gaps and the
            # callback-cadence probe below.
            assert first_gap <= first_periods * period_ms + 20, (first_gap, fast_gaps)
            assert max(fast_gaps) <= 2.5 * period_ms + 8, fast_gaps
            assert max(slow_gaps) <= 60, slow_gaps

        # (a) A rejected direct-scanout framebuffer is rebuilt as plain
        # composition in the same frame: no recovery episode, no client stall.
        request(op='test_output_retry', name=names[1], action='arm', stage='output_commit', count=6)
        first_gap, fast_gaps, slow_gaps = concurrent_bursts()
        assert_paced(first_gap, fast_gaps, slow_gaps, 1000 / 144)
        probe = request(op='test_output_retry', name=names[1])
        assert probe['fault_remaining'] == 0, probe
        assert probe['retry_episodes'] == 0 or probe['pacing_max_gap_ms'] <= 40, probe
        record('scanout-reject-rebuilt-same-frame', first_gap_ms=first_gap, fast_gaps=fast_gaps,
               slow_gaps=slow_gaps, retry_episodes=probe['retry_episodes'])
        # (b) A genuine consecutive-failure recovery episode on the 60 Hz
        # output. Opacity forces GPU composition, so there is no scanout buffer
        # to rebuild and six injected output_commit rejects stay consecutive:
        # the old doubling ladder silenced callbacks for ~1 s here. The client
        # must keep presenting at the refresh cadence.
        (work / 'rules.toml').write_text('[[window]]\napp_id = "aqueous.fifo"\nopacity = 0.9\n')
        ctl('session', 'reload')
        time.sleep(.3)
        before_fast = max(e['frame'] for e in events('fast') if e['event'] == 'submitted')
        before_slow = max(e['frame'] for e in events() if e['event'] == 'submitted')
        arm_ms = request(op='test_output_retry', name=names[0], action='arm',
                         stage='output_commit', count=6)['now_ms']
        client.stdin.write(b'b'); client.stdin.flush()
        fast.stdin.write(b'b'); fast.stdin.flush()
        wait(lambda: len([e for e in events('fast') if e['event'] == 'presented'
                          and before_fast < e['frame'] <= before_fast + 8]) == 8,
             'healthy output stalled during other-output recovery')
        wait(lambda: len([e for e in events() if e['event'] == 'presented'
                          and before_slow < e['frame'] <= before_slow + 8]) == 8,
             'recovering output stopped pacing its client')
        fast_samples = [e for e in events('fast') if e['event'] == 'presented'
                        and before_fast < e['frame'] <= before_fast + 8]
        slow_samples = [e for e in events() if e['event'] == 'presented'
                        and before_slow < e['frame'] <= before_slow + 8]
        first_gap = slow_samples[0]['ms'] - arm_ms
        fast_gaps = [b['ms'] - a['ms'] for a, b in zip(slow_samples, slow_samples[1:])]
        slow_gaps = [b['ms'] - a['ms'] for a, b in zip(fast_samples, fast_samples[1:])]
        assert_paced(first_gap, fast_gaps, slow_gaps, 1000 / 60, first_periods=12)
        probe = request(op='test_output_retry', name=names[0])
        assert probe['retry_episodes'] >= 1, probe
        assert probe['pacing_max_gap_ms'] <= 40, probe
        record('recovering-output-paces-clients', first_gap_ms=first_gap, client_gaps=fast_gaps,
               healthy_gaps=slow_gaps, pacing_max_gap_ms=probe['pacing_max_gap_ms'],
               retry_episodes=probe['retry_episodes'])
        (work / 'rules.toml').write_text('')
        ctl('session', 'reload')
        time.sleep(.3)
        for stage in ('scene_build', 'output_commit', 'fallback_build', 'fallback_commit'):
            request(op='test_output_retry', name=names[0], action='arm', stage=stage, count=2,
                    overlay=stage.startswith('fallback'))
            record(f'recovery-{stage}', samples=burst(client, 'client'))
        client.stdin.write(b'h'); client.stdin.flush(); time.sleep(.15)
        previous = max(e['frame'] for e in events() if e['event'] == 'submitted')
        client.stdin.write(b'm'); client.stdin.flush()
        wait(lambda: any(e['event'] == 'presented' and e['frame'] > previous for e in events()), 'FIFO remap stalled')
        time.sleep(.2)
        record('detach-remap', samples=burst(client, 'client'))
        cover = launch([work / 'client', 'aqueous.fifo-cover', names[0], '8'], 'cover')
        wait(lambda: any(e['event'] == 'presented' for e in events('cover')), 'cover did not present')
        time.sleep(.2)
        output_seq = request(op='test_output_retry', name=names[0])['commit_seq']
        previous = max(e['frame'] for e in events() if e['event'] == 'submitted')
        client.stdin.write(b'b'); client.stdin.flush()
        wait(lambda: len([e for e in events() if e['event'] == 'discarded' and previous < e['frame'] <= previous + 8]) >= 7,
             'occluded FIFO queue did not drain while covered')
        hidden = [e for e in events() if e['event'] == 'discarded'
                  and previous < e['frame'] <= previous + 8]
        # The covered surface stays on the 60 Hz output. Allow one interval
        # of dispatch jitter when checking that its queue drained at output pace.
        assert hidden[-1]['ms'] - hidden[0]['ms'] >= (len(hidden) - 2) * 1000 / 60, hidden
        assert request(op='test_output_retry', name=names[0])['commit_seq'] - output_seq >= len(hidden) - 1
        record('occluded-fifo-output-paced', samples=hidden)
        cover.stdin.write(b'q'); cover.stdin.flush(); cover.wait(timeout=3)
        wait(lambda: any(e['event'] == 'presented' and e['frame'] >= previous + 8 for e in events()),
             'uncovered FIFO surface did not resume')
        time.sleep(.2)
        record('occluded-queue-forward-progress')
        # Exercise scene suspension, not focus-based guesses about visibility.
        windows = ctl('windows')
        (work / 'windows.json').write_text(json.dumps(windows, indent=2))
        window = next(w for w in windows if w.get('app_id') == 'aqueous.fifo')
        snapshot = ctl('shell', 'snapshot')['upsert']
        output_record = next(o for o in snapshot if o['kind'] == 'output' and o['name'] == names[0])
        active = output_record['active_workspace']
        inactive = next(w['id'] for w in snapshot if w['kind'] == 'workspace'
                        and w['output'] == output_record['id'] and w['id'] != active)

        def hidden_burst(label):
            time.sleep(.2)
            output_seq = request(op='test_output_retry', name=names[0])['commit_seq']
            previous = max(e['frame'] for e in events() if e['event'] == 'submitted')
            client.stdin.write(b'b'); client.stdin.flush()
            wait(lambda: len([e for e in events() if e['event'] == 'discarded'
                              and previous < e['frame'] <= previous + 8]) >= 7,
                 f'{label}: hidden FIFO stopped making progress')
            samples = [e for e in events() if e['event'] == 'discarded'
                       and previous < e['frame'] <= previous + 8]
            # A hidden view can retain an entered output. Only an unpaced
            # output leaves the queue on the 40 Hz hidden timer.
            intervals = len(samples) - 1
            commits = request(op='test_output_retry', name=names[0])['commit_seq'] - output_seq
            minimum_ms = (intervals - 1) * 1000 / 60 if commits >= intervals else intervals * 25 - 10
            assert samples[-1]['ms'] - samples[0]['ms'] >= minimum_ms, samples
            record(label, samples=samples)
            return previous + 8

        for label in ('inactive-workspace', 'minimized', 'overview'):
            if label == 'inactive-workspace':
                ctl('workspace', 'activate', '--id', inactive)
            elif label == 'overview':
                ctl('overview', 'show', '--output', names[0])
            else:
                ctl('window', 'state', '--id', window['id'], '--minimized', 'true')
            last = hidden_burst(label)
            if label == 'inactive-workspace':
                ctl('workspace', 'activate', '--id', active)
            elif label == 'overview':
                ctl('overview', 'hide')
            else:
                ctl('window', 'activate', '--id', window['id'], '--seat', 'default')
            wait(lambda: any(e['event'] == 'presented' and e['frame'] >= last for e in events()),
                 f'{label}: reveal stalled')
            time.sleep(.2)
            burst(client, 'client')

        request(op='set', changes=[dict(name=names[0], mode='640x480@240')])
        time.sleep(.2)
        record('240hz-queued-numbered-frames', samples=burst(client, 'client'))
        for i in range(10):
            burst(client, 'client')
        record('sustained-queue', frames=80)
        time.sleep(.2)
        before = len([e for e in events() if e['event'] == 'presented'])
        before_seq = request(op='test_output_retry', name=names[0])['commit_seq']
        time.sleep(.3)
        assert len([e for e in events() if e['event'] == 'presented']) == before
        idle = request(op='test_output_retry', name=names[0])
        assert idle['commit_seq'] == before_seq and not idle['timer_armed'], idle
        record('client-and-output-idle')

        # Use the diagnostic VRR backend with a fully covered toplevel and a
        # desynchronized game subsurface. Only the child is producing content.
        def probe(action='status', **args):
            return request(op='test_output_retry', name=names[0], action=action, **args)

        probe('vrr_backend', enabled=True)
        request(op='set', changes=[dict(name=names[0], adaptive_sync=True)])
        wait(lambda: probe()['actual_vrr'], 'virtual VRR backend did not activate')
        game = launch([work / 'client', 'aqueous.game', names[0], '8'], 'game')
        wait(lambda: any(e['event'] == 'presented' for e in events('game')), 'game did not present')
        wait(lambda: any(w.get('app_id') == 'aqueous.game' and {'focused', 'fullscreen'} <= set(w['states'])
                         for w in ctl('windows')), 'fullscreen game did not receive focus on launch')
        record('fullscreen-focus-on-launch')
        game.stdin.write(b's'); game.stdin.flush()
        wait(lambda: sum(e['event'] == 'presented' for e in events('game')) >= 2, 'subsurface did not present')
        time.sleep(.2)
        burst(game, 'game')
        seq = probe()['commit_seq']
        client.stdin.write(b'd'); client.stdin.flush()
        wait(lambda: probe()['repaint_delay'] == 'waiting', 'covered FIFO did not wait for the game')
        assert probe()['commit_seq'] == seq
        burst(game, 'game')
        time.sleep(.06)
        assert probe()['commit_seq'] == seq + 8, 'background request forced another refresh'
        record('vrr-covered-fifo-shares-game-frames')

        def paced(client, label, count, interval):
            previous = max(e['frame'] for e in events(label) if e['event'] == 'submitted')
            for _ in range(count):
                client.stdin.write(b'd'); client.stdin.flush()
                time.sleep(interval)
            expected = list(range(previous + 1, previous + count + 1))
            wait(lambda: len([e for e in events(label) if e['event'] == 'presented' and e['frame'] in expected]) == count,
                 f'{label}: paced frames did not present')

        # A ~20 fps fullscreen game is below the old 30 Hz floor. Attribution
        # follows new content regardless of cadence, so it must still be selected.
        paced(game, 'game', 6, .05)
        assert probe()['repaint_content'], 'slow fullscreen driver was not selected for attribution'
        record('vrr-slow-driver-attribution')

        # ~12 fps: below the old floor the driver was ignored entirely. Now it
        # engages the repaint delay, and the 33 ms fallback still releases it.
        paced(game, 'game', 4, .08)
        assert probe()['repaint_pace'], 'slow fullscreen driver was not selected for pacing'
        seq = probe()['commit_seq']
        client.stdin.write(b'd'); client.stdin.flush()
        wait(lambda: probe()['repaint_delay'] == 'waiting', 'slow driver did not engage repaint delay')
        wait(lambda: probe()['commit_seq'] > seq, 'fallback did not release background repaint')
        record('vrr-slow-driver-pacing')

        # The game still owns its output when the keyboard moves elsewhere.
        def app_window(app_id):
            return next(w for w in ctl('windows') if w.get('app_id') == app_id)

        def activate(app_id):
            ctl('window', 'activate', '--id', app_window(app_id)['id'], '--seat', 'default')
            wait(lambda: 'focused' in app_window(app_id)['states'], f'{app_id} did not receive focus')

        activate('aqueous.fifo-fast')
        assert app_window('aqueous.fifo-fast')['output'] == names[1]
        assert 'fullscreen' in app_window('aqueous.game')['states']
        time.sleep(.2)
        burst(game, 'game')
        seq = probe('damage')['commit_seq']
        wait(lambda: probe()['repaint_delay'] == 'waiting', 'background damage was not deferred')
        wait(lambda: probe()['commit_seq'] > seq, 'idle driver blocked the fallback frame')
        time.sleep(.1)
        assert probe()['commit_seq'] == seq + 1 and probe()['repaint_delay'] == 'idle'
        record('vrr-idle-driver-fallback')

        # The same client in a normal window must not throttle the desktop.
        activate('aqueous.game')
        ctl('window', 'state', '--id', app_window('aqueous.game')['id'], '--fullscreen', 'false')
        wait(lambda: 'fullscreen' not in app_window('aqueous.game')['states'], 'game stayed fullscreen')
        time.sleep(.2)
        assert probe()['actual_vrr']
        burst(game, 'game')
        seq = probe('damage')['commit_seq']

        def desktop_repaint():
            status = probe()
            assert status['repaint_delay'] == 'idle', 'desktop repaint waited for the focused window'
            return status['commit_seq'] > seq

        wait(desktop_repaint, 'desktop damage did not repaint')
        record('vrr-independent-desktop-repaint')
    finally:
        for child in reversed(children):
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGTERM)
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(child.pid, signal.SIGKILL); child.wait()
        for file in files:
            file.close()
        (work / 'results.json').write_text(json.dumps(results, indent=2))


if __name__ == '__main__':
    main()
