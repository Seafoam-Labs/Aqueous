#!/usr/bin/env python3
"""Exercise explicit virtual outputs in isolated private compositor sessions."""
import argparse
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compositor', type=Path, default=ROOT / 'zig-out/bin/aqueous')
    parser.add_argument('--ctl', type=Path, default=ROOT / 'zig-out/bin/aqueousctl')
    parser.add_argument('--renderer', default='pixman')
    args = parser.parse_args()
    work = Path(tempfile.mkdtemp(prefix='aqueous-virtual-outputs-'))
    print(f'Artifacts: {work}', flush=True)

    generated_dir = work / 'protocols'
    generated_dir.mkdir()
    xml = ROOT / 'protocol/upstream/wlr-virtual-pointer-unstable-v1.xml'
    subprocess.run(['wayland-scanner', 'client-header', xml,
                    generated_dir / 'wlr-virtual-pointer-unstable-v1-client-protocol.h'], check=True)
    subprocess.run(['wayland-scanner', 'private-code', xml,
                    generated_dir / 'wlr-virtual-pointer-unstable-v1-protocol.c'], check=True)
    flags = subprocess.check_output(['pkg-config', '--cflags', '--libs', 'wayland-client'], text=True).split()
    subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-O2',
                    f'-I{generated_dir}', ROOT / 'scripts/fixtures/virtual-pointer-suggest.c',
                    generated_dir / 'wlr-virtual-pointer-unstable-v1-protocol.c', *flags,
                    '-o', work / 'virtual-pointer-suggest'], check=True)

    env = {k: v for k, v in os.environ.items() if not k.startswith(('AQUEOUS_', 'WLR_'))}
    for key in ('DISPLAY', 'WAYLAND_DISPLAY', 'WAYLAND_SOCKET', 'LD_PRELOAD', 'DBUS_SESSION_BUS_ADDRESS'):
        env.pop(key, None)
    for name in ('home', 'config', 'cache', 'state'):
        (work / name).mkdir(mode=0o700)
    for name in ('CONFIG', 'RULES', 'OUTPUTS', 'INPUT', 'LAYOUT'):
        path = work / f'{name.lower()}.toml'
        path.write_text('')
        env[f'AQUEOUS_{name}'] = str(path)
    (work / 'config.toml').write_text(
        '[layout]\ndefault = "tile"\n[blur]\nenabled = false\n'
        '[workspace_transition]\nenabled = false\n'
        '[input]\nfocus_follows_mouse = false\n')
    env.update(HOME=str(work / 'home'), XDG_CONFIG_HOME=str(work / 'config'),
               XDG_CACHE_HOME=str(work / 'cache'), XDG_STATE_HOME=str(work / 'state'),
               WLR_RENDERER=args.renderer, WLR_SCENE_DISABLE_DIRECT_SCANOUT='1')
    bundled = args.compositor.resolve().parent.parent / 'lib/aqueous'
    env['LD_LIBRARY_PATH'] = str(bundled) + ':' + env.get('LD_LIBRARY_PATH', '')
    active = {'process': None, 'runtime': work / 'runtime', 'label': 'compositor'}
    children, logs = [], []

    def launch(label, command):
        out = (work / f'{label}.log').open('w')
        logs.append(out)
        child = subprocess.Popen([str(p) for p in command], env=env, stdin=subprocess.PIPE,
                                 stdout=out, stderr=out, text=True)
        children.append(child)
        return child

    def wait(predicate, description, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            compositor = active['process']
            if compositor.poll() is not None:
                raise AssertionError(
                    f'compositor exited: {(work / f"{active["label"]}.log").read_text()[-4000:]}')
            value = predicate()
            if value:
                return value
            time.sleep(.03)
        raise AssertionError(f'{description}; artifacts: {work}')

    def run(command, check=True):
        result = subprocess.run([str(p) for p in command], env=env, text=True,
                                capture_output=True, timeout=30)
        if check and result.returncode:
            raise AssertionError(f'{command} failed ({result.returncode}): {result.stderr}')
        return result

    def ctl(*values):
        return json.loads(run([args.ctl.resolve(), *values]).stdout)

    def request(**data):
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(5)
            client.connect(str(active['runtime'] / 'aqueous/outputd.sock'))
            client.sendall(json.dumps(data).encode() + b'\n')
            with client.makefile('r') as response:
                value = json.loads(response.readline())
        assert value.get('ok'), value
        return value

    def native(op, *, expect_ok=True, **params):
        path = next((active['runtime'] / 'aqueous').glob('*/ipc.sock'))
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(5)
            client.connect(str(path))
            with client.makefile('r') as response:
                def send(serial, name, values, session=None, ok=True):
                    message = dict(ipc=1, id=str(serial), op=name, params=values)
                    if session is not None:
                        message['session'] = session
                    client.sendall(json.dumps(message).encode() + b'\n')
                    reply = json.loads(response.readline())
                    if ok:
                        assert reply.get('ok'), reply
                        return reply['result']
                    assert not reply.get('ok'), reply
                    return reply['error']['code']
                hello = send(1, 'hello', {})
                assert hello['capabilities']['virtual_outputs_v1'] is True, hello
                return send(2, op, params, hello['session'], expect_ok)

    def virtual_outputs():
        return [o for o in request(op='list')['outputs'] if o['name'].startswith(('VIRTUAL-', 'HEADLESS-'))]

    def output_named(name):
        return next((o for o in request(op='list')['outputs'] if o['name'] == name), None)

    def start(label, runtime, headless_outputs=None, backends='headless', wayland_display=None):
        runtime.mkdir(mode=0o700, exist_ok=True)
        env['XDG_RUNTIME_DIR'] = str(runtime)
        env['WLR_BACKENDS'] = backends
        if headless_outputs is None:
            env.pop('WLR_HEADLESS_OUTPUTS', None)
        else:
            env['WLR_HEADLESS_OUTPUTS'] = str(headless_outputs)
        if wayland_display is None:
            env.pop('WAYLAND_DISPLAY', None)
        else:
            env['WAYLAND_DISPLAY'] = wayland_display
        active.update(process=None, runtime=runtime, label=label)
        proc = launch(label, [args.compositor.resolve(), '-no-xwayland',
                              '-log-level', 'info', '-c', 'true'])
        active['process'] = proc
        env['WAYLAND_DISPLAY'] = wait(
            lambda: next((p.name for p in runtime.glob('wayland-*')
                          if p.is_socket() and not p.is_symlink()), None),
            'no Wayland socket')
        wait(lambda: (runtime / 'aqueous/outputd.sock').exists(), 'no output service')
        return proc

    def stop(proc, label):
        assert proc.poll() is None, (work / f'{label}.log').read_text()[-4000:]
        proc.terminate()
        assert proc.wait(timeout=5) == 0, (work / f'{label}.log').read_text()[-4000:]

    try:
        # Zero-output startup: the empty headless subbackend must serve runtime
        # virtual outputs without treating their first commit as fatal.
        compositor = start('zero-output', work / 'runtime', headless_outputs=0)
        assert request(op='list')['outputs'] == []
        assert ctl('outputs', '--json') == []
        observation = native('display.snapshot')
        assert observation['virtual_outputs_v1'] is True and observation['outputs'] == [], observation
        assert native('display.virtual_output.create', name='bad*name', expect_ok=False) == 'invalid_name'
        assert native('display.virtual_output.remove', name='MISSING', expect_ok=False) == 'output_not_found'
        assert native('display.virtual_output.create', name='IPC-VIRTUAL') == {'name': 'IPC-VIRTUAL'}
        assert native('display.virtual_output.create', name='IPC-VIRTUAL', expect_ok=False) == 'output_already_exists'
        wait(lambda: output_named('IPC-VIRTUAL') is not None, 'IPC virtual output missing')
        observation = native('display.snapshot')
        ipc_output = next(o for o in observation['outputs'] if o['connector'] == 'IPC-VIRTUAL')
        assert ipc_output['virtual'] is True, ipc_output
        assert native('display.virtual_output.remove', name='IPC-VIRTUAL') == {'name': 'IPC-VIRTUAL'}
        wait(lambda: output_named('IPC-VIRTUAL') is None, 'IPC virtual output not removed')

        created = run([args.ctl.resolve(), 'virtual-output', 'create', '--name', 'VIRTUAL-1'])
        assert created.stdout.strip() == 'VIRTUAL-1', created.stdout
        first = wait(lambda: output_named('VIRTUAL-1'), 'named virtual output missing')
        assert first['enabled'] and first['current_mode'] == {
            'width': 1920, 'height': 1080, 'refresh': 60.0}, first
        wait(lambda: any(o['name'] == 'VIRTUAL-1' for o in ctl('outputs', '--json')),
             'virtual output not announced on Wayland')

        response = json.loads(run([args.ctl.resolve(), 'virtual-output', 'create', '--json']).stdout)
        assert response['ok'] and re.fullmatch(r'HEADLESS-\d+', response['name']), response
        default_name = response['name']
        assert response['output']['name'] == default_name and response['output']['current_mode'] == {
            'width': 1920, 'height': 1080, 'refresh': 60.0}, response
        wait(lambda: len(virtual_outputs()) == 2, 'default virtual output missing')
        wait(lambda: len(ctl('outputs', '--json')) == 2, 'both outputs not announced')

        duplicate = run([args.ctl.resolve(), 'virtual-output', 'create',
                         '--name', 'VIRTUAL-1', '--json'], check=False)
        assert duplicate.returncode == 1 and 'output already exists' in duplicate.stderr, duplicate
        invalid = run([args.ctl.resolve(), 'virtual-output', 'create',
                       '--name', 'bad*name'], check=False)
        assert invalid.returncode == 1 and 'invalid name' in invalid.stderr, invalid
        bad_args = run([args.ctl.resolve(), 'virtual-output', 'create', '--name', ''], check=False)
        assert bad_args.returncode == 2, bad_args
        missing = run([args.ctl.resolve(), 'virtual-output', 'remove', 'MISSING'], check=False)
        assert missing.returncode == 1 and 'output not found' in missing.stderr, missing

        request(op='set', changes=[
            {'name': 'VIRTUAL-1', 'mode': '800x600@30', 'position': [0, 0]},
            {'name': default_name, 'position': [800, 0]},
        ])
        wait(lambda: output_named('VIRTUAL-1')['current_mode'] == {
            'width': 800, 'height': 600, 'refresh': 30.0}, 'virtual output configuration')
        wait(lambda: next((o for o in ctl('outputs', '--json')
                           if o['name'] == default_name), {}).get('position', {}).get('x') == 800,
             'virtual output configuration did not commit')

        pointer = run([work / 'virtual-pointer-suggest', 'VIRTUAL-1', '1', '1', '1', '1'])
        assert pointer.returncode == 0, pointer.stderr

        def mapped_cursor():
            state = request(op='cursor_state')
            return state if state['x'] < 1000 else None

        cursor = wait(mapped_cursor, 'virtual pointer was not mapped to VIRTUAL-1')
        assert cursor['x'] <= 800 and cursor['y'] <= 600, cursor
        cursor_info = ctl('cursor', '--json')
        assert cursor_info['output'] == 'VIRTUAL-1', cursor_info

        removed = run([args.ctl.resolve(), 'virtual-output', 'remove', 'VIRTUAL-1'])
        assert removed.stdout.strip() == 'VIRTUAL-1', removed.stdout
        wait(lambda: output_named('VIRTUAL-1') is None, 'named virtual output not removed')
        removed_default = json.loads(run([args.ctl.resolve(), 'virtual-output', 'remove',
                                          default_name, '--json']).stdout)
        assert removed_default == {'ok': True, 'name': default_name}, removed_default
        wait(lambda: request(op='list')['outputs'] == [], 'outputs not empty')
        wait(lambda: ctl('outputs', '--json') == [], 'Wayland outputs not empty')

        # Creating after returning to zero outputs must keep working.
        recreated = json.loads(run([args.ctl.resolve(), 'virtual-output', 'create', '--json']).stdout)
        assert recreated['ok'] and recreated['name'] != default_name, recreated
        wait(lambda: output_named(recreated['name']) is not None, 'recreated output missing')
        stop(compositor, 'zero-output')

        # Existing WLR_BACKENDS=headless outputs remain intact; the shared
        # headless backend is reused instead of attaching a second one.
        compositor = start('reuse-headless', work / 'runtime', headless_outputs=1)
        initial = [o['name'] for o in request(op='list')['outputs']]
        assert len(initial) == 1, initial
        assert native('display.virtual_output.remove', name=initial[0], expect_ok=False) == 'not_virtual_output'
        assert output_named(initial[0]) is not None, 'startup headless output was removed'
        added = request(op='create_virtual')
        assert added['name'] not in initial, added
        wait(lambda: sorted(o['name'] for o in request(op='list')['outputs']) ==
             sorted(initial + [added['name']]), 'virtual output not added beside real headless output')
        assert request(op='remove_virtual', name=added['name'])['ok']
        wait(lambda: [o['name'] for o in request(op='list')['outputs']] == initial,
             'existing output changed after virtual removal')

        # Reload and hotplug reconcile only changed declarations, so a stream
        # session's runtime disable survives unchanged config and virtual
        # output lifecycle events.
        primary = initial[0]
        outputs_path = work / 'outputs.toml'
        outputs_path.write_text('[display]\napply_on_reload = true\n[[output]]\nname = "' +
                                primary + '"\nenabled = true\nscale = 1.0\n')
        assert request(op='reload')['ok']
        wait(lambda: output_named(primary)['enabled'] is True, 'configured output not enabled')
        request(op='set', changes=[{'name': primary, 'enabled': False}])
        wait(lambda: output_named(primary)['enabled'] is False, 'runtime disable failed')
        assert request(op='create_virtual', name='POLICY-VIRTUAL')['ok']
        wait(lambda: output_named('POLICY-VIRTUAL') is not None, 'policy virtual output missing')
        assert output_named(primary)['enabled'] is False, 'hotplug create re-enabled output'
        assert request(op='remove_virtual', name='POLICY-VIRTUAL')['ok']
        wait(lambda: output_named('POLICY-VIRTUAL') is None, 'policy virtual output not removed')
        assert output_named(primary)['enabled'] is False, 'hotplug destroy re-enabled output'
        outputs_path.write_text('[display]\napply_on_reload = true\n[[output]]\nname = "' +
                                primary + '"\nenabled = true\nscale = 1.25\n')
        assert request(op='reload')['ok']
        wait(lambda: abs(output_named(primary)['scale'] - 1.25) < 0.01, 'changed scale not applied')
        assert output_named(primary)['enabled'] is False, 'reload re-enabled unchanged declaration'
        outputs_path.write_text('[display]\napply_on_reload = true\n[[output]]\nname = "' +
                                primary + '"\nenabled = false\nscale = 1.25\n')
        assert request(op='reload')['ok']
        wait(lambda: output_named(primary)['enabled'] is False, 'explicit disable failed')
        outputs_path.write_text('[display]\napply_on_reload = true\n[[output]]\nname = "' +
                                primary + '"\nenabled = true\nscale = 1.25\n')
        assert request(op='reload')['ok']
        wait(lambda: output_named(primary)['enabled'] is True, 'explicit enable failed')
        outputs_path.write_text('')
        stop(compositor, 'reuse-headless')

        # A Wayland-only backend has no headless subbackend; startup must attach
        # an empty one so virtual outputs also work in nested sessions.
        parent_runtime = work / 'parent-runtime'
        parent = start('parent', parent_runtime, headless_outputs=1)
        wait(lambda: len(request(op='list')['outputs']) == 1, 'parent output missing')
        parent_socket = next(p for p in parent_runtime.glob('wayland-*')
                             if p.is_socket() and not p.is_symlink())
        child_runtime = work / 'child-runtime'
        child_runtime.mkdir(mode=0o700)
        (child_runtime / 'parent-wl').symlink_to(parent_socket)
        child = start('nested', child_runtime, backends='wayland', wayland_display='parent-wl')
        nested_name = wait(lambda: next((o['name'] for o in request(op='list')['outputs']
                                         if not o['name'].startswith('HEADLESS-')), None),
                           'nested Wayland output missing')
        non_virtual = run([args.ctl.resolve(), 'virtual-output', 'remove', nested_name], check=False)
        assert non_virtual.returncode == 1 and 'not a virtual output' in non_virtual.stderr, non_virtual
        child_virtual = request(op='create_virtual')
        assert child_virtual['name'].startswith('HEADLESS-'), child_virtual
        wait(lambda: len(ctl('outputs', '--json')) == 2, 'nested virtual output missing')
        assert request(op='remove_virtual', name=child_virtual['name'])['ok']
        wait(lambda: len(ctl('outputs', '--json')) == 1, 'nested virtual output removal')
        stop(child, 'nested')
        stop(parent, 'parent')
        print('PASS: explicit virtual outputs, zero-output startup, config, removal and pointer mapping', flush=True)
    finally:
        for child in children:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
        for log in logs:
            log.close()


if __name__ == '__main__':
    main()
