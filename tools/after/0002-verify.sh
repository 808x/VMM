#!/bin/bash
# VMM_PAGE: after
# VMM_FLAG: verify
# VMM_NAME: Verify installation
# VMM_VAR: verify
# VMM_TICK: yes
# VMM_PHASE: post
# VMM_DESC: (Recommended) Checks launcher, QEMU and firmware paths after install
set -eu
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../lib.sh"

target=$(vmm_target)
rc=0
section "verify"

if [ -x "$target/bin/vmm-qemu" ]; then
    "$target/bin/vmm-qemu" -version 2>/dev/null | head -1 || rc=1
fi
if [ -x "$target/launch.sh" ]; then
    note "launcher: $target/launch.sh"
else
    warn "launcher missing: $target/launch.sh"
    rc=1
fi
if [ -d "$target/share/firmware/OVMF" ]; then
    for f in OVMF_CODE_4M.fd OVMF_VARS_4M.fd; do
        [ -e "$target/share/firmware/OVMF/$f" ] ||
            { warn "firmware missing: $target/share/firmware/OVMF/$f"; rc=1; }
    done
fi
if [ -e "$target/state/qemu" ] || [ -d "$target/qemu" ]; then
    note "qemu: $target/state/qemu"
fi
[ "$rc" = 0 ] && note "verify: ok" || warn "verify: issues above"
