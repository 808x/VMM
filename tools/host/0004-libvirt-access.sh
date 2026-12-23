#!/bin/bash
# VMM_PAGE: host
# VMM_FLAG: libvirt
# VMM_NAME: Allow libvirt to launch QEMU
# VMM_VAR: libvirt_access
# VMM_TICK: yes
# VMM_PHASE: define
# VMM_DESC: (Recommended) Fixes AppArmor rules, target ownership and parent traversal. Session libvirt can then launch built QEMU; uses sudo
# VMM_SUDO: yes
# VMM_POST: yes
set -eu
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../lib.sh"

root=$(vmm_root)
target=$(vmm_target)
tool="$target/bin/vmm-host-tools"
[ -x "$tool" ] || tool="$root/share/bin/vmm-host-tools"
[ -x "$tool" ] || die "vmm-host-tools is not present in target or source tree"

note "configuring libvirt access for $target (owner ${VMM_USER:-${SUDO_USER:-root}})"
VMM_TARGET="$target" VMM_USER="${VMM_USER:-${SUDO_USER:-root}}" \
    "$tool" --libvirt-only
