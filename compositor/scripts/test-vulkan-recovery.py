#!/usr/bin/env python3
"""Run bounded Vulkan recovery teardown tests against production wlroots functions.

Uses mocked Vulkan wait calls and real wlroots structures. No GPU required.
Usage: test-vulkan-recovery.py PATCHED_SOURCE INSTALLED_PREFIX
"""
import os
from pathlib import Path
import runpy
import shlex
import subprocess
import sys
import tempfile

function = runpy.run_path(str(Path(__file__).with_name('test-vulkan-sync.py')))['function']


def main():
    source, prefix = map(Path, sys.argv[1:])
    text = (source / "render/vulkan/renderer.c").read_text()
    production = (
        function(text, "wlr_vk_renderer_wait_idle_bounded") +
        function(text, "wlr_vk_renderer_abandon")
    )
    env = dict(os.environ, PKG_CONFIG_PATH=str(prefix / "lib/pkgconfig"))
    flags = shlex.split(subprocess.check_output(
        ["pkg-config", "--cflags", "--libs", "wlroots-0.20", "vulkan", "libdrm",
         "wayland-server", "pixman-1"],
        env=env, text=True))
    with tempfile.TemporaryDirectory(prefix="aqueous-vulkan-recovery-") as tmp:
        tmp = Path(tmp)
        (tmp / "recovery-functions.h").write_text(production)
        for label, sanitizer in (("plain", False), ("asan", True)):
            binary = tmp / label
            subprocess.run([
                "cc", "-std=c11", "-DWLR_USE_UNSTABLE", "-DWLR_PRIVATE=",
                "-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter", "-g",
                *(["-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-no-pie"]
                  if sanitizer else []),
                "-I" + str(source / "include"), "-I" + str(tmp),
                str(Path(__file__).parent / "fixtures/vulkan-recovery.c"),
                *flags, "-o", str(binary),
            ], check=True)
            result = subprocess.run(
                [str(binary)], capture_output=True, text=True,
                env=dict(env, LD_LIBRARY_PATH=str(prefix / "lib")))
            if result.returncode:
                raise RuntimeError(result.stdout + result.stderr)
            print(result.stdout.strip())
    print("PASS: Vulkan recovery teardown production functions (plain + ASan/UBSan)")


if __name__ == '__main__':
    main()
