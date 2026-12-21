#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: gtk-scanout
# VMM_NAME: GTK Vulkan scanout presenter
# VMM_DESC: Present dma-buf scanouts directly in the GTK window and track their geometry for input
# VMM_SECTION: Common
# VMM_TICK: no
# VMM_DEPS: gtk-egl
# VMM_SOURCE: gtkkit
set -eu
TREE="${1:?usage: 0007-gtk-scanout.sh TREE}"
SRC="${VMM_SOURCE_DIR:-}"
[ -d "$TREE/hw" ] || { echo "gtk-scanout: $TREE is not a QEMU tree" >&2; exit 1; }
[ -x "$SRC/apply.sh" ] || { echo "gtk-scanout: QEMU-GTKKit source missing at ${SRC:-<unset>}" >&2; exit 1; }
"$SRC/apply.sh" "$TREE" gtk-scanout
