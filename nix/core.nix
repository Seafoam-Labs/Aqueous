{
  lib,
  stdenv,
  binutils,
  dbus,
  fetchurl,
  fontconfig,
  freetype,
  shaderc,
  vulkan-headers,
  gzip,
  glib,
  gnutar,
  inih,
  jq,
  libdrm,
  libevdev,
  libinput,
  libliftoff,
  libpng,
  libxcb,
  libxkbcommon,
  linkFarm,
  makeWrapper,
  mesa,
  meson,
  ninja,
  pipewire,
  pixman,
  pkg-config,
  python3,
  ripgrep,
  runCommand,
  scdoc,
  systemd,
  vulkan-loader,
  wayland,
  wayland-protocols,
  wayland-scanner,
  wlroots_0_20,
  xwayland,
  zig_0_17,
  aqueousSource ? lib.cleanSourceWith {
    src = ../.;
    filter = path: _type:
      let
        root = toString ../.;
        pathString = toString path;
        relative = lib.removePrefix "${root}/" pathString;
        topLevel = lib.head (lib.splitString "/" relative);
        name = baseNameOf (toString path);
      in
      pathString == root
      || (
        builtins.elem topLevel [
          "docs"
          "aqueous-portal-picker"
          "README.md"
          "aqueous.desktop"
          "compositor"
          "nix"
          "outputs.toml"
          "packaging"
          "settingsApplication"
          "wm.toml"
        ]
        && !(builtins.elem name [
          ".deps"
          ".venv"
          ".zig-cache"
          "__pycache__"
          "result"
          "zig-cache"
          "zig-out"
          "zig-pkg"
        ])
      );
  },
  version ? "1.8.1",
}:

assert lib.assertMsg (lib.versionAtLeast wayland.version "1.26")
  "Aqueous requires Wayland 1.26 or newer for wl_pointer.warp";
assert lib.assertMsg (lib.versionAtLeast wayland-protocols.version "1.50")
  "Aqueous requires wayland-protocols 1.50 or newer";

