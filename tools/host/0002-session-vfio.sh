#!/bin/bash
# VMM_PAGE: host
# VMM_FLAG: vfio
# VMM_NAME: Session VFIO helper (host-global)
# VMM_VAR: session_vfio
# VMM_PHASE: post
# VMM_DESC: Install /usr/local/sbin/vmm-vfio-ctl, a udev rule and sudoers entry.
# VMM_SUDO: yes
set -eu
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../lib.sh"

root=$(vmm_root)
prefix=$(vmm_prefix)
tools="$prefix/bin/vmm-host-tools"
[ -x "$tools" ] || tools="$root/share/bin/vmm-host-tools"
[ -x "$tools" ] || die "vmm-host-tools is not present in prefix or source tree"
helper="$prefix/libexec/vmm-vfio-ctl"
[ -f "$helper" ] || helper="$root/share/bin/vmm-vfio-ctl"

note "installing vfio helper (host-global, opt-in)"
VMM_PREFIX="$prefix" VMM_VFIO_HELPER="$helper" "$tools" --vfio-only
note "vfio helper installed; this grants libvirt-group users device control"
