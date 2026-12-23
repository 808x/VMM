#!/bin/bash
# VMM_PAGE: host
# VMM_FLAG: deps
# VMM_NAME: Install build/runtime dependencies
# VMM_VAR: install_deps
# VMM_PHASE: early
# VMM_ARGS: --install build,runtime
# VMM_DESC: (Optional) Installs missing build tools and runtime packages with sudo; covers compiler, Meson/Ninja, dev headers, GTK, libvirt, SPICE and Vulkan. Enable on fresh host
# VMM_SUDO: yes
# VMM_POST: no
set -eu
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../lib.sh"

: "${VMM_STATE:?VMM_STATE is not set}"
deps_state="$VMM_STATE/new-deps"
runtime_state="$VMM_STATE/new-runtime-deps"

pkg_snapshot() {
    case "$(distro_id)" in
        *arch*) pacman -Qq 2>/dev/null ;;
        *debian*|*ubuntu*)
            dpkg-query -W -f='${binary:Package}\n' 2>/dev/null ;;
        *fedora*|*rhel*|*centos*)
            rpm -qa --qf '%{NAME}\n' 2>/dev/null ;;
    esac | sort -u
}

pkg_install() {
    local pkgs="$1" fallback="$2"
    case "$(distro_id)" in
        *arch*) as_root pacman -S --needed --noconfirm $pkgs ;;
        *debian*|*ubuntu*) as_root apt-get update && as_root apt-get install -y $pkgs ;;
        *fedora*|*rhel*|*centos*) as_root dnf install -y $pkgs ;;
        *) die "$fallback" ;;
    esac
}

record_new_deps() {
    local before="$1" after="$2" target="$3" label="$4"
    local newf="$target.tmp.new"
    [ -n "$before" ] && [ -n "$after" ] || {
        warn "package list unavailable; dependency tally skipped"
        return 0
    }
    mkdir -p "$VMM_STATE"
    comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") |
        sed '/^$/d' > "$newf"
    [ -s "$newf" ] || { rm -f "$newf"; return 0; }
    { [ -f "$target" ] && cat "$target"; cat "$newf"; } |
        sort -u > "$target.tmp"
    mv -f "$target.tmp" "$target"
    rm -f "$newf"
    note "recorded $(wc -l < "$target") package(s) added by $label"
}

pkg_missing=()
pkg_check() { pkg-config --exists "$1" 2>/dev/null || pkg_missing+=("$1"); }
pkg_check_min() {
    local pkg="$1" min="$2" ver
    ver=$(pkg-config --modversion "$pkg" 2>/dev/null) || {
        pkg_missing+=("$pkg>=$min")
        return
    }
    [ "$(printf '%s\n%s\n' "$min" "$ver" | sort -V | head -1)" = "$min" ] ||
        pkg_missing+=("$pkg>=$min")
}

meson_version_ok() {
    local ver
    command -v meson >/dev/null 2>&1 || return 1
    ver=$(meson --version 2>/dev/null | head -n1)
    [ -n "$ver" ] &&
        [ "$(printf '%s\n%s\n' 1.6.0 "$ver" | sort -V | head -1)" = 1.6.0 ]
}

gi_check() {
    python3 - "$1" <<'PY' 2>/dev/null || pkg_missing+=("python:gi")
import sys
import gi
gi.require_version("Gtk", "3.0")
gi.require_version("LibvirtGLib", "1.0")
if len(sys.argv) > 1 and sys.argv[1]:
    gi.require_version(sys.argv[1], "3.0")
PY
}

py_runtime_check() {
    local spec
    for spec in libvirt libxml2 requests \
                gi:Gtk:3.0 gi:GtkSource:4 gi:Vte:2.91 \
                gi:GtkVnc:2.0 gi:SpiceClientGtk:3.0 \
                gi:LibvirtGLib:1.0 gi:Libosinfo:1.0; do
        python3 - "$spec" <<'PY' 2>/dev/null || pkg_missing+=("python:$spec")
import importlib
import sys
spec = sys.argv[1]
if spec.startswith("gi:"):
    _, ns, ver = spec.split(":")
    import gi
    gi.require_version(ns, ver)
    importlib.import_module("gi.repository." + ns)
else:
    importlib.import_module(spec)
PY
    done
}

