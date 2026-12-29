# Nix packaging

This directory contains the source package and NixOS integration for Aqueous.
The package includes the compositor, `aqueousctl`, the standalone
`aqueous-config` canonical configuration helper, the session launchers, configuration defaults, and Aqueous's
private patched wlroots library. The portal component includes the standalone
GTK `aqueous-portal-picker`. Shell selection is configured declaratively.

## Build the package

From a Nixpkgs checkout:

```sh
nix-build -E 'with import <nixpkgs> {}; callPackage ./nix/default.nix {}'
```

With flakes, build it from a configuration repository by importing the overlay:

```nix
{
  nixpkgs.overlays = [ (import /path/to/Aqueous/nix/overlay.nix) ];
}
```

The package requires a Nixpkgs revision containing Zig 0.17, Wayland 1.26 or
newer, and `wayland-protocols` 1.50 or newer.

## Enable the NixOS session

Import the module and overlay, then enable Aqueous:

```nix
{
  imports = [ /path/to/Aqueous/nix/module.nix ];
  nixpkgs.overlays = [ (import /path/to/Aqueous/nix/overlay.nix) ];

  programs.aqueous = {
    enable = true;
    package = pkgs.aqueous;
  };
}
```

The module registers the display-manager session, XWayland, UWSM, portals,
udev access, default XDG configuration, the Noctalia user service, and user
tmpfiles. `programs.aqueous.noctalia.enable = false` keeps the compositor
session without enabling the Noctalia user service or adding Noctalia to the
system package set.

## Upstreaming to Nixpkgs

Copy `default.nix` and `zig-deps.nix` to
`pkgs/by-name/aq/aqueous/`, replace the local `src` default with a tagged
`fetchFromGitHub`, and add the module plus a headless NixOS test. Keep the
patched wlroots derivation private to Aqueous: the compositor installs and uses
that exact shared library through its origin-relative runtime path.

The canonical helper builds without Quark or GUI dependencies and installs no
settings desktop entry. Use `aqueous-config snapshot --shell none` for neutral
operation with Pearl. The optional backend DMS typography bridge is installed
without enabling it. The recipe retains the compositor's offline `--system`
dependency tree. These recipe changes still need a Nix build on a compatible
Nixpkgs revision; the implementation environment does not provide Nix.
