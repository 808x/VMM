#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: spice-gl
# VMM_NAME: SPICE alongside a GL console
# VMM_DESC: Keep SPICE channels usable while a GL console is active
# VMM_SECTION: Common
# VMM_TICK: yes
# VMM_DEPS: -
# VMM_SOURCE: gtkkit
set -eu
TREE="${1:?usage: 0006-spice-gl.sh TREE}"
SRC="${VMM_SOURCE_DIR:-}"
[ -d "$TREE/hw" ] || { echo "spice-gl: $TREE is not a QEMU tree" >&2; exit 1; }
[ -x "$SRC/apply.sh" ] || { echo "spice-gl: QEMU-GTKKit source missing at ${SRC:-<unset>}" >&2; exit 1; }
"$SRC/apply.sh" "$TREE" spice-gl
