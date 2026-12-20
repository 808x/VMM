#!/bin/bash
# Launch the VMM virt-manager fork from this target.
set -u

# Re-exec as the invoking user when started via sudo.
if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
    home=$(getent passwd "$SUDO_USER" | cut -d: -f6)
    uid=$(id -u "$SUDO_USER")
    [ -n "$home" ] || home="/home/$SUDO_USER"
    export XDG_RUNTIME_DIR="/run/user/$uid"
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
    exec sudo -u "$SUDO_USER" -H env \
        HOME="$home" \
        DISPLAY="${DISPLAY:-:0}" \
        XAUTHORITY="${XAUTHORITY:-$home/.Xauthority}" \
        XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
        DBUS_SESSION_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS" \
        "$0" "$@"
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="$DIR"
# A copied launch.sh may sit above a target/ directory.
if [ -d "$DIR/target" ]; then
    cd "$DIR/target" || exit 1
    TARGET="$(pwd)"
fi
# Extracted releases and moved targets carry a build-time path in their
# wrappers and config.  Refresh generated files for the current location on
# every launch instead of trusting where the target was originally built.
if [ -x "$TARGET/bin/vmm-relocate" ]; then
    "$TARGET/bin/vmm-relocate" >/dev/null 2>&1 || true
fi
export PYTHONDONTWRITEBYTECODE=1

# Make sure the session libvirtd is not holding target-specific environment.
# If it has to be started, do so before target variables (cache/helpers) are
# exported, so moving the target later cannot leave it creating old paths.
if command -v virsh >/dev/null 2>&1; then
    (
        unset XDG_CACHE_HOME LD_LIBRARY_PATH PYTHONPATH GSETTINGS_SCHEMA_DIR
        virsh -c qemu:///session version >/dev/null 2>&1 ||
            { sleep 0.5; virsh -c qemu:///session version >/dev/null 2>&1; }
    ) || true
fi
[ -f "$TARGET/profile.conf" ] && . "$TARGET/profile.conf"
[ -n "${QEMU_GTK_REFRESH_RATE:-}" ] && export QEMU_GTK_REFRESH_RATE
[ -n "${VK_DRIVER_FILES:-}" ] && export VK_DRIVER_FILES
[ -n "${MESA_VK_DEVICE_SELECT:-}" ] && export MESA_VK_DEVICE_SELECT

# Re-point the desktop entry after a target move.
desktop="${XDG_DATA_HOME:-$HOME/.local/share}/applications/vmm.desktop"
if [ -f "$desktop" ] && ! grep -qxF "Exec=$TARGET/launch.sh" "$desktop"; then
    tmp="$desktop.vmm.$$"
    if awk -v ex="Exec=$TARGET/launch.sh" '
        BEGIN { done = 0 }
        /^Exec=/ { print ex; done = 1; next }
        { print }
        END { if (!done) print ex }
    ' "$desktop" > "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$desktop"
    else
        rm -f "$tmp"
    fi
fi

if [ ! -x "$TARGET/bin/virt-manager" ]; then
    echo "launch: no virt-manager in $TARGET/bin; run ./install.sh --virtmgr:bin=compile" >&2
    exit 1
fi

# Keep virt-manager cache inside the target.
export XDG_CACHE_HOME="${VMM_CACHE_DIR:-$TARGET/cache}"
mkdir -p "$XDG_CACHE_HOME" 2>/dev/null ||
    echo "launch: cannot create cache dir $XDG_CACHE_HOME" >&2

export GSETTINGS_SCHEMA_DIR="$TARGET/share/glib-2.0/schemas${GSETTINGS_SCHEMA_DIR:+:$GSETTINGS_SCHEMA_DIR}"
export PYTHONPATH="$TARGET/share/virt-manager${PYTHONPATH:+:$PYTHONPATH}"
[ -x "$TARGET/libexec/virgl_render_server" ] &&
    export RENDER_SERVER_EXEC_PATH="$TARGET/libexec/virgl_render_server"

if [ -z "${VK_DRIVER_FILES:-}" ]; then
    for f in /usr/share/vulkan/icd.d/*.json; do
        [ -e "$f" ] || continue
        case "$f" in *lvp_*|*virtio*) ;; *)
            VK_DRIVER_FILES="${VK_DRIVER_FILES:+$VK_DRIVER_FILES:}$f" ;;
        esac
    done
    export VK_DRIVER_FILES
fi

if [ -n "${WAYLAND_DISPLAY:-}" ]; then
    if [ "${GDK_BACKEND:-}" != "x11" ]; then
        echo "launch: Wayland session detected; forcing GDK_BACKEND=x11" >&2
        echo "launch: X11 reparent needs XWayland, and scaling is per-monitor" >&2
    fi
    export GDK_BACKEND=x11
fi

RUN_DIR="${VMM_RUN_DIR:-$TARGET/run}"
mkdir -p "$RUN_DIR" "$TARGET/state"
exec 9>"$RUN_DIR/instance.lock"
if ! flock -n 9; then
    echo "launch: already running" >&2
    if command -v wmctrl >/dev/null; then
        wmctrl -a "Virtual Machine" 2>/dev/null || true
    elif command -v xdotool >/dev/null; then
        xdotool search --name "Virtual Machine" windowactivate 2>/dev/null || true
    fi
    exit 0
fi

if [ ! -x "$TARGET/bin/qemu-system-x86_64" ] &&
   [ ! -x "$TARGET/qemu/bin/qemu-system-x86_64" ] &&
   [ ! -x "$TARGET/state/qemu" ] &&
   ! command -v qemu-system-x86_64 >/dev/null; then
    echo "launch: no QEMU configured; run ./install.sh --qemu:bin=compile" >&2
fi

# On AppArmor hosts libvirt cannot execute a QEMU binary from a new target
# until its local rule includes it. Offer the one-time host setup on first run.
if [ "$(id -u)" != 0 ] &&
   [ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null || true)" = Y ] &&
   [ -d /etc/apparmor.d ] && [ -x "$TARGET/bin/vmm-host-tools" ] &&
   ! grep -qF "\"$TARGET/**\"" /etc/apparmor.d/local/abstractions/libvirt-qemu 2>/dev/null; then
    if [ -t 0 ] && command -v sudo >/dev/null 2>&1; then
        echo "launch: one-time libvirt/AppArmor setup for $TARGET" >&2
        sudo "$TARGET/bin/vmm-host-tools" --libvirt-only ||
            echo "launch: host setup failed; VMs may not start" >&2
    else
        echo "launch: AppArmor is not configured for $TARGET; run: sudo $TARGET/bin/vmm-host-tools --libvirt-only" >&2
    fi
fi

# On the first launch of a fresh profile, define the example domains. Later
# launches only sync values into already-defined domains.
if [ -z "${VMM_NO_SYNC:-}" ] && [ -x "$TARGET/bin/vmm-define" ] &&
   [ -f "$TARGET/profile.conf" ] && command -v virsh >/dev/null 2>&1; then
    if domains=$(virsh -c qemu:///session list --all --name 2>/dev/null) &&
       [ -z "$domains" ] &&
       grep -qE '^[[:space:]]*UUID=""' "$TARGET/profile.conf"; then
        "$TARGET/bin/vmm-define" --define ||
            echo "launch: could not define example domains; continuing" >&2
    fi
    "$TARGET/bin/vmm-define" --sync ||
        echo "launch: profile sync failed; continuing" >&2
fi

exec "$TARGET/bin/virt-manager" "$@"
