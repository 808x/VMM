#!/bin/bash
# VMM_PAGE: after
# VMM_FLAG: desktop-item
# VMM_NAME: Add desktop launcher
# VMM_VAR: launchitem
# VMM_TICK: yes
# VMM_PHASE: post
# VMM_DESC: (Recommended) Adds VMM entry to desktop application menu
set -eu
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../lib.sh"

target=$(vmm_target)
if [ ! -x "$target/launch.sh" ]; then
    warn "no launcher at $target/launch.sh; skipping desktop item"
    exit 0
fi
dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
mkdir -p "$dir" || { warn "cannot create $dir"; exit 0; }
cat > "$dir/vmm.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=VMM
Comment=Launch the VMM QEMU/virt-manager profile
Exec=$target/launch.sh
Icon=$target/share/icons/vmm.png
Terminal=false
Categories=System;Emulator;
StartupWMClass=virt-manager
EOF
note "wrote $dir/vmm.desktop"
