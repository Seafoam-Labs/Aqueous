#!/usr/bin/env python3
"""Unit-test the cursor-plane-only commit fast path (patch 0058) against mocked KMS.

Extracts the production DRM state machine from backend/drm/drm.c and compiles it
with a mocked atomic-commit boundary, asserting the OK/BUSY/UNSUPPORTED contract,
out-fence tracking, convergence and the legacy ioctl path. No DRM hardware or
session is required, so this runs in the normal build. Real-driver EBUSY/VRR
timing and plane readback are covered by test-cursor-plane-commit.sh.
"""
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile


def function(source, name):
    match = re.search(r'^[^\n;{}]*\b' + name + r'\([^;{]*\)\s*\{', source, re.M)
    assert match, name
    start = source.index('{', match.start())
    depth, end = 1, start + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[match.start():end] + '\n'


source, prefix = (Path(p).resolve() for p in sys.argv[1:])
env = dict(os.environ, PKG_CONFIG_PATH=str(prefix / 'lib/pkgconfig'), LD_LIBRARY_PATH=str(prefix / 'lib'))
flags = shlex.split(subprocess.check_output(
    ['pkg-config', '--cflags', '--libs', 'wlroots-0.20', 'wayland-server', 'libdrm'], env=env, text=True))
contents = (source / 'backend/drm/drm.c').read_text()
# Dependency order: callees before callers.
names = [
    'drm_connector_is_cursor_visible',
    'drm_connector_cursor_fence_cleanup',
    'drm_connector_cursor_plane_converge',
    'drm_connector_cursor_fence_handle',
    'drm_connector_cursor_plane_commit',
    'drm_connector_commit_cursor_plane',
]
with tempfile.TemporaryDirectory(prefix='aqueous-cursor-plane-commit-') as tmp:
    tmp = Path(tmp)
    (tmp / 'cursor-plane-commit-functions.h').write_text(
        '\n'.join(function(contents, name) for name in names))
    subprocess.run(['cc', '-std=c11', '-D_GNU_SOURCE', '-DWLR_USE_UNSTABLE', '-DWLR_PRIVATE=',
                    '-Wall', '-Wextra', '-Werror', '-Wno-unused-parameter',
                    '-I' + str(source / 'include'), '-I' + str(tmp),
                    str(Path(__file__).parent / 'fixtures/cursor-plane-commit.c'), *flags,
                    '-o', str(tmp / 'test')], check=True, env=env)
    subprocess.run([tmp / 'test'], check=True, env=env, timeout=20)