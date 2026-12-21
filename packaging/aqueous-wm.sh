#!/bin/sh
# Aqueous session launcher.
# Installed as /usr/bin/aqueous-wm and referenced by the Wayland
# session entry at /usr/share/wayland-sessions/aqueous.desktop.
#
# NOTE: deliberately *not* using `set -e` — a single non-fatal failure
# (e.g. mkdir on an already-correct XDG_RUNTIME_DIR under SDDM) must not
# abort the whole session.

export XDG_CURRENT_DESKTOP=Aqueous
session_runtime=${AQUEOUS_SESSION_RUNTIME:-/usr/lib/aqueous/session-runtime.sh}
if [ -x "$session_runtime" ]; then
    selected_desktop=$("$session_runtime" portal-identity selection) && export XDG_CURRENT_DESKTOP="$selected_desktop"
fi
export XDG_SESSION_TYPE=wayland
export XDG_SESSION_DESKTOP=Aqueous

# Toolkit backend hints. GTK/SDL accept comma fallback lists. Qt is left
# unset on purpose: Qt 6 auto-selects Wayland and Qt 5 uses xcb through the
# XWayland server Aqueous manages. A "wayland;xcb" fallback only parses on
# Qt >= 6.5 and aborts bundled-Qt5 apps such as SteamVR's vrmonitor (#167).
export GDK_BACKEND="wayland,x11"
export SDL_VIDEODRIVER="wayland,x11"
export CLUTTER_BACKEND=wayland
export MOZ_ENABLE_WAYLAND=1
# Fixes the grey-blob / non-reparenting Java/Swing/JetBrains bug under any
# non-reparenting WM, including Aqueous's native XWayland integration.
export _JAVA_AWT_WM_NONREPARENTING=1

# Do not inherit the display manager's X server. Aqueous creates XWayland and
# exports the correct DISPLAY to its session init command after startup.
unset DISPLAY

# Do not manufacture XCURSOR_THEME/XCURSOR_SIZE here. The compositor and
# XWayland inherit user-provided values, while leaving them unset lets
# libXcursor follow the user's normal default-theme lookup instead of pinning
# every new session to an Aqueous-owned Adwaita default.

export AQUEOUS_MOD="${AQUEOUS_MOD:-Super}"

export AQUEOUS_NESTED="${AQUEOUS_NESTED:-0}"

# Ensure XDG_RUNTIME_DIR exists (greetd/sddm normally provide this via
# pam_systemd). Tolerate failures: under SDDM the directory may already
# exist with strict ownership we cannot chmod.
if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
    export XDG_RUNTIME_DIR="/run/user/$(id -u)"
fi
[ -d "$XDG_RUNTIME_DIR" ] || mkdir -p "$XDG_RUNTIME_DIR" 2>/dev/null || true
chmod 0700 "$XDG_RUNTIME_DIR" 2>/dev/null || true

# Establish accessibility defaults before the compositor inherits the session
# environment. The helper is best-effort and leaves nested/test sessions inert
# unless AQUEOUS_A11Y_SESSION=1 explicitly requests accessibility.
a11y_env=${AQUEOUS_A11Y_ENV:-/usr/lib/aqueous/aqueous-a11y-env.sh}
if [ -r "$a11y_env" ]; then
    . "$a11y_env"
    aq_a11y_environment
fi

# Redirect stdout/stderr to a per-user log so failures launching from
# sddm/greetd (where there is no attached terminal) are diagnosable.
# Truncate (not append) — XDG_RUNTIME_DIR is tmpfs but auto-login +
# systemd lingering can otherwise grow this without bound.
LOG="$XDG_RUNTIME_DIR/aqueous-wm.log"
exec >"$LOG" 2>&1
echo "[aqueous-wm] $(date -Is) starting uid=$(id -u) greeter=${XDG_GREETER_DATA_DIR:-unknown}"

# NOTE: the Wayland environment (WAYLAND_DISPLAY etc.) is NOT exported into
# systemd --user / D-Bus here — at this point Aqueous has not started yet,
# so WAYLAND_DISPLAY is not valid. That export now happens from
# /usr/bin/aqueous-init once the compositor is up, via `uwsm finalize` (when
# launched under uwsm) or a dbus/systemctl fallback otherwise. This avoids
# pinning a stale/empty WAYLAND_DISPLAY into the user manager.

# Seed user config from the system default if missing. Never overwrite.
cfg="${XDG_CONFIG_HOME:-$HOME/.config}/aqueous/wm.toml"
if [ ! -f "$cfg" ] && [ -f /etc/xdg/aqueous/wm.toml ]; then
    # Non-fatal: a quirky $HOME/.config (e.g. odd ownership during a
    # greetd autologin handoff) must not abort the whole session. Aqueous
    # will fall back to /etc/xdg/aqueous/wm.toml at runtime.
    install -Dm644 /etc/xdg/aqueous/wm.toml "$cfg" 2>/dev/null || true
