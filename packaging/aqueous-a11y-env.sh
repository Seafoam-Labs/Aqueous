# Sourced by the Aqueous session wrappers and the screen-reader owner.
# This file is intentionally safe to source with `set -u`; accessibility setup
# is always best-effort and never prevents the graphical session from starting.

aq_a11y_is_real_session() {
    [ "${AQUEOUS_NESTED:-0}" != 1 ] &&
        [ "${AQUEOUS_TEST_SESSION:-0}" != 1 ] &&
        [ "${AQUEOUS_TEST:-0}" != 1 ]
}

aq_a11y_set_session_marker() {
    if aq_a11y_is_real_session; then
        export AQUEOUS_A11Y_PRODUCTION=1
    else
        # D-Bus cannot delete activation variables. Export 0 in isolated
        # sessions so an inherited production=1 cannot remain in user services.
        export AQUEOUS_A11Y_PRODUCTION=0
    fi
}

aq_a11y_session_requested() {
    aq_a11y_is_real_session || [ "${AQUEOUS_A11Y_SESSION:-0}" = 1 ]
}

aq_a11y_policy_file() {
    printf '%s/aqueous/a11y-screen-reader-policy\n' "${XDG_RUNTIME_DIR:-/nonexistent}"
}

aq_a11y_owner_status_file() {
    printf '%s/aqueous/a11y-screen-reader-owner\n' "${XDG_RUNTIME_DIR:-/nonexistent}"
}

aq_a11y_write_owner_status() {
    _aq_a11y_owner_state=${1:-}
    case $_aq_a11y_owner_state in
        disabled|starting|running|backoff|gave_up|unavailable|stopped) ;;
        *) return 0 ;;
    esac
    [ -n "${XDG_RUNTIME_DIR:-}" ] || return 0
    case $XDG_RUNTIME_DIR in
        /*) ;;
        *) return 0 ;;
    esac
    _aq_a11y_owner_file=$(aq_a11y_owner_status_file)
    _aq_a11y_owner_dir=$(dirname "$_aq_a11y_owner_file")
    (umask 077; mkdir -p "$_aq_a11y_owner_dir") 2>/dev/null || return 0
    # A symlink at the status path is never followed or overwritten through.
    if [ -L "$_aq_a11y_owner_file" ]; then
        rm -f "$_aq_a11y_owner_file" 2>/dev/null || return 0
    fi
    _aq_a11y_owner_tmp="$_aq_a11y_owner_dir/.a11y-screen-reader-owner.$$"
    rm -f "$_aq_a11y_owner_tmp" 2>/dev/null || true
    (umask 077; printf '%s\n' "$_aq_a11y_owner_state" > "$_aq_a11y_owner_tmp") 2>/dev/null || {
        rm -f "$_aq_a11y_owner_tmp" 2>/dev/null || true
        return 0
    }
    mv -f "$_aq_a11y_owner_tmp" "$_aq_a11y_owner_file" 2>/dev/null || {
        rm -f "$_aq_a11y_owner_tmp" 2>/dev/null || true
        return 0
    }
    return 0
}

aq_a11y_policy() {
    _aq_a11y_policy=${AQUEOUS_SCREEN_READER:-disabled}
    if [ "${AQUEOUS_A11Y_RUNTIME_POLICY:-0}" = 1 ]; then
        _aq_a11y_policy_file=$(aq_a11y_policy_file)
        if [ -f "$_aq_a11y_policy_file" ] && [ ! -L "$_aq_a11y_policy_file" ]; then
            IFS= read -r _aq_a11y_runtime_policy < "$_aq_a11y_policy_file" || _aq_a11y_runtime_policy=
            case $_aq_a11y_runtime_policy in
                auto|enabled|disabled) _aq_a11y_policy=$_aq_a11y_runtime_policy ;;
            esac
        fi
    fi
    printf '%s\n' "$_aq_a11y_policy"
}

aq_a11y_environment() {
    aq_a11y_set_session_marker
    aq_a11y_session_requested || return 0

    # An explicitly set value, including an empty value or "none", is an
    # override. Never manufacture NO_AT_BRIDGE or otherwise disable the bridge.
    if [ "${GTK_A11Y+x}" != x ]; then
        GTK_A11Y=atspi
    fi
    export GTK_A11Y

    # Carry the policy and session markers into the user manager as well, so
    # the Orca owner sees the same real/isolated context as this wrapper.
    export AQUEOUS_SCREEN_READER="${AQUEOUS_SCREEN_READER:-disabled}"
    export AQUEOUS_A11Y_SESSION="${AQUEOUS_A11Y_SESSION:-0}"
    export AQUEOUS_NESTED="${AQUEOUS_NESTED:-0}"
    export AQUEOUS_TEST_SESSION="${AQUEOUS_TEST_SESSION:-0}"
    export AQUEOUS_TEST="${AQUEOUS_TEST:-0}"

    # Export the sampled auto-policy state for the compositor's manager. The
    # explicit enabled/disabled policy remains authoritative in both places.
    if aq_a11y_screen_reader_enabled; then
        export AQUEOUS_A11Y_ENABLED=1
    else
        export AQUEOUS_A11Y_ENABLED=0
    fi

    # Calling the well-known name activates org.a11y.Bus when its D-Bus service
    # is installed. busctl prints `s "address"` for this string return value.
    aq_a11y_address=
    if [ -z "${AT_SPI_BUS_ADDRESS:-}" ] && command -v busctl >/dev/null 2>&1; then
        aq_a11y_address=$(busctl --user --timeout=5 call \
            org.a11y.Bus /org/a11y/bus org.a11y.Bus GetAddress 2>/dev/null) || aq_a11y_address=
        aq_a11y_address=${aq_a11y_address#s }
        aq_a11y_address=${aq_a11y_address#\"}
        aq_a11y_address=${aq_a11y_address%\"}
    fi
    if [ -n "$aq_a11y_address" ]; then
        case $aq_a11y_address in
            *:*) AT_SPI_BUS_ADDRESS=$aq_a11y_address ;;
        esac
    fi
    # Always export the variable, using an empty value when no address is
    # available; a non-empty value remains an explicit override.
    AT_SPI_BUS_ADDRESS=${AT_SPI_BUS_ADDRESS:-}
    export AT_SPI_BUS_ADDRESS
    return 0
}

aq_a11y_screen_reader_enabled() {
    aq_a11y_session_requested || return 1
    _aq_a11y_policy=$(aq_a11y_policy)
    case $_aq_a11y_policy in
        enabled) return 0 ;;
        disabled) return 1 ;;
        auto)
            if [ "${AQUEOUS_A11Y_RUNTIME_POLICY:-0}" = 1 ]; then
                case ${AQUEOUS_A11Y_ENABLED:-} in
                    1|true|yes) return 0 ;;
                    0|false|no) return 1 ;;
                esac
            fi
            ;;
        *) return 1 ;;
    esac

    # GNOME's standard screen-reader setting is the auto-policy source. A
    # missing schema/tool is a disabled auto policy, not a session failure.
    command -v gsettings >/dev/null 2>&1 || return 1
    [ "$(gsettings get org.gnome.desktop.a11y.applications screen-reader-enabled 2>/dev/null)" = true ]
}
