#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: usb-trackpad
# VMM_NAME: USB trackpad + gestures
# VMM_DESC: (Recommended) Adds USB Precision/Apple trackpad from QEMU-HIDKit; supports multi-touch gestures, host touchpad input and visible guest cursor
# VMM_SECTION: Common
# VMM_TICK: yes
# VMM_DEPS: -
# VMM_SOURCE: hidkit
set -eu
TREE="${1:?usage: 0001-usb-trackpad.sh TREE}"
SRC="${VMM_SOURCE_DIR:-}"
[ -d "$TREE/hw" ] || { echo "usb-trackpad: $TREE is not a QEMU tree" >&2; exit 1; }
[ -x "$SRC/apply.sh" ] || { echo "usb-trackpad: HIDKit source missing at ${SRC:-<unset>}" >&2; exit 1; }
"$SRC/apply.sh" "$TREE" trackpad
