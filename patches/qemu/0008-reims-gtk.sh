#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: reims-gtk
# VMM_NAME: Reims direct GTK display
# VMM_DESC: (Optional) Draws Reims GPU frames in GTK widget without EGL readback. Needs reims and Rust/cargo; turns on gtk-scanout automatically
# VMM_SECTION: macOS
# VMM_TICK: no
# VMM_DEPS: reims,gtk-scanout
# VMM_SOURCE: gtkkit
set -eu
TREE="${1:?usage: 0008-reims-gtk.sh TREE}"
SRC="${VMM_SOURCE_DIR:-}"
[ -d "$TREE/hw" ] || { echo "reims-gtk: $TREE is not a QEMU tree" >&2; exit 1; }
[ -x "$SRC/apply.sh" ] || { echo "reims-gtk: QEMU-GTKKit source missing at ${SRC:-<unset>}" >&2; exit 1; }
"$SRC/apply.sh" "$TREE" reims-gtk
