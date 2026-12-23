#!/bin/bash
# VMM_PAGE: host
# VMM_FLAG: vfio
# VMM_NAME: Session VFIO helper (optional)
# VMM_VAR: session_vfio
# VMM_PHASE: post
# VMM_DESC: (Optional) Installs session VFIO helper, udev rule and sudoers entry. Enable only for PCI passthrough
# VMM_SUDO: yes
set -eu
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../lib.sh"

root=$(vmm_root)
target=$(vmm_target)
tools="$target/bin/vmm-host-tools"
[ -x "$tools" ] || tools="$root/share/bin/vmm-host-tools"
[ -x "$tools" ] || die "vmm-host-tools is not present in target or source tree"
helper="$target/libexec/vmm-vfio-ctl"
[ -f "$helper" ] || helper="$root/share/bin/vmm-vfio-ctl"

note "installing vfio helper (host-global, opt-in)"
VMM_TARGET="$target" VMM_VFIO_HELPER="$helper" "$tools" --vfio-only
note "vfio helper installed; this grants libvirt-group users device control"
