#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: vmvga-gtk
# VMM_NAME: Windows host resolution + DXVK display
# VMM_DESC: (Optional) Adds host-driven Windows resolution and DXVK scanout with damage tracking; needs Rust/cargo and turns on gtk-scanout automatically
# VMM_SECTION: Windows
# VMM_TICK: no
# VMM_DEPS: vmvga,gtk-scanout
# VMM_SOURCE: gtkkit
set -eu
TREE="${1:?usage: 0010-vmvga-gtk.sh TREE}"
SRC="${VMM_SOURCE_DIR:-}"
[ -d "$TREE/hw" ] || { echo "vmvga-gtk: $TREE is not a QEMU tree" >&2; exit 1; }
[ -x "$SRC/apply.sh" ] || { echo "vmvga-gtk: QEMU-GTKKit source missing at ${SRC:-<unset>}" >&2; exit 1; }
"$SRC/apply.sh" "$TREE" vmvga-gtk