let
  src = aqueousSource;
  zigDeps = import ./zig-deps.nix {
    inherit
      fetchurl
      gzip
      gnutar
      linkFarm
      runCommand
      ;
  };

  wlrootsSrc = fetchurl {
    url = "https://gitlab.freedesktop.org/wlroots/wlroots/-/releases/0.20.3/downloads/wlroots-0.20.3.tar.gz";
    hash = "sha256-RhERsWQjksJ00JtmEUftU+ceVXwJb/Y8n/HuGDG5+2I=";
  };

  wlrootsBasePatches = wlroots_0_20.patches or [ ];
  wlrootsBasePatchFlags = wlroots_0_20.patchFlags or [ "-p1" ];
  wlrootsPatchFlags =
    wlrootsBasePatchFlags ++ [
      "--batch"
      "--forward"
      "--fuzz=0"
    ];

  wlrootsPatches = [
    "${src}/compositor/patches/wlroots/0001-aqueous-vulkan-render-hook.patch"
    "${src}/compositor/patches/wlroots/0003-color-management-v1-srgb-compat.patch"
    "${src}/compositor/patches/wlroots/0004-scene-sdr-white-level.patch"
    "${src}/compositor/patches/wlroots/0005-drm-expose-edid-hdr-static-metadata.patch"
    "${src}/compositor/patches/wlroots/0006-color-management-v1-windows-hdr.patch"
    "${src}/compositor/patches/wlroots/0007-scene-precise-position.patch"
    "${src}/compositor/patches/wlroots/0008-xwayland-native-scaling.patch"
    "${src}/compositor/patches/wlroots/0009-surface-preferred-scale-override.patch"
    "${src}/compositor/patches/wlroots/0010-output-layer-sync-and-test.patch"
    "${src}/compositor/patches/wlroots/0011-scene-output-layer-promotion.patch"
    "${src}/compositor/patches/wlroots/0013-fifo-v1.patch"
    "${src}/compositor/patches/wlroots/0014-screencopy-10bit-sdr-shm.patch"
    "${src}/compositor/patches/wlroots/0015-ext-capture-formats-and-color.patch"
    "${src}/compositor/patches/wlroots/0016-toplevel-icon-lifetime.patch"
    "${src}/compositor/patches/wlroots/0017-xdg-toplevel-drag-v1.patch"
    "${src}/compositor/patches/wlroots/0019-overlay-backend-recovery.patch"
    # 0020a before 0020b: submit-dependencies depends on sync-failure-handling's
    # stage-wait restructuring; the a/b suffixes preserve that under any order.
    "${src}/compositor/patches/wlroots/0020a-vulkan-sync-failure-handling.patch"
    "${src}/compositor/patches/wlroots/0020b-vulkan-submit-dependencies.patch"
    "${src}/compositor/patches/wlroots/0021-drm-lease-lifetime.patch"
    "${src}/compositor/patches/wlroots/0022-pointer-enter-serial-validation.patch"
    "${src}/compositor/patches/wlroots/0023-commit-timing-v1.patch"
    "${src}/compositor/patches/wlroots/0024-protocol-versions.patch"
    "${src}/compositor/patches/wlroots/0025-drm-color-pipeline.patch"
    "${src}/compositor/patches/wlroots/0026-scene-color-pipeline.patch"
    "${src}/compositor/patches/wlroots/0027-xwayland-size-hints.patch"
    "${src}/compositor/patches/wlroots/0028-output-color-guard.patch"
    "${src}/compositor/patches/wlroots/0029-screencopy-sdr-gamma-lookup.patch"
    "${src}/compositor/patches/wlroots/0030-vulkan-presentation-copy.patch"
    "${src}/compositor/patches/wlroots/0031-vulkan-device-selection.patch"
    "${src}/compositor/patches/wlroots/0032-scene-empty-buffer-damage.patch"
    "${src}/compositor/patches/wlroots/0033-scene-effect-single-pixel.patch"
    "${src}/compositor/patches/wlroots/0034-dmabuf-import-diagnostics.patch"
    "${src}/compositor/patches/wlroots/0035-drm-prepare-resource-ownership.patch"
    "${src}/compositor/patches/wlroots/0036-syncobj-waiter-allocation-cleanup.patch"
    "${src}/compositor/patches/wlroots/0037-syncobj-merger-error-handling.patch"
    "${src}/compositor/patches/wlroots/0038-vulkan-device-loss-recovery.patch"
    "${src}/compositor/patches/wlroots/0039-output-copy-fallback-policy.patch"
    "${src}/compositor/patches/wlroots/0040-hidden-fifo-pacing.patch"
    "${src}/compositor/patches/wlroots/0041-vulkan-semaphore-import-lifecycle.patch"
    "${src}/compositor/patches/wlroots/0042-vulkan-pass-requirements.patch"
    "${src}/compositor/patches/wlroots/0043-scene-buffer-windows-scrgb.patch"
    "${src}/compositor/patches/wlroots/0044-color-management-extended-target-volume.patch"
    "${src}/compositor/patches/wlroots/0045-scene-presentation.patch"
    "${src}/compositor/patches/wlroots/0046-color-pipeline-stable-blobs.patch"
    "${src}/compositor/patches/wlroots/0047-xwayland-incoming-selection-focus.patch"
    "${src}/compositor/patches/wlroots/0048-xwayland-outgoing-selection-focus.patch"
    "${src}/compositor/patches/wlroots/0049-cursor-linear-gpu-copy.patch"
    "${src}/compositor/patches/wlroots/0050-drm-color-pipeline-enable.patch"
    "${src}/compositor/patches/wlroots/0051-drm-amd-matrix-clamp.patch"
    "${src}/compositor/patches/wlroots/0052-scene-frame-pacing-fallback.patch"
    "${src}/compositor/patches/wlroots/0054-fifo-barrier-output-fallback.patch"
    "${src}/compositor/patches/wlroots/0056-flip-fence-color-trace.patch"
    "${src}/compositor/patches/wlroots/0057-cursor-sprite-scale.patch"
    "${src}/compositor/patches/wlroots/0058-cursor-plane-only-commit.patch"
    "${src}/compositor/patches/wlroots/0059-liftoff-modeset-alloc-timeout.patch"
    "${src}/compositor/patches/wlroots/0060-presentation-feedback.patch"
    "${src}/compositor/patches/wlroots/0061-presentation-time-v3.patch"
    "${src}/compositor/patches/wlroots/0062-scene-color-filter.patch"
    "${src}/compositor/patches/wlroots/0069-commit-timing-next-refresh.patch"
    "${src}/compositor/patches/wlroots/0070-vrr-repaint-driver.patch"
    "${src}/compositor/patches/wlroots/0073-libinput-switch-default-case.patch"
    "${src}/compositor/patches/wlroots/0074-dmabuf-v6-feedback.patch"
    "${src}/compositor/patches/wlroots/0075-liftoff-register-planes-in-id-order.patch"
    "${src}/compositor/patches/wlroots/0076-pointer-warp.patch"
    "${src}/compositor/patches/wlroots/0077-dmabuf-reject-unsupported-modifiers.patch"
    "${src}/compositor/patches/wlroots/0078-cursor-color-invert.patch"
    "${src}/compositor/patches/wlroots/0079-vulkan-recovery-teardown.patch"
    "${src}/compositor/patches/wlroots/0080-allocator-renderer-device.patch"
  ];

  aqueousWlroots = wlroots_0_20.overrideAttrs (old: {
    pname = "aqueous-wlroots";
    version = "0.20.3";
    patchFlags = wlrootsPatchFlags;
    buildInputs = (old.buildInputs or [ ]) ++ [ libliftoff ];
    src = wlrootsSrc;

    patches = wlrootsBasePatches ++ wlrootsPatches;

    # These match compositor/scripts/build-wlroots-render-hook.sh. Appending
    # makes these values win if the Nixpkgs derivation supplies broader defaults.
    mesonFlags = (old.mesonFlags or [ ]) ++ [
      "-Dexamples=false"
      "-Dxwayland=enabled"
      "-Drenderers=vulkan"
      "-Dbackends=drm,libinput,x11"
      "-Dallocators=gbm"
      "-Dlibliftoff=enabled"
      "-Dsession=enabled"
      "-Dcolor-management=enabled"
    ];

    # The pinned fetchurl source has no GitLab fetcher metadata for wlroots's
    # original meta.homepage inheritance.
    meta = {
      description = "Aqueous's private patched wlroots build";
      homepage = "https://gitlab.freedesktop.org/wlroots/wlroots";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
    };
  });

  # Source-level wlroots protocol fixtures include private headers directly,
  # so they need the patched source tree in addition to the installed library.
  aqueousWlrootsSource = stdenv.mkDerivation {
    pname = "aqueous-wlroots-source";
    version = "0.20.3";
    src = wlrootsSrc;
    patches = wlrootsBasePatches ++ wlrootsPatches;
    patchFlags = wlrootsPatchFlags;
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      runHook preInstall
      mkdir -p "$out"
      cp -a . "$out"/
      runHook postInstall
    '';
  };

  wlrootsLibrary = "${lib.getLib aqueousWlroots}/lib/libwlroots-0.20.so";
