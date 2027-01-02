#!/usr/bin/env python3
"""Verify the production allocator picks the renderer's DRM device on multi-GPU backends.

Uses the patched wlroots source and mocked DRM calls. No GPU required.
Usage: test-allocator-device.py PATCHED_SOURCE
"""
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def function(source, name):
    match = re.search(r'^[a-zA-Z][^\n;{}=]+\b' + name + r'\(', source, re.M)
    if not match:
        raise RuntimeError(f'missing production function: {name}')
    start = source.index('{', match.start())
    depth, end = 1, start + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[match.start():end] + '\n'


def main():
    source = Path(sys.argv[1])
    allocator_source = (source / 'render/allocator/allocator.c').read_text()
    production = function(allocator_source, 'wlr_allocator_autocreate')
    fixture = Path(__file__).resolve().parent / 'fixtures/allocator-device.c'
    with tempfile.TemporaryDirectory(prefix='aqueous-allocator-device-') as tmp:
        work = Path(tmp)
        (work / 'allocator-autocreate.h').write_text(production)
        binary = work / 'allocator-device'
        subprocess.run(
            ['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-I' + str(work),
             str(fixture), '-o', str(binary)],
            check=True,
        )
        result = subprocess.run([str(binary)], capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError(result.stdout + result.stderr)
        print(result.stdout.strip())
    print('PASS: allocator follows the renderer DRM device on multi-GPU backends')


if __name__ == '__main__':
    main()
