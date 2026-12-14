#!/usr/bin/env python3
"""Regenerate 0057 (FMT switch amendment) and verify the full patch series
reproduces the working tree exactly."""
import pathlib
import shutil
import subprocess
import sys

REPO = pathlib.Path("/home/chris/Source/Repos/Aqueous")
PATCHES = REPO / "compositor/patches/wlroots"
WORK = REPO / ".qwen/tmp/wlroots-work"
BASE56 = pathlib.Path("/tmp/aq-base56")
BASE59 = pathlib.Path("/tmp/aq-base59")
TARBALL = REPO / "compositor/.deps/downloads/wlroots-0.20.2.tar.gz"

FMT_FILES = ["backend/drm/color_pipeline.c", "include/backend/drm/color_pipeline.h"]


def diff_file(base, work, rel, context=3):
    r = subprocess.run(["diff", f"-U{context}", "--label", f"a/{rel}", "--label", f"b/{rel}",
                        str(base / rel), str(work / rel)], capture_output=True, text=True)
    if r.returncode not in (0, 1):
        sys.exit(f"diff failed for {rel}: {r.stderr}")
    return r.stdout


def apply_patch(tree, patch_path, fuzz=0):
    r = subprocess.run(["patch", "--batch", "--forward", f"--fuzz={fuzz}", "-p1", "-s"],
                       cwd=tree, stdin=open(patch_path), capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"patch {patch_path} failed on {tree}:\n{r.stdout}\n{r.stderr}")


def extract(tree):
    subprocess.run(["tar", "-xzf", str(TARBALL), "--strip-components=1", "-C", str(tree)],
                   check=True)


def apply_series(tree, patches):
    for p in patches:
        apply_patch(tree, p)


# Script order: the two 0020 patches are sync-failure-handling then submit-dependencies.
def series_up_to(n):
    out = []
    for p in sorted(PATCHES.glob("0*.patch")):
        num = int(p.name[:4])
        if num > n or p.name.startswith("0020-vulkan-submit-dependencies"):
            continue
        out.append(p)
        if p.name.startswith("0020-vulkan-sync-failure-handling"):
            out.append(PATCHES / "0020-vulkan-submit-dependencies.patch")
    return out


# 1. Isolate the FMT delta (work vs full series) for the two files.
# Minimal context: nearby hunks must not merge across 0058/0059-added lines
# that are absent in the 0057-only tree the delta is applied to.
fmt_delta = "".join(diff_file(BASE59, WORK, rel, context=1) for rel in FMT_FILES)
delta_path = pathlib.Path("/tmp/aq-fmt.delta")
delta_path.write_text(fmt_delta)

# 2. treeA57 = 0001-0059 state + FMT delta. Recover the original
# 0057 state deterministically by reversing 0059/0058 from base59 (the repo
# 0057 may already be amended from a previous run).
treeA57 = pathlib.Path("/tmp/aq-treeA57")
shutil.rmtree(treeA57, ignore_errors=True)
shutil.copytree(BASE59, treeA57)
for name in ("0059-scene-post-blend-cursor.patch", "0058-color-pipeline-post-blend-encode.patch"):
    r = subprocess.run(["patch", "--batch", "-R", "--fuzz=0", "-p1", "-s"],
                       cwd=treeA57, stdin=open(PATCHES / name), capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"reverse {name} failed:\n{r.stdout}\n{r.stderr}")
apply_patch(treeA57, delta_path, fuzz=1)

# 3. New 0057 = diff(base56, treeA57); keep the original description, extend it.
orig57 = (PATCHES / "0057-drm-color-pipeline-nvidia-planner.patch").read_text()
desc57 = orig57[:orig57.index("--- a/")]
desc57 = desc57.split("\nThe FMT-inert assumption")[0]
if not desc57.endswith("\n"):
    desc57 += "\n"
desc57 += ("\nThe FMT-inert assumption for FP16 is now switchable:\n"
           "AQUEOUS_DRM_COLOR_PIPELINE_FP16_FMT=1 (drm_color_pipeline_set_fp16_fmt)\n"
           "treats the leading FMT matrix as effective, letting gain-folded matrices\n"
           "resolve on the FMT-only FP Lite pipeline. The default stays conservative:\n"
           "an inert FMT silently drops the placed stage, so the assumption must be\n"
           "pixel-verified before it can become a default.\n")
body57 = "".join(diff_file(BASE56, treeA57, rel) for rel in FMT_FILES)
(PATCHES / "0057-drm-color-pipeline-nvidia-planner.patch").write_text(desc57 + body57)

# 4. Verify: fresh tree + full series == working tree.
verify = pathlib.Path("/tmp/aq-verify")
shutil.rmtree(verify, ignore_errors=True)
verify.mkdir()
extract(verify)
apply_series(verify, series_up_to(59))
r = subprocess.run(["diff", "-r", "-x", "*.orig", "-x", "*.rej", str(verify), str(WORK)],
                   capture_output=True, text=True)
if r.returncode != 0:
    print(r.stdout[:4000])
    sys.exit("VERIFY FAILED: series does not reproduce the working tree")
print("OK: 0057 amended, full series reproduces the working tree")
