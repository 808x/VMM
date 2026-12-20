#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: usb-kbdremap
# VMM_NAME: USB keyboard remapping
# VMM_DESC: Keyboard remap profiles for usb-kbd (macOS swaps Ctrl/Cmd and fixes PrintScreen/Delete)
# VMM_SECTION: Common
# VMM_TICK: no
# VMM_DEPS: -
# VMM_SOURCE: hidkit
set -eu
TREE="${1:?usage: 0002-usb-kbdremap.sh TREE}"
SRC="${VMM_SOURCE_DIR:-}"
[ -d "$TREE/hw" ] || { echo "usb-kbdremap: $TREE is not a QEMU tree" >&2; exit 1; }
[ -x "$SRC/apply.sh" ] || { echo "usb-kbdremap: HIDKit source missing at ${SRC:-<unset>}" >&2; exit 1; }
"$SRC/apply.sh" "$TREE" keyboard-remap
