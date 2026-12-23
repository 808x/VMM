#!/bin/bash
# VMM_PAGE: qemu
# VMM_FLAG: spice-gl
# VMM_NAME: SPICE with GL display
# VMM_DESC: (Recommended) Keeps SPICE channels working with GTK GL display. Channels include USB redirection, clipboard and guest agent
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