in
stdenv.mkDerivation (finalAttrs: {
  pname = "aqueous-core";
  inherit version src;

  strictDeps = true;

  nativeBuildInputs = [
    binutils
    jq
    gzip
    makeWrapper
    meson
    ninja
    python3
    shaderc
    pkg-config
    scdoc
    wayland-scanner
    xwayland
    zig_0_17
  ];

  buildInputs = [
    aqueousWlroots
    freetype
    vulkan-headers
    inih
    libdrm
    libevdev
    libinput
    libpng
    libxcb
    libxkbcommon
    mesa
    pixman
    pipewire
    systemd
    vulkan-loader
    wayland
    wayland-protocols
    wayland-scanner
  ];

  nativeCheckInputs = [
    jq
    python3
    ripgrep
  ];

  # This monorepo has two Zig build roots, so use explicit phases instead of
  # the single-project phases installed by Zig's setup hook.
  dontUseZigConfigure = true;
  dontUseZigBuild = true;
  dontUseZigCheck = true;
  dontUseZigInstall = true;

  postPatch = ''
    patchShebangs settingsApplication/packaging settingsApplication/tests
    substituteInPlace compositor/build.zig \
      --replace-fail '"/bin/sh", "-c"' '"${stdenv.shell}", "-c"'
  '';

  buildPhase = ''
    runHook preBuild

    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
    export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"

    pushd compositor
    zig build \
      --system "${zigDeps}" \
      -Dcpu=baseline \
      -Doptimize=safe \
      -Dxwayland \
      -Dllvm \
      -Dman-pages=true \
      -Dversion-string="${finalAttrs.version}" \
      -Dwlroots-render-hook-library="${wlrootsLibrary}" \
      --prefix "$TMPDIR/aqueous-dist" \
      install
    popd

    pushd settingsApplication
    export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-config-cache"
    zig build --system "${zigDeps}" -Dcpu=baseline -Doptimize=safe \
      --prefix "$TMPDIR/aqueous-config-dist"
    popd

    runHook postBuild
  '';

  doCheck = true;
  checkPhase = ''
    runHook preCheck
    ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-config-cache" \
      zig build --build-file settingsApplication/build.zig --system "${zigDeps}" test test-driver -Dmodel-only=true --prefix "$TMPDIR/aqueous-config-tests"
    AQUEOUS_CONFIG_BINARY="$TMPDIR/aqueous-config-dist/bin/aqueous-config" \
    AQUEOUSCTL_BINARY="$TMPDIR/aqueous-dist/bin/aqueousctl" \
      bash settingsApplication/tests/test-packaging.sh

    AQUEOUS_WLROOTS_PREFIX="${lib.getDev aqueousWlroots}" \
      LD_LIBRARY_PATH="${lib.getLib aqueousWlroots}/lib" \
      bash compositor/scripts/test-ext-capture-formats.sh

    LD_LIBRARY_PATH="${lib.getLib aqueousWlroots}/lib" \
      python3 compositor/scripts/test-protocol-version-handlers.py \
      "${aqueousWlrootsSource}" \
      "${lib.getDev aqueousWlroots}"

    required=(
      bin/aqueous
      bin/aqueousctl
      bin/aqueous-activity-launch
      lib/aqueous/libwlroots-0.20.so
      share/man/man1/aqueous.1
      share/man/man1/aqueousctl.1
      share/aqueous-protocols/stable/aqueous-window-info-v1.xml
      share/aqueous-protocols/stable/aqueous-window-management-v1.xml
      share/aqueous-protocols/stable/aqueous-input-management-v1.xml
      share/aqueous-protocols/stable/aqueous-xkb-bindings-v1.xml
      share/aqueous-protocols/stable/aqueous-xkb-config-v1.xml
      share/aqueous-protocols/stable/aqueous-libinput-config-v1.xml
      share/aqueous-protocols/stable/aqueous-layer-shell-v1.xml
      share/aqueous-protocols/experimental/aqueous-capture-color-v1.xml
    )
    for path in "''${required[@]}"; do
      test -e "$TMPDIR/aqueous-dist/$path"
    done
    cmp "$TMPDIR/aqueous-dist/lib/aqueous/libwlroots-0.20.so" \
      "${wlrootsLibrary}"
    readelf -d "$TMPDIR/aqueous-dist/bin/aqueous" | \
      grep -F '$ORIGIN/../lib/aqueous' >/dev/null
    if readelf -d "$TMPDIR/aqueous-dist/bin/aqueous" | grep -qi scenefx; then
      echo "Aqueous unexpectedly links SceneFX" >&2
      exit 1
    fi

    bash settingsApplication/tests/test-backend.sh "$TMPDIR/aqueous-config-tests/bin/aqueous-backend-test"
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall

    AQUEOUS_COMPOSITOR_DIST="$TMPDIR/aqueous-dist" \
    AQUEOUS_CONFIG_BINARY="$TMPDIR/aqueous-config-dist/bin/aqueous-config" \
      DESTDIR="$TMPDIR/core-stage" PREFIX="$out" SYSCONFDIR="$out/etc" \
      bash packaging/stage-component.sh core
    mkdir -p "$out"
    cp -a "$TMPDIR/core-stage/$out/." "$out/"
    patchShebangs "$out/bin"
    wrapProgram "$out/bin/aqueous" \
      --prefix PATH : "${lib.makeBinPath [ xwayland pipewire ]}"
    wrapProgram "$out/bin/aqueous-config" \
      --prefix PATH : "$out/bin:${lib.makeBinPath [ fontconfig glib systemd dbus ]}"

    runHook postInstall
  '';

  passthru = {
    inherit aqueousWlroots aqueousWlrootsSource zigDeps;
    inherit src;
  };

  meta = {
    description = "Single-process Wayland compositor with native tiling and Vulkan effects";
    homepage = "https://github.com/Seafoam-Labs/Aqueous";
    changelog = "https://github.com/Seafoam-Labs/Aqueous/releases/tag/v${finalAttrs.version}";
    license = [ lib.licenses.gpl3Only lib.licenses.mit ];
    mainProgram = "aqueous";
    maintainers = [
      {
        name = "Zoey Bauer";
        email = "zoey.erin.bauer@gmail.com";
      }
    ];
    platforms = lib.platforms.linux;
  };
})
