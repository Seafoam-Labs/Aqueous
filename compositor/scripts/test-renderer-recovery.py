#!/usr/bin/env python3
"""Exercise same-device renderer recovery in an isolated headless compositor.

Requires a Vulkan effects build with -Doutput-retry-testing=true. Runs without
a GPU via the software Vulkan ICD. Normal recovery must stay usable across
repeated recoveries, rejected recovery must roll outputs back to the previous
renderer and keep the resume session alive, and a failed rollback must end the
session cleanly instead of freeing referenced renderer state.
"""
import argparse
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


class Session:
    def __init__(self, compositor, extra_env=None):
        self._temp = tempfile.TemporaryDirectory(prefix='aqueous-renderer-recovery-')
        self.work = Path(self._temp.name)
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(('AQUEOUS_', 'WLR_')) and
               k not in ('DISPLAY', 'WAYLAND_DISPLAY', 'WAYLAND_SOCKET',
                         'DBUS_SESSION_BUS_ADDRESS', 'LD_PRELOAD')}
        for name in ('runtime', 'home', 'config', 'cache', 'state'):
            (self.work / name).mkdir(mode=0o700)
        env.update(HOME=str(self.work / 'home'), XDG_RUNTIME_DIR=str(self.work / 'runtime'),
                   XDG_CONFIG_HOME=str(self.work / 'config'), XDG_CACHE_HOME=str(self.work / 'cache'),
                   XDG_STATE_HOME=str(self.work / 'state'), WLR_BACKENDS='headless',
                   WLR_HEADLESS_OUTPUTS='1')
        for name in ('CONFIG', 'RULES', 'OUTPUTS', 'INPUT', 'LAYOUT'):
            path = self.work / f'{name.lower()}.toml'
            path.write_text('')
            env[f'AQUEOUS_{name}'] = str(path)
        if extra_env:
            env.update(extra_env)

        self.log_path = self.work / 'compositor.log'
        self._log = self.log_path.open('w')
        self.child = subprocess.Popen(
            [str(compositor.resolve()), '-no-xwayland'],
            env=env, stdout=self._log, stderr=self._log, start_new_session=True)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.child.poll() is None:
            os.killpg(self.child.pid, signal.SIGKILL)
            self.child.wait()
        self._log.close()
        self._temp.cleanup()

    def log_text(self):
        return self.log_path.read_text()

    def wait(self, predicate, description, timeout=30):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            assert self.child.poll() is None, f'compositor exited: {self.log_text()}'
            if predicate():
                return
            time.sleep(.05)
        raise AssertionError((description, self.log_text()))

    def wait_socket(self):
        self.wait(lambda: (self.work / 'runtime/aqueous/outputd.sock').exists(), 'outputd socket')

    def request(self, payload):
        path = self.work / 'runtime/aqueous/outputd.sock'
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(5)
            client.connect(str(path))
            client.sendall(json.dumps(payload).encode() + b'\n')
            with client.makefile('r') as response:
                value = json.loads(response.readline())
        assert value.get('ok'), value
        return value

    def output_exists(self, name):
        try:
            self.request({'op': 'test_output_retry', 'name': name})
            return True
        except (AssertionError, OSError):
            return False

    def wait_output(self, name):
        self.wait(lambda: self.output_exists(name), f'output {name}')

    def stop_cleanly(self):
        if self.child.poll() is None:
            os.killpg(self.child.pid, signal.SIGTERM)
        assert self.child.wait(timeout=10) == 0, self.log_text()


def test_normal_recovery(compositor):
    with Session(compositor) as session:
        session.wait_socket()
        for attempt, action in enumerate(('recover_renderer', 'recover_renderer_resume')):
            session.request({'op': 'test_output_retry', 'action': action})
            session.wait(lambda: session.log_text().count('renderer recovery complete') > attempt,
                         f'recovery {attempt + 1} did not complete')
            status = session.request({'op': 'test_output_retry', 'name': 'HEADLESS-1'})
            assert status.get('ok'), status
            assert session.child.poll() is None, session.log_text()
            text = session.log_text()
            assert 'panic:' not in text, text
            print(f'PASS: same-device renderer recovery {attempt + 1}')
        session.stop_cleanly()


def test_rejected_recovery_rolls_back_and_keeps_resume_alive(compositor):
    with Session(compositor, {'AQUEOUS_TEST_RECOVERY_PREFLIGHT_FAIL': 'HEADLESS-2'}) as session:
        session.wait_socket()
        session.request({'op': 'test_output_retry', 'action': 'create', 'name': 'HEADLESS-2'})
        session.wait_output('HEADLESS-2')
        session.request({'op': 'test_output_retry', 'action': 'recover_renderer_resume'})
        session.wait(lambda: 'keeping session alive' in session.log_text(),
                     'resume recovery did not keep session alive', timeout=60)
        text = session.log_text()
        assert 'renderer recovery complete' not in text, text
        assert 'injected recovery preflight failure' in text, text
        assert 'injected rollback failure' not in text, text
        assert 'failed to restore previous renderer' not in text, text
        assert 'failed to restore presentation' not in text, text
        assert 'renderer recovery rollback failed' not in text, text
        assert 'retry 4/5' in text, text
        assert 'panic:' not in text, text
        assert session.child.poll() is None, text
        for name in ('HEADLESS-1', 'HEADLESS-2'):
            status = session.request({'op': 'test_output_retry', 'name': name})
            assert status.get('ok'), status
            session.request({'op': 'test_output_retry', 'name': name, 'action': 'damage'})
        time.sleep(0.2)
        assert session.child.poll() is None, session.log_text()
        assert 'panic:' not in session.log_text(), session.log_text()
        print('PASS: rejected recovery rolled back outputs and kept resume session alive')
        session.stop_cleanly()


def test_rollback_failure_exits_cleanly(compositor):
    with Session(compositor, {
        'AQUEOUS_TEST_RECOVERY_PREFLIGHT_FAIL': 'HEADLESS-2',
        'AQUEOUS_TEST_RECOVERY_ROLLBACK_FAIL': 'HEADLESS-1',
    }) as session:
        session.wait_socket()
        session.request({'op': 'test_output_retry', 'action': 'create', 'name': 'HEADLESS-2'})
        session.wait_output('HEADLESS-2')
        session.request({'op': 'test_output_retry', 'action': 'recover_renderer_resume'})
        deadline = time.monotonic() + 20
        while session.child.poll() is None and time.monotonic() < deadline:
            time.sleep(.05)
        assert session.child.poll() is not None, session.log_text()
        text = session.log_text()
        assert session.child.returncode > 0, (session.child.returncode, text)
        assert 'injected recovery preflight failure' in text, text
        assert 'injected rollback failure' in text, text
        assert 'renderer recovery rollback failed; retaining candidate renderer and ending session' in text, text
        assert 'panic:' not in text, text
        print('PASS: rollback failure ended session cleanly without freeing referenced renderer')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compositor', type=Path, default=ROOT / 'zig-out/bin/aqueous')
    args = parser.parse_args()

    test_normal_recovery(args.compositor)
    test_rejected_recovery_rolls_back_and_keeps_resume_alive(args.compositor)
    test_rollback_failure_exits_cleanly(args.compositor)


if __name__ == '__main__':
    main()
