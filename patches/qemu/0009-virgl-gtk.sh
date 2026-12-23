#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: virgl-gtk
# VMM_NAME: Linux direct GTK display
# VMM_DESC: (Optional) Draws virtio-vga-gl/Venus blob scanout directly in GTK window without EGL readback; needs Rust/cargo and turns on gtk-scanout automatically
# VMM_SECTION: Linux
# VMM_TICK: no
# VMM_DEPS: gtk-scanout
# VMM_SOURCE: gtkkit
set -eu
TREE="${1:?usage: 0009-virgl-gtk.sh TREE}"
SRC="${VMM_SOURCE_DIR:-}"
[ -d "$TREE/hw" ] || { echo "virgl-gtk: $TREE is not a QEMU tree" >&2; exit 1; }
[ -x "$SRC/apply.sh" ] || { echo "virgl-gtk: QEMU-GTKKit source missing at ${SRC:-<unset>}" >&2; exit 1; }
"$SRC/apply.sh" "$TREE" virgl-gtk
