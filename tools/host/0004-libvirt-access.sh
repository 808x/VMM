#!/bin/bash
# VMM_PAGE: host
# VMM_FLAG: libvirt
# VMM_NAME: Grant libvirt access to this prefix
# VMM_VAR: libvirt_access
# VMM_TICK: yes
# VMM_PHASE: define
# VMM_DESC: Fix AppArmor rules, parent traversal and prefix ownership so libvirtd can launch the compiled QEMU.
# VMM_SUDO: yes
# VMM_POST: yes
set -eu
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../lib.sh"

root=$(vmm_root)
prefix=$(vmm_prefix)
tool="$prefix/bin/vmm-host-tools"
[ -x "$tool" ] || tool="$root/share/bin/vmm-host-tools"
[ -x "$tool" ] || die "vmm-host-tools is not present in prefix or source tree"

note "configuring libvirt access for $prefix (owner ${VMM_USER:-${SUDO_USER:-root}})"
VMM_PREFIX="$prefix" VMM_USER="${VMM_USER:-${SUDO_USER:-root}}" \
    "$tool" --libvirt-only