fi

# Seed the inert output template separately. All declarations are commented,
# so existing wm.toml display policy remains unchanged until the user opts in.
outputs_cfg="${XDG_CONFIG_HOME:-$HOME/.config}/aqueous/outputs.toml"
if [ ! -f "$outputs_cfg" ] && [ -f /etc/xdg/aqueous/outputs.toml ]; then
    install -Dm644 /etc/xdg/aqueous/outputs.toml "$outputs_cfg" 2>/dev/null || true
fi

# Seed the input template too. Without a user-owned input.toml, input
# settings (pointer acceleration, tap-to-click, natural scroll, and XKB
# policy) resolve to the read-only packaged default under /etc/xdg, where the
# configuration helper must refuse to write them. The seeded file is the
# default storage location for touchpad policy and gesture bindings: it
# activates the built-in touchpad defaults (natural scrolling, tap-to-click)
# and workspace/menu gestures, and leaves every other key commented until it
# is uncommented or a desktop settings tool writes it.
input_cfg="${XDG_CONFIG_HOME:-$HOME/.config}/aqueous/input.toml"
if [ ! -f "$input_cfg" ] && [ -f /etc/xdg/aqueous/input.toml ]; then
    install -Dm644 /etc/xdg/aqueous/input.toml "$input_cfg" 2>/dev/null || true
fi

# Seed the inert layout template as well. A root-owned system layout.toml is
# still common on managed and upgraded systems, and the layout sidecar is
# discovered ahead of $AQUEOUS_LAYOUT and [layout].path, so layout edits
# (gaps, borders, slots, stacking and snap zones) would otherwise persist
# through a file the configuration helper must refuse to write. Skip the seed
# when an explicit sidecar is configured, because the user file would shadow
# it; an active path assignment is one whose line is not commented out.
layout_seed=true
if [ -n "${AQUEOUS_LAYOUT:-}" ]; then
    layout_seed=false
elif [ -f "$cfg" ] && awk '
    /^[[:space:]]*\[/ { in_layout = ($0 ~ /^[[:space:]]*\[layout\][[:space:]]*$/) }
    in_layout && /^[[:space:]]*path[[:space:]]*=/ { found = 1; exit }
    END { exit !found }
' "$cfg"; then
    layout_seed=false
fi
layout_cfg="${XDG_CONFIG_HOME:-$HOME/.config}/aqueous/layout.toml"
if $layout_seed && [ ! -f "$layout_cfg" ] && [ -f /etc/xdg/aqueous/layout.toml ]; then
    install -Dm644 /etc/xdg/aqueous/layout.toml "$layout_cfg" 2>/dev/null || true
fi

# Seed the default window rules (Steam games on the primary output). The
# packaged wm.toml's [rules].path points at this same user file, so seeding
# it is what activates the defaults. Skip only when $AQUEOUS_RULES redirects
# rules elsewhere; an existing user copy is never overwritten.
rules_seed=true
if [ -n "${AQUEOUS_RULES:-}" ]; then
    rules_seed=false
fi
rules_cfg="${XDG_CONFIG_HOME:-$HOME/.config}/aqueous/rules.toml"
if $rules_seed && [ ! -f "$rules_cfg" ] && [ -f /etc/xdg/aqueous/rules.toml ]; then
    install -Dm644 /etc/xdg/aqueous/rules.toml "$rules_cfg" 2>/dev/null || true
fi

# Aqueous runs the compositor, window-management policy, input, and output
# configuration in one process. aqueous-init is its short-lived `-c` child and
# exports the live session environment.
# Run (not exec) so the wrapper can tear down the graphical session target
# after the compositor exits. Use an absolute path because display-manager
# session PATH values are often minimal. Caller arguments come last so an
# explicit flag (including -c) overrides the packaged default (#209).
# Stop a daemon left running across an upgrade from a pre-cutover package so it
# cannot retain the output socket. Current packages do not ship or start it.
systemctl --user stop aqueous-outputd.service 2>/dev/null || true
/usr/bin/aqueous -c /usr/bin/aqueous-init "$@"
status=$?
echo "[aqueous-wm] $(date -Is) aqueous exited status=$status"

# Tear down the graphical session wrapper so everything PartOf/BindsTo
# graphical-session.target (including the portals) stops cleanly.
# BindsTo should already do this, but stop it explicitly for robustness.
if command -v systemctl >/dev/null 2>&1; then
    systemctl --user stop aqueous-session.target 2>/dev/null || true
fi

exit $status