deps_check() {
    local c
    for c in git curl tar xz patch ninja cmake pkg-config python3 gcc g++ rst2man patchelf; do
        command -v "$c" >/dev/null 2>&1 || pkg_missing+=("cmd:$c")
    done
    meson_version_ok || pkg_missing+=("cmd:meson>=1.6")
    pkg_check_min glib-2.0 2.66.0
    pkg_check_min gtk+-3.0 3.22.0
    pkg_check_min spice-protocol 0.14.3
    pkg_check_min spice-server 0.15.0
    pkg_check_min gnutls 3.7.5
    pkg_check_min libpipewire-0.3 0.3.60
    pkg_check_min liburing 0.3
    for p in gbm libdrm epoxy x11 xcursor xi xfixes xrandr xrender xext xscrnsaver xtst \
             libusb-1.0 libpulse alsa libusbredirparser-0.5 slirp libcacard \
             libzstd libpng libjpeg libsasl2 libudev pixman-1; do
        pkg_check "$p"
    done
    printf '#include <libaio.h>\n' | gcc -E - >/dev/null 2>&1 ||
        pkg_missing+=("hdr:libaio")
    printf '#include <libfdt.h>\nint main(void) { return 0; }\n' |
        gcc -x c - -lfdt -o /dev/null 2>/dev/null ||
        pkg_missing+=("lib:libfdt")
    python3 -c 'import yaml' 2>/dev/null || pkg_missing+=("python:yaml")
    python3 -c 'import mako' 2>/dev/null || pkg_missing+=("python:mako")
}

vm_deps_check() {
    local c
    for c in git meson ninja pkg-config python3 rst2man; do
        command -v "$c" >/dev/null 2>&1 || pkg_missing+=("cmd:$c")
    done
    pkg_check gio-2.0
}

ovmf_deps_check() {
    local c
    for c in gcc make nasm iasl python3; do
        command -v "$c" >/dev/null 2>&1 || pkg_missing+=("cmd:$c")
    done
}

# ldconfig lives in sbin, which is not on a normal user's PATH on Debian or
# Arch.  Resolve it explicitly; otherwise every soname looks absent.
ld_cache() {
    local ld
    for ld in "$(command -v ldconfig 2>/dev/null)" \
              /usr/sbin/ldconfig /sbin/ldconfig /usr/bin/ldconfig; do
        [ -n "$ld" ] && [ -x "$ld" ] || continue
        "$ld" -p 2>/dev/null && return 0
    done
    return 1
}

have_lib() {
    local so=$1 d
    for d in /usr/lib /usr/lib64 /lib /lib64 \
             /usr/lib/x86_64-linux-gnu /lib/x86_64-linux-gnu \
             /usr/lib/aarch64-linux-gnu /lib/aarch64-linux-gnu; do
        [ -e "$d/$so" ] && return 0
    done
    return 1
}

# Runtime check: the deployed target loads these at run time, so test
# sonames and GI typelibs rather than -dev pkg-config files.
runtime_deps_check() {
    command -v python3 >/dev/null 2>&1 || pkg_missing+=("cmd:python3")
    command -v passt >/dev/null 2>&1 || pkg_missing+=("cmd:passt")
    if ! command -v libvirtd >/dev/null 2>&1 &&
       [ ! -x /usr/sbin/libvirtd ] && [ ! -x /usr/bin/libvirtd ]; then
        pkg_missing+=("libvirtd")
    fi
    if command -v python3 >/dev/null 2>&1; then
        py_runtime_check
    fi
    local so cache
    cache=$(ld_cache) || cache=""
    for so in libgtk-3.so.0 libgtk-vnc-2.0.so.0 libspice-client-gtk-3.0.so.5 \
              libgtksourceview-4.so.0 libvte-2.91.so.0 libvulkan.so.1 \
              libdrm.so.2 libepoxy.so.0 libgbm.so.1 libvirt.so.0 \
              libgnutls.so.30 libpipewire-0.3.so.0 libpulse.so.0 \
              libasound.so.2 liburing.so.2 libspice-server.so.1 \
              libusbredirparser.so.1 libslirp.so.0 libcacard.so.0 \
              libfdt.so.1 libusb-1.0.so.0 libosinfo-1.0.so.0; do
        if [ -n "$cache" ]; then
            printf '%s\n' "$cache" | grep -Fq "$so" || pkg_missing+=("lib:$so")
        else
            have_lib "$so" || pkg_missing+=("lib:$so")
        fi
    done
    if [ -n "$cache" ]; then
        printf '%s\n' "$cache" | grep -Eq 'libaio\.so\.1(t64)?' ||
            pkg_missing+=("lib:libaio")
    else
        have_lib libaio.so.1 || have_lib libaio.so.1t64 ||
            pkg_missing+=("lib:libaio")
    fi
}

