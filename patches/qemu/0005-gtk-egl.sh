#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: gtk-egl
# VMM_NAME: Stable GTK GL display
# VMM_DESC: (Recommended) Keeps GTK/EGL console stable, clears stuck GL states, skips hidden-window swaps and redraws upon focus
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
