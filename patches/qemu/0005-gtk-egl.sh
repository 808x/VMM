#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: gtk-egl
# VMM_NAME: GTK EGL lifecycle and swap guards
# VMM_DESC: Force-clear stuck GL blocks, skip hidden-window swaps, re-blit on focus and allow a refresh-rate override
# VMM_SECTION: Common
# VMM_TICK: yes
# VMM_DEPS: -
# VMM_SOURCE: gtkkit
set -eu
TREE="${1:?usage: 0005-gtk-egl.sh TREE}"
SRC="${VMM_SOURCE_DIR:-}"
[ -d "$TREE/hw" ] || { echo "gtk-egl: $TREE is not a QEMU tree" >&2; exit 1; }
[ -x "$SRC/apply.sh" ] || { echo "gtk-egl: QEMU-GTKKit source missing at ${SRC:-<unset>}" >&2; exit 1; }
"$SRC/apply.sh" "$TREE" gtk-egl