missing_count() {
    case "$1" in
        qemu)         pkg_missing=(); deps_check ;;
        virt-manager) pkg_missing=(); vm_deps_check ;;
        ovmf)         pkg_missing=(); ovmf_deps_check ;;
        runtime)      pkg_missing=(); runtime_deps_check ;;
        *) die "unknown dependency target '$1'" ;;
    esac
    printf '%s' "${#pkg_missing[@]}"
}

ensure_meson_for_build() {
    meson_version_ok && return 0
    local venv=/usr/local/lib/vmm-meson
    note "installing Meson >= 1.6 in $venv"
    as_root rm -rf "$venv"
    as_root python3 -m venv "$venv" ||
        die "cannot create Meson venv; install python3-venv or Meson >= 1.6 manually"
    as_root env PIP_DISABLE_PIP_VERSION_CHECK=1 \
        "$venv/bin/python3" -m pip install --quiet 'meson>=1.6' ||
        die "cannot install Meson >= 1.6 in $venv"
    as_root ln -sf "$venv/bin/meson" /usr/local/bin/meson
    hash -r 2>/dev/null || true
    meson_version_ok || die "Meson >= 1.6 installation failed"
}

install_build_deps() {
    local id pkgs before after
    id=$(distro_id)
    before=$(pkg_snapshot)
    case "$id" in
        *arch*)
            pkgs="base-devel git curl xz meson ninja cmake pkgconf python
                  gtk3 spice-protocol spice gnutls pipewire libpulse alsa-lib
                  libusb usbredir liburing libaio libslirp libcacard dtc
                  zstd libpng libjpeg-turbo libsasl
                  libdrm libepoxy mesa libx11 libxkbcommon libxss libxtst gettext
                  python-yaml python-mako python-docutils
                  nasm acpica glslang patchelf"
            ;;
        *debian*|*ubuntu*)
            pkgs="build-essential git curl xz-utils patch meson cmake ninja-build pkg-config python3 python3-venv python3-pip
                  libglib2.0-dev libgtk-3-dev libspice-protocol-dev libspice-server-dev
                  libgnutls28-dev libpipewire-0.3-dev libpulse-dev libasound2-dev libudev-dev
                  libusb-1.0-0-dev libusbredirparser-dev
                  libdrm-dev libepoxy-dev libgbm-dev liburing-dev libaio-dev libslirp-dev
                  libcacard-dev libfdt-dev libpixman-1-dev libzstd-dev libpng-dev libjpeg-dev
                  libsasl2-dev zlib1g-dev libx11-dev libxkbcommon-dev libxss-dev libxtst-dev
                  gettext python3-yaml python3-mako python3-docutils
                  nasm acpica-tools glslang-tools patchelf"
            ;;
        *fedora*|*rhel*|*centos*)
            pkgs="gcc gcc-c++ git curl tar xz patch meson cmake ninja-build pkgconf python3-devel glib2-devel
                  gtk3-devel spice-protocol-devel spice-server-devel gnutls-devel
                  pipewire-devel pulseaudio-libs-devel alsa-lib-devel libusb1-devel
                  libusbredir-devel libdrm-devel
                  libepoxy-devel mesa-libgbm-devel liburing-devel libaio-devel libslirp-devel
                  libcacard-devel libfdt-devel pixman-devel libzstd-devel libpng-devel
                  libjpeg-turbo-devel cyrus-sasl-devel systemd-devel
                  libX11-devel libxkbcommon-devel libXScrnSaver-devel libXtst-devel gettext
                  python3-pyyaml python3-mako python3-docutils nasm acpica-tools
                  glslang patchelf"
            ;;
        *) die "unknown distro; install meson, gtk3, spice, virgl and python-gi manually" ;;
    esac
    pkg_install "$pkgs" "unknown distro; install meson, gtk3, spice, virgl and python-gi manually"
    ensure_meson_for_build
    after=$(pkg_snapshot)
    record_new_deps "$before" "$after" "$deps_state" "deps"
}

