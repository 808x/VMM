#!/bin/bash
# VMM_PAGE: host
# VMM_FLAG: xml
# VMM_NAME: Render example domain XML
# VMM_VAR: emit_domains
# VMM_PHASE: post
# VMM_DESC: (Optional) Writes macos.xml, cachyos.xml and windows.xml to target/share/examples
set -eu
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../lib.sh"

root=$(vmm_root)
target=$(vmm_target)
render="$target/bin/vmm-define"

# Standalone calls may not have a target yet; seed it from the tree copies.
if [ -d "$root/share/examples" ]; then
    mkdir -p "$target/share/examples"
    cp -f "$root/share/examples/"*.xml.in "$target/share/examples/" \
        2>/dev/null || true
    if [ -f "$root/share/examples/profile.conf.in" ]; then
        cp -f "$root/share/examples/profile.conf.in" \
            "$target/share/examples/profile.conf.in"
    fi
fi

if [ ! -x "$render" ] && [ -f "$root/share/bin/vmm-define" ]; then
    mkdir -p "$target/bin"
    install -m 0755 "$root/share/bin/vmm-define" "$render" ||
        die "cannot install vmm-define"
fi
[ -x "$render" ] || die "vmm-define missing; cannot emit domain examples"

if [ ! -f "$target/profile.conf" ] &&
   [ -f "$target/share/examples/profile.conf.in" ]; then
    install -m 0644 "$target/share/examples/profile.conf.in" \
        "$target/profile.conf" || warn "cannot create $target/profile.conf"
fi
[ -f "$target/profile.conf" ] ||
    die "no profile at $target/profile.conf; run the installer first"

note "rendering domain examples from $target/profile.conf"
"$render" --profile "$target/profile.conf" --target "$target" \
    --write "$target/share/examples" ||
    warn "some domain examples failed to render"

grep -l '@[A-Z_][A-Z0-9_]*@' "$target/share/examples"/*.xml 2>/dev/null |
    while read -r tmpl; do warn "unsubstituted placeholders in $tmpl"; done
note "domain examples are under $target/share/examples; launch.sh defines them"
