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

# Keep session libvirt's config and state (domain XML, NVRAM, saves,
# snapshots) inside the target. libvirtd inherits XDG_CONFIG_HOME when it is
# auto-started, so clients and daemon must agree on it. Import the legacy
# user config once, and switch an idle incompatible session daemon.
CONFIG_HOME="${VMM_CONFIG_DIR:-$TARGET/config}"
CONFIG_LIBVIRT="$CONFIG_HOME/libvirt"
LEGACY_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
LEGACY_LIBVIRT="$LEGACY_CONFIG_HOME/libvirt"

same_path() {
    local a=${1%/} b=${2%/}
    [ -n "$a" ] || a=/
    [ -n "$b" ] || b=/
    [ "$a" = "$b" ]
}

config_home_for_pid() {
    local pid=$1 envs home cfg
    envs=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null || true)
    home=$(printf '%s\n' "$envs" | sed -n 's/^HOME=//p' | head -n 1)
    cfg=$(printf '%s\n' "$envs" | sed -n 's/^XDG_CONFIG_HOME=//p' | head -n 1)
    printf '%s\n' "${cfg:-${home:-$HOME}/.config}"
}

migrate_libvirt_config() {
    local src=$1 dst=$2
    [ -d "$src" ] || return 0
    mkdir -p "$(dirname "$dst")" 2>/dev/null || return 1
    python3 - "$src" "$dst" <<'PY' || return 1
import os
import shutil
import sys

src, dst = sys.argv[1:3]
tmp = dst + ".vmm-import"
skip_names = {"vmgr-heartbeat.log"}
skip_paths = {"qemu/ram"}

def ignore(path, names):
    rel = os.path.relpath(path, src).replace(os.sep, "/")
    out = set()
    for name in names:
        relname = name if rel == "." else rel + "/" + name
        full = os.path.join(path, name)
        if (name in skip_names or name == ".cache" or name.endswith(".sock")
                or relname in skip_paths):
            out.add(name)
        elif (os.path.exists(full) and not os.path.isdir(full)
              and not os.path.isfile(full) and not os.path.islink(full)):
            out.add(name)
        elif (os.path.isfile(full) and not os.path.islink(full)
              and not os.access(full, os.R_OK)):
            out.add(name)
    return out

if os.path.exists(tmp):
    shutil.rmtree(tmp, ignore_errors=True)
try:
    shutil.copytree(src, tmp, symlinks=True, ignore=ignore)
    # Re-anchor absolute links into the old config tree (pool autostart).
    for root, dirs, files in os.walk(tmp):
        for name in dirs + files:
            p = os.path.join(root, name)
            if not os.path.islink(p):
                continue
            target = os.readlink(p)
            if target == src or target.startswith(src + "/"):
                os.unlink(p)
                os.symlink(dst + target[len(src):], p)
    os.chmod(tmp, 0o700)
    os.replace(tmp, dst)
except Exception:
    shutil.rmtree(tmp, ignore_errors=True)
    raise
PY
}

prepare_target_config() {
    if [ ! -e "$CONFIG_LIBVIRT" ] && [ -d "$LEGACY_LIBVIRT" ] &&
       ! same_path "$LEGACY_LIBVIRT" "$CONFIG_LIBVIRT"; then
        migrate_libvirt_config "$LEGACY_LIBVIRT" "$CONFIG_LIBVIRT" || return 1
    fi
    mkdir -p "$CONFIG_HOME" "$CONFIG_LIBVIRT" 2>/dev/null || return 1
    chmod 700 "$CONFIG_HOME" "$CONFIG_LIBVIRT" 2>/dev/null || true
    if [ ! -f "$CONFIG_LIBVIRT/libvirt.conf" ]; then
        printf 'uri_default = "qemu:///session"\n' > "$CONFIG_LIBVIRT/libvirt.conf" ||
            return 1
    fi
    # Carry over virt-manager's GSettings (toolbar, console sizing, etc.)
    # from the pre-target ~/.config tree on first use.
    if [ ! -f "$CONFIG_HOME/dconf/user" ] &&
       [ -f "$LEGACY_CONFIG_HOME/dconf/user" ] &&
       ! same_path "$LEGACY_CONFIG_HOME" "$CONFIG_HOME"; then
        mkdir -p "$CONFIG_HOME/dconf" 2>/dev/null || true
        chmod 700 "$CONFIG_HOME/dconf" 2>/dev/null || true
        cp "$LEGACY_CONFIG_HOME/dconf/user" "$CONFIG_HOME/dconf/user" 2>/dev/null &&
            chmod 600 "$CONFIG_HOME/dconf/user" 2>/dev/null || true
    fi
    return 0
}

session_libvirtd_pid() {
    local pidfile="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/libvirt/libvirtd.pid" pid cmd
    [ -r "$pidfile" ] || return 1
    pid=$(tr -d '[:space:]' < "$pidfile" 2>/dev/null) || return 1
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null || return 1
    cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
    case "$cmd" in *libvirtd*) ;; *) return 1 ;; esac
    printf '%s\n' "$pid"
}

stop_session_libvirtd() {
    local pid=$1 i=0
    kill -TERM "$pid" 2>/dev/null || return 1
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    ! kill -0 "$pid" 2>/dev/null
}

use_target_config=1
daemon_pid=$(session_libvirtd_pid || true)
daemon_config=""
if [ -n "$daemon_pid" ]; then
    daemon_config=$(config_home_for_pid "$daemon_pid")
    if ! same_path "$daemon_config" "$CONFIG_HOME"; then
        running=$(virsh -c qemu:///session list --name --state-running 2>/dev/null) ||
            running="unknown"
        if [ -n "$running" ]; then
            echo "launch: session libvirtd is using $daemon_config while VMs are running" >&2
            echo "launch: shut down guests and relaunch to move libvirt state to $CONFIG_LIBVIRT" >&2
            use_target_config=0
        elif ! prepare_target_config; then
            echo "launch: cannot prepare libvirt config in $CONFIG_LIBVIRT; keeping $daemon_config" >&2
            use_target_config=0
        elif ! stop_session_libvirtd "$daemon_pid"; then
            echo "launch: idle session libvirtd did not stop; keeping $daemon_config" >&2
            use_target_config=0
        fi
    fi
fi
if [ "$use_target_config" = 1 ]; then
    if ! prepare_target_config; then
        echo "launch: cannot prepare libvirt config in $CONFIG_LIBVIRT; keeping legacy config" >&2
        use_target_config=0
    fi
fi
if [ "$use_target_config" = 1 ]; then
    export XDG_CONFIG_HOME="$CONFIG_HOME"
else
    export XDG_CONFIG_HOME="${daemon_config:-$LEGACY_CONFIG_HOME}"
fi

# Make sure the session libvirtd is not holding target-specific cache/helper
# environment. It is started with XDG_CONFIG_HOME above, but cache and helper
# paths stay default so moving the target cannot leave it creating old paths.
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

# Default to session libvirt; with an empty per-target config virt-manager
# would otherwise probe qemu:///system first.
connect_arg=0
for arg in "$@"; do
    case "$arg" in
        -c|--connect|--connect=*) connect_arg=1 ;;
    esac
done
if [ "$connect_arg" = 0 ]; then
    set -- --connect qemu:///session "$@"
fi

exec "$TARGET/bin/virt-manager" "$@"