install_runtime_deps() {
    local id pkgs before after
    id=$(distro_id)
    before=$(pkg_snapshot)
    case "$id" in
        *arch*)
            pkgs="python python-gobject python-cairo python-requests libvirt-python
                  gtk3 spice-gtk spice libusb usbredir
                  libdrm libepoxy mesa vulkan-icd-loader libx11 libxkbcommon libxml2 libvirt
                  libvirt-glib gtk-vnc libosinfo gtksourceview4 vte3 libcacard dtc
                  pixman zlib libslirp gnutls pipewire libpulse
                  alsa-lib liburing libaio zstd libpng libjpeg-turbo libsasl passt"
            ;;
        *debian*|*ubuntu*)
            pkgs="python3 python3-gi python3-gi-cairo python3-cairo
                  python3-libvirt python3-libxml2 python3-requests
                  gir1.2-gtk-3.0 gir1.2-gtk-vnc-2.0 gir1.2-gtksource-4
                  gir1.2-libosinfo-1.0 gir1.2-libvirt-glib-1.0
                  gir1.2-spiceclientgtk-3.0 gir1.2-vte-2.91
                  libgtk-3-0 libspice-client-gtk-3.0-5 libpipewire-0.3-0
                  libusb-1.0-0 libdrm2 libepoxy0 libgbm1
                  libvulkan1 libx11-6 libxkbcommon0 libxml2
                  libvirt-daemon-system libvirt-clients
                  libpixman-1-0 libslirp0 zlib1g passt mesa-vulkan-drivers"
            ;;
        *fedora*|*rhel*|*centos*)
            pkgs="python3 python3-gobject python3-cairo python3-libvirt python3-libxml2
                  python3-requests gtk3 spice-gtk spice-server gtk-vnc2 libosinfo osinfo-db
                  libusb1 usbredir libdrm libepoxy mesa-libgbm
                  vulkan-loader libX11 libxkbcommon libxml2 libvirt libvirt-daemon-kvm
                  libvirt-daemon-config-network libvirt-glib gtksourceview4 vte291
                  pixman zlib libslirp gnutls pipewire-libs
                  pulseaudio-libs alsa-lib liburing libaio libcacard libfdt
                  cyrus-sasl-lib libpng libjpeg-turbo libzstd passt mesa-vulkan-drivers"
            ;;
        *) die "unknown distro; install GTK3, python3-gi, libvirt and Vulkan manually" ;;
    esac
    pkg_install "$pkgs" "unknown distro; install GTK3, python3-gi, libvirt and Vulkan manually"
    after=$(pkg_snapshot)
    record_new_deps "$before" "$after" "$runtime_state" "runtime deps"
}

case "${1:-}" in
    --missing)
        for t in qemu virt-manager ovmf runtime; do
            printf '%s|%s\n' "$t" "$(missing_count "$t")"
        done
        ;;
    --install)
        targets="${2:-build,runtime}"
        case ",$targets," in *,build,*)   install_build_deps ;; esac
        case ",$targets," in *,runtime,*) install_runtime_deps ;; esac
        ;;
    ""|-h|--help)
        echo "usage: 0001-deps.sh --missing | --install [build[,runtime]]" >&2
        exit 2
        ;;
    *) die "unknown argument: $1" ;;
esac
