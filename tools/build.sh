#!/bin/bash
# VMM engine tool: engines, build modes, patch discovery, patch application
# and the actual builds.  install.sh is the only caller and is the only file
# that knows about hosts, prefixes, launchers and the TUI; this file knows
# nothing about any of that.
#
# Queries (read-only, no side effects):
#   tools/build.sh --list-engines
#       CLI_PREFIX|ENGINE|VAR
#   tools/build.sh --list-builds ENGINE
#       MODE|LABEL|DESCRIPTION|PATHKIND      (PATHKIND: -, path, path2)
#   tools/build.sh --list-patches ENGINE
#       FLAG|NAME|DESC|DEPS|TICK|RELATIVE_PATH
#   tools/build.sh --list-units
#       KIND|PAGE|FLAG|NAME|DESC|DEPS|PATH|TICK|POST|SUDO
#   tools/build.sh --resolve-units PAGE FLAGS       (full closure, page:flag)
#   tools/build.sh --query FIELD ENGINE FLAG[,FLAG...]
#       FIELD: path|name|desc|deps|tick
#
# Actions:
#   tools/build.sh build ENGINE --patch=FLAG[,FLAG...]
#   tools/build.sh dxvk                 (prints the tarball path)
#   tools/build.sh reims-vendored       (prints the tarball path)
#
# Environment (exported by install.sh):
#   VMM_SRC      source cache root
#   VMM_BUILD    build output root
#   VMM_PREFIX   install prefix
#   VMM_JOBS     parallel jobs
#   VMM_CFLAGS, VMM_CXXFLAGS
#   VMM_OFFLINE  1 = never touch the network
# Optional overrides (derived from upstreams.conf otherwise):
#   VMM_QEMU_SRC VMM_VM_SRC VMM_VIRGL_SRC VMM_EDK2_SRC VMM_OVMF_OUT
#   VMM_DXVK_SRC VMM_DXVK_LOCK VMM_DXVK_URL VMM_DXVK_TARBALL
#
# Patch metadata lives in the leading comment block of each file under
# patches/<engine>/.  Recognised keys:
#   VMM_FLAG    required, the value passed on --patch=
#   VMM_NAME    required, TUI label
#   VMM_DESC    TUI description
#   VMM_DEPS    comma separated dependencies ("-" for none).  A bare flag
#             means the same page; page:flag names any other unit.  deps are
#             layered by share/units/deps.conf so patch files stay untouched.
#   VMM_TICK    yes = ticked by default
#   VMM_SOURCE  upstreams.conf key to check out before running a .sh
#   VMM_INSTALL SRC:DEST — extra file to install after a virt-manager build
#
# One unit record describes every build input:
#   KIND|PAGE|FLAG|NAME|DESC|DEPS|PATH|TICK|POST|SUDO
# Existing kinds are patch and tool; artifact (share/artifacts/*.art) and
# source (share/sources/*.src) add vendored tarballs and upstream checkouts.
# VMM_INSTALL header lines are surfaced as install units.  unit_resolve walks
# the whole graph; unit_run dispatches by kind.  Cross-page patch units are
# never applied to the tree of the page that pulled them in.
#
# Artifact headers (share/artifacts/<name>.art):
#   VMM_PAGE    unit page (vendor)
#   VMM_FLAG    artifact name for --list-units
#   VMM_NAME    human label
#   VMM_DESC    human description
#   VMM_DEPS    optional comma separated page:flag metadata dependencies
#   VMM_OUT     repo-relative artifact path; @VERSION@ is a version placeholder
#   VMM_CACHE   path = versioned filename is the key; hash = <file>.md5 sidecar
#   VMM_KEY     default cache key ("patchset:page:flags" resolves a patch hash)
#   VMM_SOURCE  upstreams.conf key the build step uses
#   VMM_CMD     build function run only when the artifact is stale
#   VMM_ROM     ROM copied by the reims artifact (shared with QEMU staging)
#
# Source headers (share/sources/<key>.src) use VMM_PAGE, VMM_FLAG, VMM_NAME,
# VMM_DESC, VMM_SOURCE (upstreams.conf key) and VMM_MODE (overlay or artifact).
set -eu

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
CONF="$SELF_DIR/upstreams.conf"
PATCH_ROOT="$ROOT/patches"
TOOL_ROOT="$ROOT/tools"
ARTIFACT_ROOT="$ROOT/share/artifacts"
SOURCE_ROOT="$ROOT/share/sources"
UNIT_ROOT="$ROOT/share/units"
[ -f "$SELF_DIR/lib.sh" ] && . "$SELF_DIR/lib.sh"

# Link targets per engine.  Only OVMF has a second (CODE + VARS) pair.
declare -A ENG_LINK_TAG1=([qemu]=QEMU [ovmf]=CODE [virt-manager]=virt-manager)
declare -A ENG_LINK_TAG2=([ovmf]=VARS)

OVMF_CODE_PATHS=(
    "/usr/share/OVMF/OVMF_CODE_4M.fd"
    "/usr/share/ovmf/OVMF_CODE_4M.fd"
    "/usr/share/edk2/ovmf/OVMF_CODE.fd"
    "/usr/share/edk2/x64/OVMF_CODE.4m.fd"
    "/usr/share/ovmf/x64/OVMF_CODE.4m.fd"
)
OVMF_VARS_PATHS=(
    "/usr/share/OVMF/OVMF_VARS_4M.fd"
    "/usr/share/ovmf/OVMF_VARS_4M.fd"
    "/usr/share/edk2/ovmf/OVMF_VARS.fd"
    "/usr/share/edk2/x64/OVMF_VARS.4m.fd"
    "/usr/share/ovmf/x64/OVMF_VARS.4m.fd"
)

# ---------------------------------------------------------------- metadata

# Print every value of KEY from the leading comment block of FILE.
patch_list_field() {
    local file="$1" key="$2" line val
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in
            "# $key:"*) val="${line#*"$key":}"; printf '%s\n' "${val# }" ;;
            "#"*|"") ;;
            *) return 0 ;;
        esac
    done < "$file"
    return 0
}

# Artifacts use the same leading-comment headers as patches/tools, so one
# field reader serves all three.  VMM_OUT/VMM_ROM are repo-relative paths.
artifact_field() {
    local name="${1:-}" key="${2:-}" file="$ARTIFACT_ROOT/$1.art"
    [ -f "$file" ] || die "unknown artifact '$name'"
    header_field "$file" "$key"
}

artifact_path() {
    local path="$1"
    case "$path" in
        /*) printf '%s\n' "$path" ;;
        *)  printf '%s\n' "$ROOT/$path" ;;
    esac
}

artifact_out() {
    local out version="${2:-}"
    out=$(artifact_field "$1" VMM_OUT)
    [ -n "$out" ] || die "$1: VMM_OUT is required"
    out="${out//@VERSION@/$version}"
    artifact_path "$out"
}

artifact_rom() {
    local rom
    rom=$(artifact_field "$1" VMM_ROM)
    [ -n "$rom" ] || die "$1: VMM_ROM is required"
    artifact_path "$rom"
}

# A key may be a literal, or "patchset:PAGE:FLAGS" for a hash of resolved
# patches.  Callers with runtime-derived keys (lock overrides, custom patch
# lists) pass the key explicitly to vendor_artifact instead.
artifact_key() {
    local spec="$2" rest eng flags
    local -a rflags=()
    local g
    case "$spec" in
        patchset:*)
            rest="${spec#patchset:}"
            eng="${rest%%:*}"
            flags="${rest#*:}"
            [ "$flags" = "$rest" ] && flags="fifo-virtio"
            while IFS= read -r g; do
                [ -n "$g" ] && rflags+=("$g")
            done < <(patch_resolve "$eng" "$flags")
            patchset_hash "$eng" "${rflags[@]}"
            ;;
        *) printf '%s\n' "$spec" ;;
    esac
}

# Artifact units are a separate view: --list feeds the TUI, which must not
# see vendor artifacts as selectable engine patches; --list-units shows them.
artifact_scan() {
    local f flag name desc hpage deps rel
    [ -d "$ARTIFACT_ROOT" ] || return 0
    while IFS= read -r f; do
        flag=$(header_field "$f" VMM_FLAG)
        name=$(header_field "$f" VMM_NAME)
        desc=$(header_field "$f" VMM_DESC)
        [ -n "$flag" ] && [ -n "$name" ] && [ -n "$desc" ] || continue
        hpage=$(header_field "$f" VMM_PAGE)
        [ -n "$hpage" ] || die "$f: VMM_PAGE is required"
        deps=$(header_field "$f" VMM_DEPS)
        [ "$deps" = "-" ] && deps=""
        rel="${f#"$ROOT"/}"
        unit_emit artifact "$hpage" "$flag" "$name" "$desc" "$deps" \
            "$rel" no no no
    done < <(find "$ARTIFACT_ROOT" -maxdepth 1 -name '*.art' -print |
        LC_ALL=C sort)
}

source_field() {
    local name="${1:-}" key="${2:-}" file="$SOURCE_ROOT/$1.src"
    [ -f "$file" ] || die "unknown source '$name'"
    header_field "$file" "$key"
}

source_scan() {
    local f flag name desc hpage deps rel
    [ -d "$SOURCE_ROOT" ] || return 0
    while IFS= read -r f; do
        flag=$(header_field "$f" VMM_FLAG)
        name=$(header_field "$f" VMM_NAME)
        desc=$(header_field "$f" VMM_DESC)
        [ -n "$flag" ] && [ -n "$name" ] && [ -n "$desc" ] || continue
        hpage=$(header_field "$f" VMM_PAGE)
        [ -n "$hpage" ] || hpage=source
        deps=$(header_field "$f" VMM_DEPS)
        [ "$deps" = "-" ] && deps=""
        rel="${f#"$ROOT"/}"
        unit_emit source "$hpage" "$flag" "$name" "$desc" "$deps" \
            "$rel" no no no
    done < <(find "$SOURCE_ROOT" -maxdepth 1 -name '*.src' -print |
        LC_ALL=C sort)
}

# VMM_INSTALL header lines become install units.  Their flags are suffixed so
# an install unit never shadows the patch unit that declares it.
install_scan() {
    local f page flag line src dest rel
    [ -d "$PATCH_ROOT" ] || return 0
    while IFS= read -r f; do
        page="${f#"$PATCH_ROOT"/}"; page="${page%%/*}"
        flag=$(header_field "$f" VMM_FLAG)
        [ -n "$flag" ] || continue
        rel="${f#"$ROOT"/}"
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            src="${line%%:*}"; dest="${line#*:}"
            [ -n "$dest" ] || continue
            # The patch -> install edge lives in share/units/deps.conf; no
            # reverse edge here, or the resolver would see a cycle.
            unit_emit install "$page" "$flag-install" "Install $src" \
                "Extra module $src for $flag" "" \
                "${rel%/*}/$src" no no no
        done < <(patch_list_field "$f" VMM_INSTALL)
    done < <(find "$PATCH_ROOT" -mindepth 2 -maxdepth 2 -type f \
        \( -name '*.patch' -o -name '*.sh' \) -print | LC_ALL=C sort)
}

# Extra deps live outside patch files so their contents stay byte-for-byte
# unchanged.  Lines are "page:flag|dep,dep,..."; "#" starts a comment.
unit_deps_overlay() {
    local file="$UNIT_ROOT/deps.conf" line key
    [ -f "$file" ] || return 0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in ''|'#'*) continue ;; esac
        key="${line%%|*}"
        [ "$key" = "$1:$2" ] || continue
        printf '%s\n' "${line#*|}"
        return 0
    done < "$file"
}

# ---------------------------------------------------------------- units

# The record shared by patches, tools and build modes:
#   KIND|PAGE|FLAG|NAME|DESC|DEPS|PATH|TICK|POST|SUDO
# Strings first, booleans last, SUDO last so every row ends in a fixed word.
# KIND and PATH are derived; the rest come from the leading header block.

unit_emit() {
    local kind="$1" page="$2" flag="$3" name="$4" desc="$5"
    local deps="$6" path="$7" tick="$8" post="$9" sudo="${10}"
    local f
    for f in "$kind" "$page" "$flag" "$name" "$desc" "$deps" "$path" \
             "$tick" "$post" "$sudo"; do
        case "$f" in *"|"*) die "record field contains '|': $f" ;; esac
    done
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$kind" "$page" "$flag" "$name" "$desc" "$deps" "$path" \
        "$tick" "$post" "$sudo"
}

unit_bool() {
    case "${2:-}" in
        "") printf '%s' "$1" ;;
        yes|no) printf '%s' "$2" ;;
        *) die "${3:-metadata}: expected yes or no, got '$2'" ;;
    esac
}

# Emit one page of file-backed units.  ROOT is patches/ or tools/.
unit_scan_page() {
    local kind="$1" page="$2" root="$3"
    local dir="$root/$page" f flag name desc hpage deps tick post sudo rel
    local -A seen=()
    [ -n "$page" ] || die "unit_scan_page: empty page"
    [ -d "$dir" ] || return 0
    while IFS= read -r f; do
        flag=$(header_field "$f" VMM_FLAG)
        name=$(header_field "$f" VMM_NAME)
        desc=$(header_field "$f" VMM_DESC)
        # A file missing the mandatory fields is skipped, not fatal.
        [ -n "$flag" ] && [ -n "$name" ] && [ -n "$desc" ] || continue
        hpage=$(header_field "$f" VMM_PAGE)
        rel="${f#"$ROOT"/}"
        [ -n "$hpage" ] || die "$rel: VMM_PAGE is required"
        [ "$hpage" = "$page" ] ||
            die "$rel: VMM_PAGE '$hpage' does not match directory '$page'"
        [ -n "${seen[$flag]:-}" ] &&
            die "duplicate $kind flag '$flag' in $page (${seen[$flag]} and $rel)"
        seen[$flag]="$rel"
        deps=""; post=no; sudo=no
        [ "$kind" = patch ] && {
            deps=$(header_field "$f" VMM_DEPS)
            [ "$deps" = "-" ] && deps=""
        }
        tick=$(unit_bool no "$(header_field "$f" VMM_TICK)" "$rel")
        if [ "$kind" = tool ]; then
            post=$(unit_bool yes "$(header_field "$f" VMM_POST)" "$rel")
            sudo=$(unit_bool no "$(header_field "$f" VMM_SUDO)" "$rel")
        fi
        unit_emit "$kind" "$page" "$flag" "$name" "$desc" \
            "$deps" "$rel" "$tick" "$post" "$sudo"
    done < <(find "$dir" -maxdepth 1 -type f \
        \( -name '*.patch' -o -name '*.sh' \) -print | LC_ALL=C sort)
}

# One scanner per kind; page filtering happens in unit_row.  --list keeps the
# old patch/tool view because install.sh consumes it as a selectable menu.
unit_scan_kind() {
    local kind="$1" page="$2" root="$PATCH_ROOT" out
    [ "$kind" = tool ] && root="$TOOL_ROOT"
    case "$kind" in
        patch|tool) unit_scan_page "$kind" "$page" "$root" ;;
        artifact)   artifact_scan ;;
        source)     source_scan ;;
        install)    install_scan ;;
        *)          die "unknown unit kind '$kind'" ;;
    esac
}

# Link targets are engine data, resolved here so the UI never names a tag.
ovmf_find_code() {
    local f
    for f in "${OVMF_CODE_PATHS[@]}"; do
        [ -f "$f" ] && { printf '%s' "$f"; return 0; }
    done
}

ovmf_find_vars() {
    local f
    for f in "${OVMF_VARS_PATHS[@]}"; do
        [ -f "$f" ] && { printf '%s' "$f"; return 0; }
    done
}

link_default() {
    case "$1:${2:-1}" in
        qemu:1) command -v qemu-system-x86_64 2>/dev/null || true ;;
        virt-manager:1) command -v virt-manager 2>/dev/null || true ;;
        ovmf:1) ovmf_find_code ;;
        ovmf:2) ovmf_find_vars ;;
    esac
}

# TAG=value;TAG=value for a mode, or empty when it takes no input.
bin_inputs() {
    local page="$1" pathkind="$2" out tag
    case "$pathkind" in
        -|"") printf ''; return 0 ;;
        path|path2) ;;
        *) die "$page: unknown path kind '$pathkind'" ;;
    esac
    tag=${ENG_LINK_TAG1[$page]:-}
    [ -n "$tag" ] || die "$page: no link tag declared"
    out="$tag=$(link_default "$page" 1)"
    if [ "$pathkind" = path2 ]; then
        tag=${ENG_LINK_TAG2[$page]:-}
        [ -n "$tag" ] || die "$page: no second link tag declared"
        out="$out;$tag=$(link_default "$page" 2)"
    fi
    printf '%s' "$out"
}

bin_scan() {
    local page="$1" flag name desc pathkind
    [ -n "$page" ] || die "bin_scan: empty page"
    while IFS='|' read -r flag name desc pathkind; do
        [ -n "$flag" ] || continue
        unit_emit bin "$page" "$flag" "$name" "$desc" "" \
            "$(bin_inputs "$page" "$pathkind")" no no no
    done < <(list_builds "$page")
}

# Every unit, grouped by page: engine bins then patches, then host, then after.
unit_list() {
    local cli page var
    while IFS='|' read -r cli page var; do
        [ -n "$page" ] || continue
        bin_scan "$page"
        unit_scan_page patch "$page" "$PATCH_ROOT"
    done < <(list_engines)
    unit_scan_page tool host "$TOOL_ROOT"
    unit_scan_page tool after "$TOOL_ROOT"
}

# ---------------------------------------------------------------- compat views

patch_scan() {
    local eng="${1:-}" out kind page flag name desc deps path tick post sudo
    [ -n "$eng" ] || die "--list-patches needs an engine"
    out=$(unit_scan_page patch "$eng" "$PATCH_ROOT") || exit 1
    [ -n "$out" ] || return 0
    while IFS='|' read -r kind page flag name desc deps path tick post sudo; do
        [ -n "$kind" ] || continue
        printf '%s|%s|%s|%s|%s|%s\n' \
            "$flag" "$name" "$desc" "${deps:--}" "$tick" "$path"
    done <<< "$out"
}

# One field lookup for any record kind/page/flag.  The scanners are the only
# place that knows where a kind's metadata lives; deps_abs canonicalises bare
# flags to page:flag without changing what --list-patches prints.
unit_row() {
    local kind="$1" page="$2" want="$3" field="$4"
    local out k pg flag name desc deps path tick post sudo
    local oldifs d
    out=$(unit_scan_kind "$kind" "$page") || exit 1
    [ -n "$out" ] || return 0
    while IFS='|' read -r k pg flag name desc deps path tick post sudo; do
        [ "$pg" = "$page" ] && [ "$flag" = "$want" ] || continue
        case "$field" in
            deps_abs)
                oldifs="$IFS"; IFS=','
                for d in $deps; do
                    [ -n "$d" ] || continue
                    case "$d" in
                        *:*) printf '%s\n' "$d" ;;
                        *)   printf '%s:%s\n' "$pg" "$d" ;;
                    esac
                done
                IFS="$oldifs"
                ;;
            kind|page|flag|name|desc|deps|path|tick|post|sudo)
                printf '%s\n' "${!field}" ;;
            *) die "unknown record field '$field'" ;;
        esac
        return 0
    done <<< "$out"
    return 0
}

unit_kind() {
    local page="$1" flag="$2" k out
    for k in patch artifact source install tool; do
        out=$(unit_row "$k" "$page" "$flag" kind) || exit 1
        [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
    done
}

# Full dependency list in page:flag form: header deps plus the overlay in
# share/units/deps.conf.  Patch files themselves are never rewritten.
unit_deps() {
    local page="$1" flag="$2" kind raw extra list d oldifs="$IFS"
    kind=$(unit_kind "$page" "$flag")
    [ -n "$kind" ] || return 0
    raw=$(unit_row "$kind" "$page" "$flag" deps_abs)
    extra=$(unit_deps_overlay "$page" "$flag")
    list="${raw//$'\n'/,},${extra}"
    IFS=','
    for d in $list; do
        [ -n "$d" ] || continue
        case "$d" in
            *:*) printf '%s\n' "$d" ;;
            *)   printf '%s:%s\n' "$page" "$d" ;;
        esac
    done
    IFS="$oldifs"
}

patch_rel()  { unit_row patch "${1:-}" "${2:-}" path; }

# New files owned by a patch live in <patchdir>/modules/<stem>/<tree path>,
# or wherever the patch's VMM_MODULES header points.
patch_modules_dir() {
    local rel="$1" hdr stem
    hdr=$(header_field "$ROOT/$rel" VMM_MODULES 2>/dev/null || true)
    if [ -n "$hdr" ]; then
        printf '%s\n' "$hdr"
        return
    fi
    stem=$(basename "$rel"); stem="${stem%.patch}"
    printf '%s/modules/%s\n' "$(dirname "$rel")" "$stem"
}

# The full graph: one unit per line, page:flag, dependencies first.  Cross-page
# patch units appear here (e.g. reims:gtk-reims under vendor:reims) but the
# executor never applies them to the tree of the page that pulled them in.
unit_resolve() {
    local ctx="${1:-}"; shift || true
    local -A queued=() emitted=()
    local -a queue=() out=()
    local id page flag kind dep deppage depflag depkind oldifs x i=0 steps=0
    for x in "$@"; do
        oldifs="$IFS"; IFS=','
        for id in $x; do
            [ -n "$id" ] || continue
            case "$id" in *:*) ;; *) id="$ctx:$id" ;; esac
            [ -n "${queued[$id]:-}" ] && continue
            queue+=("$id"); queued[$id]=1
        done
        IFS="$oldifs"
    done
    while [ "$i" -lt "${#queue[@]}" ]; do
        id="${queue[$i]}"; i=$((i + 1))
        steps=$((steps + 1))
        [ "$steps" -gt 512 ] && die "dependency cycle near '$id'"
        [ -n "${emitted[$id]:-}" ] && continue
        page="${id%%:*}"; flag="${id#*:}"
        kind=$(unit_kind "$page" "$flag")
        [ -n "$kind" ] || die "unknown unit '$id'"
        local ready=1
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            case "$dep" in
                *:*) deppage="${dep%%:*}"; depflag="${dep#*:}" ;;
                *)   deppage="$page"; depflag="$dep" ;;
            esac
            depkind=$(unit_kind "$deppage" "$depflag")
            [ -n "$depkind" ] ||
                die "$id: unknown dependency $deppage:$depflag"
            dep="$deppage:$depflag"
            [ -n "${emitted[$dep]:-}" ] || ready=0
            if [ -z "${queued[$dep]:-}" ]; then
                queue+=("$dep"); queued[$dep]=1
            fi
        done < <(unit_deps "$page" "$flag")
        if [ "$ready" = 0 ]; then
            queue+=("$id")
            continue
        fi
        emitted[$id]=1
        out+=("$id")
    done
    [ "${#out[@]}" -gt 0 ] && printf '%s\n' "${out[@]}"
}

# Compatibility view used by patch_apply, patchset_hash, patch_install_extra
# and the build stamp: only same-page patch flags, in resolved order.  The
# wider graph above never leaks artifact/source/other-page units into them.
patch_resolve() {
    local eng="${1:-}"; shift || true
    local id page flag kind g x oldifs
    for x in "$@"; do
        oldifs="$IFS"; IFS=','
        for g in $x; do
            [ -n "$g" ] || continue
            [ -n "$(patch_rel "$eng" "$g")" ] ||
                die "unknown $eng patch flag '$g'"
        done
        IFS="$oldifs"
    done
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        page="${id%%:*}"; flag="${id#*:}"
        [ "$page" = "$eng" ] || continue
        kind=$(unit_kind "$page" "$flag")
        [ "$kind" = patch ] && printf '%s\n' "$flag"
    done < <(unit_resolve "$eng" "$@")
}

# ---------------------------------------------------------------- sources

# Check out the upstreams.conf entry KEY under $VMM_SRC and print its path.
source_checkout() {
    local key="${1:-}" url lock dir want
    : "${VMM_SRC:?VMM_SRC is not set}"
    url=$(conf_get "$key" url)
    lock=$(conf_get "$key" lock)
    [ -n "$url" ] && [ -n "$lock" ] ||
        die "upstreams.conf [$key] needs both url and lock"
    dir="$VMM_SRC/$key"
    want="$lock+overlay"
    if [ -f "$dir/.vmm-ref" ] && [ "$(cat "$dir/.vmm-ref")" = "$want" ] &&
       [ -d "$dir/.git" ]; then
        printf '%s\n' "$dir"
        return 0
    fi
    [ "${VMM_OFFLINE:-0}" = 1 ] &&
        die "$key source missing at $dir (offline)"
    rm -rf "$dir"
    mkdir -p "$VMM_SRC"
    printf -- "-- fetch %s (%s)\n" "$key" "$lock" >&2
    git clone --quiet "$url" "$dir" || die "clone failed: $url"
    git -C "$dir" checkout --quiet "$lock" ||
        git -C "$dir" checkout --quiet "$(conf_get "$key" lock_commit 2>/dev/null || true)" ||
        git -C "$dir" checkout --quiet "v$lock" ||
        die "$key: no ref $lock (use --update)"
    printf '%s\n' "$want" > "$dir/.vmm-ref"
    printf '%s\n' "$dir"
}

# Make sure an engine's source tree exists: restore it from the cached
# upstream tarball, or fall back to a checkout.  After a clean-sources run
# this is the only thing standing between a build and a missing tree.
source_ensure() {
    local eng="$1" tree="$2" lock lock_file file tar
    [ -d "$tree" ] && return 0
    lock=$(conf_get "$eng" lock 2>/dev/null || true)
    [ -n "$lock" ] || return 0
    lock_file=$(conf_get "$eng" lock_file 2>/dev/null || true)
    [ -n "$lock_file" ] || {
        file=$(conf_get "$eng" file 2>/dev/null || true)
        [ -n "$file" ] && lock_file=$(basename "$file")
    }
    [ -n "$lock_file" ] || lock_file="$lock.tar.gz"
    tar="$VMM_BUILD/downloads/$lock_file"
    if [ -f "$tar" ]; then
        note "$eng: restoring source from $lock_file"
        mkdir -p "$tree"
        tar xf "$tar" -C "$tree" --strip-components=1
        git init -q "$tree"
        return 0
    fi
    local got
    got=$(source_checkout "$eng") || return 0
    if [ "$got" != "$tree" ]; then
        rm -rf "$tree"
        ln -s "$got" "$tree" ||
            die "$eng: cannot link $tree to $got"
    fi
}

# Restore TREE to the engine's pristine upstream before patching.  A stamp
# mismatch means the tree may be half-patched; reapplying on top of that is
# what produces fuzz and .rej files.  The source tarball is the canonical
# starting point, so this works without network access.
source_reset() {
    local eng="$1" tree="$2" lock lock_file tar
    lock=$(conf_get "$eng" lock 2>/dev/null || true)
    [ -n "$lock" ] || return 0
    lock_file=$(conf_get "$eng" lock_file 2>/dev/null || true)
    [ -n "$lock_file" ] || lock_file="$lock.tar.gz"
    tar="$VMM_BUILD/downloads/$lock_file"
    [ -f "$tar" ] || return 0
    note "$eng: resetting source from $lock_file"
    rm -rf "$tree"
    mkdir -p "$tree"
    tar xf "$tar" -C "$tree" --strip-components=1
    git init -q "$tree"
}

# ---------------------------------------------------------------- patches

# A vendored artifact's cache key lives in a sibling <file>.md5.  Any artifact
# can use this; the name says what it belongs to, no per-artifact scheme.
vendor_cache_ok() {
    local file="$1" want="$2"
    [ -f "$file" ] && [ -f "$file.md5" ] && [ "$(cat "$file.md5")" = "$want" ]
}

vendor_cache_mark() {
    local file="$1" want="$2"
    mkdir -p "$(dirname "$file")"
    printf '%s\n' "$want" > "$file.md5"
}

# Build/fetch the artifact declared in share/artifacts/<name>.art and print
# its path.  OUT and KEY default to VMM_OUT/VMM_KEY in the header; callers
# with runtime-derived values (version overrides, custom patch lists) pass
# them explicitly.  Only a stale artifact runs VMM_CMD.  Hash-cached artifacts
# use the <file>.md5 sidecar; path-cached ones are keyed by their versioned
# filename and keep the historic no-sidecar behaviour.
vendor_artifact() {
    local name="${1:-}" out="${2:-}" key="${3:-}" cmd cache
    cmd=$(artifact_field "$name" VMM_CMD)
    [ -n "$cmd" ] || die "$name: VMM_CMD is required"
    declare -F "$cmd" >/dev/null || die "$name: no build function '$cmd'"
    [ -n "$out" ] || out=$(artifact_out "$name")
    [ -n "$key" ] ||
        key=$(artifact_key "$name" "$(artifact_field "$name" VMM_KEY)")
    cache=$(artifact_field "$name" VMM_CACHE)
    case "${cache:-path}" in
        path)
            if [ -f "$out" ]; then printf '%s\n' "$out"; return 0; fi
            ;;
        hash)
            if vendor_cache_ok "$out" "$key"; then
                printf '%s\n' "$out"
                return 0
            fi
            ;;
        *) die "$name: unknown VMM_CACHE '$cache'" ;;
    esac
    VMM_ARTIFACT="$name" VMM_ARTIFACT_OUT="$out" VMM_ARTIFACT_KEY="$key" \
        "$cmd" || die "$name: build step '$cmd' failed"
    [ -f "$out" ] || die "$name: build step did not produce $out"
    [ "${cache:-path}" = hash ] && vendor_cache_mark "$out" "$key"
    printf '%s\n' "$out"
}

# Hash a resolved patch set: the same key for a tree stamp or a vendor cache.
patchset_hash() {
    local eng="$1"; shift
    local g rel moddir
    for g in "$@"; do
        rel=$(patch_rel "$eng" "$g") || die "$eng/$g: unknown patch"
        printf '%s %s\n' "$g" "$(md5sum "$ROOT/$rel" | cut -d" " -f1)"
        moddir="$ROOT/$(patch_modules_dir "$rel")"
        if [ -d "$moddir" ]; then
            ( cd "$moddir" && find . -type f -print0 | LC_ALL=C sort -z |
                xargs -0 -r md5sum )
        fi
    done | LC_ALL=C sort | md5sum | cut -d" " -f1
}

patch_already_applied() {
    local tree="$1" file="$2"
    # Both checks must run with the patched tree as cwd.  git apply cannot
    # read the context-style hunks used by several of our patches, so the
    # patch(1) reverse dry-run is the authoritative check for those.
    ( cd "$tree" && git apply --reverse --check "$file" ) >/dev/null 2>&1 && return 0
    ( cd "$tree" && sed '/^--- a\//,$!d' "$file" |
        patch -p1 -R --dry-run --forward ) >/dev/null 2>&1
}

patch_apply_file() {
    local tree="$1" file="$2" newfile
    # A previous run's new files are untracked, so checkout does not remove them.
    if [ -d "$tree/.git" ]; then
        while IFS= read -r newfile; do
            [ -n "$newfile" ] || continue
            if ! git -C "$tree" ls-files --error-unmatch "$newfile" >/dev/null 2>&1; then
                rm -f "$tree/$newfile"
            fi
        done < <(awk '/^--- \/dev\/null/{getline; sub(/^\+\+\+ b\//, ""); print}' "$file")
    fi
    # git apply ignores the VMM_* metadata lines; patch(1) needs them removed.
    ( cd "$tree" && git apply --whitespace=nowarn "$file" ) 2>/dev/null ||
        ( cd "$tree" && sed '/^--- a\//,$!d' "$file" | patch -p1 --forward )
}

# Apply every patch flag in FLAGS (plus dependencies) to TREE.
patch_apply() {
    local eng="${1:-}" tree="${2:-}"; shift 2 || true
    local -a flags=()
    local g rel file skey src moddir
    while IFS= read -r g; do
        [ -n "$g" ] && flags+=("$g")
    done < <(patch_resolve "$eng" "$@")
    [ "${#flags[@]}" -gt 0 ] || return 0

    # The NNNN- filename prefix encodes layering. Dependency resolution can
    # emit a dep-free patch before the overlay it extends, so apply in
    # filename order instead. VMM_DEPS still controls which units are selected.
    local -A byname=()
    local -a ordered=()
    local name
    for g in "${flags[@]}"; do
        byname["$(basename "$(patch_rel "$eng" "$g")")"]="$g"
    done
    while IFS= read -r name; do
        [ -n "$name" ] && ordered+=("${byname[$name]}")
    done < <(printf '%s\n' "${!byname[@]}" | LC_ALL=C sort)
    flags=("${ordered[@]}")

    local stamp="$tree/.vmm-patched" wanted
    wanted=$(patchset_hash "$eng" "${flags[@]}")
    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$wanted" ]; then
        note "$eng patches already applied"
        return 0
    fi
    # The reims tree is reset by do_reims_vendored(); other engines come
    # from their pristine tarball so a half-patched tree cannot be reused.
    [ "$eng" = reims ] || source_reset "$eng" "$tree"
    for g in "${flags[@]}"; do
        rel=$(patch_rel "$eng" "$g")
        file="$ROOT/$rel"
        [ -f "$file" ] || die "$eng/$g: missing $rel"
        case "$file" in
            *.patch)
                if patch_already_applied "$tree" "$file"; then
                    note "$eng/$g already applied"
                else
                    patch_apply_file "$tree" "$file" ||
                        die "$eng/$g: failed to apply $rel"
                    note "applied $eng/$g"
                fi
                moddir="$ROOT/$(patch_modules_dir "$rel")"
                if [ -d "$moddir" ]; then
                    cp -a "$moddir/." "$tree/"
                    note "installed $(basename "$moddir") modules"
                fi
                ;;
            *.sh)
                skey=$(header_field "$file" VMM_SOURCE)
                src=""
                if [ -n "$skey" ]; then
                    src=$(source_checkout "$skey")
                fi
                VMM_ENGINE="$eng" VMM_FLAG="$g" VMM_SRC="$tree" \
                VMM_BUILD="${VMM_BUILD:-}" VMM_SOURCE_DIR="$src" \
                    bash "$file" "$tree" || die "$eng/$g: script failed"
                note "applied $eng/$g"
                ;;
            *) die "$eng/$g: unknown patch file type: $rel" ;;
        esac
    done
    printf '%s\n' "$wanted" > "$stamp"
}

# Install files declared with VMM_INSTALL after a virt-manager build.
patch_install_extra() {
    local eng="${1:-}"; shift || true
    local -a flags=()
    local g rel file line src dest destroot
    destroot="${VMM_PREFIX:?}/share/virt-manager"
    local -A installed=()
    while IFS= read -r g; do
        [ -n "$g" ] && flags+=("$g")
    done < <(patch_resolve "$eng" "$@")
    for g in "${flags[@]}"; do
        rel=$(patch_rel "$eng" "$g")
        file="$ROOT/$rel"
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            src="${line%%:*}"
            dest="${line#*:}"
            # Two patches can ship the same helper module.
            [ -n "${installed["$src|$dest"]:-}" ] && continue
            installed["$src|$dest"]=1
            [ -d "$destroot/$dest" ] ||
                die "missing install directory: $destroot/$dest"
            install -m 0644 "$(dirname "$file")/$src" "$destroot/$dest/" ||
                die "$eng/$g: cannot install $src into $dest"
            note "installed $src -> $dest"
        done < <(patch_list_field "$file" VMM_INSTALL)
    done
}

# ---------------------------------------------------------------- dispatcher

# Artifact units keep their own entry point so the existing environment
# overrides (VMM_DXVK_TARBALL, VMM_REIMS_TARBALL, ...) stay in one place.
artifact_run() {
    local name="$1" run
    run=$(artifact_field "$name" VMM_RUN)
    [ -n "$run" ] || run=vendor_artifact
    declare -F "$run" >/dev/null || die "$name: no runner '$run'"
    "$run"
}

source_unit_checkout() {
    local flag="$1" mode key tree
    mode=$(source_field "$flag" VMM_MODE)
    key=$(source_field "$flag" VMM_SOURCE)
    tree=$(source_field "$flag" VMM_TREE)
    [ -n "$key" ] || die "source $flag: VMM_SOURCE is required"
    case "${mode:-overlay}" in
        overlay)
            tree="${tree:-$key}"
            source_ensure "$key" "$VMM_SRC/$tree" >/dev/null
            ;;
        artifact) : ;;  # the owning artifact build step checks this out
        external) : ;;  # host tree supplied by VMM_*_SRC
        *) die "source $flag: unknown VMM_MODE '$mode'" ;;
    esac
}

# VMM_INSTALL units run only after the engine's install step, when the prefix
# directories they target actually exist.  One call keeps the installer's
# per-patch dedupe effective across all selected flags.
unit_install_run() {
    local eng="$1" patches="$2" id flag kind
    local -a install_flags=()
    while IFS= read -r id; do
        flag="${id#*:}"
        kind=$(unit_kind "${id%%:*}" "$flag")
        [ "$kind" = install ] && install_flags+=("${flag%-install}")
    done < <(unit_resolve "$eng" "$patches")
    if [ "${#install_flags[@]}" -gt 0 ]; then
        patch_install_extra "$eng" "${install_flags[@]}"
    fi
    return 0
}

# One executor for a resolved unit.  Cross-page patch units are reported and
# skipped: their own artifact build step applies them to their own tree.
unit_run() {
    local id="$1" tree="${2:-}" page flag kind
    page="${id%%:*}"; flag="${id#*:}"
    kind=$(unit_kind "$page" "$flag")
    case "$kind" in
        patch)
            if [ "$page" != "${VMM_UNIT_ENGINE:-}" ]; then
                note "skip $id (belongs to page $page)"
                return 0
            fi
            patch_apply "$page" "$tree" "$flag"
            ;;
        artifact) artifact_run "$flag" ;;
        source)   source_unit_checkout "$flag" ;;
        # VMM_INSTALL helpers need the installed prefix directories, so they
        # are still run by the engine after ninja install, not here.
        install)  : ;;
        tool)     : ;;  # tools are launched by install.sh after the build
        *) die "no executor for unit kind '$kind'" ;;
    esac
}

# Walk a closure in dependency order.  Same-page patches are grouped so the
# generic patcher still applies/stamps them once; other kinds run in place.
# Not yet called by build_engine: the engine functions still own staging.
unit_closure_run() {
    local eng="$1" tree="${2:-}"; shift 2 || true
    local -a patches=()
    local id page flag kind
    VMM_UNIT_ENGINE="$eng"
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        page="${id%%:*}"; flag="${id#*:}"
        kind=$(unit_kind "$page" "$flag")
        if [ "$kind" = patch ] && [ "$page" = "$eng" ]; then
            patches+=("$flag")
            continue
        fi
        unit_run "$id" "$tree"
    done < <(unit_resolve "$eng" "$@")
    [ "${#patches[@]}" -gt 0 ] && patch_apply "$eng" "$tree" "${patches[@]}"
    return 0
}

# ---------------------------------------------------------------- queries

list_engines() {
    printf 'qemu|qemu|qemu\n'
    printf 'virtmgr|virt-manager|vm\n'
    printf 'ovmf|ovmf|ovmf\n'
}

list_builds() {
    case "${1:-}" in
        qemu)
            printf 'compile|Compile from upstream|(Recommended) Builds a self-contained QEMU with the selected patches.|-\n'
            printf 'link|Link existing binary|Reuse a system QEMU; no patches, virgl profile or vmvga.|path\n'
            printf 'skip|Do not compile|Install no QEMU; the launcher falls back to PATH.|-\n'
            ;;
        virt-manager)
            printf 'compile|Compile from upstream|Build the fork with the selected UI patches.|-\n'
            printf 'link|Link existing binary|Reuse an installed virt-manager; no patches are applied.|path\n'
            printf 'skip|Do not compile|Install no virt-manager; use the host application instead.|-\n'
            ;;
        ovmf)
            printf 'pull|Pull pre-patched binaries|Use the silent images bundled with this repository.|-\n'
            printf 'compile|Compile from upstream|Build edk2 from the QEMU tarball; works without a QEMU build.|-\n'
            printf 'link|Link existing CODE + VARS|Symlink a CODE/VARS pair already installed on the host.|path2\n'
            printf 'skip|Do not install firmware|Leave firmware handling to the host or domain XML.|-\n'
            ;;
        *) die "unknown engine '${1:-}'" ;;
    esac
}

query() {
    local field="${1:-}" eng="${2:-}" list="${3:-}" g val rel
    local oldifs="$IFS"
    IFS=','
    for g in $list; do
        [ -n "$g" ] || continue
        case "$field" in
            path)
                rel=$(patch_rel "$eng" "$g")
                [ -n "$rel" ] || die "unknown $eng patch flag '$g'"
                printf '%s\n' "$rel"
                ;;
            name|desc|deps|tick)
                val=$(unit_row patch "$eng" "$g" "$field")
                [ -n "$val" ] || die "unknown $eng patch flag '$g'"
                printf '%s\n' "$val"
                ;;
            *) die "unknown query field '$field'" ;;
        esac
    done
    IFS="$oldifs"
}

# ---------------------------------------------------------------- builds

sanitize_cflags() {
    VMM_CFLAGS="${VMM_CFLAGS:-}"
    VMM_CXXFLAGS="${VMM_CXXFLAGS:-}"
    VMM_CFLAGS=$(printf '%s' "$VMM_CFLAGS" |
        sed 's/-fno-diagnostics-show-caret//g; s/-fno-diagnostics-show-source-lines//g; s/-fno-diagnostics-show-event-links//g')
    VMM_CXXFLAGS=$(printf '%s' "$VMM_CXXFLAGS" |
        sed 's/-fno-diagnostics-show-caret//g; s/-fno-diagnostics-show-source-lines//g; s/-fno-diagnostics-show-event-links//g')
}

# The wrapper resolves runtime overrides and the versioned artifact path;
# vendor_artifact owns the cache check and calls the declared build step only
# when the artifact is stale.
do_dxvk() {
    local lock build_dir out url ver
    : "${VMM_SRC:?VMM_SRC is not set}"
    lock="${VMM_DXVK_LOCK:-$(conf_get dxvk-native lock)}"
    build_dir="${VMM_BUILD:?VMM_BUILD is not set}"
    [ -n "$lock" ] || die "dxvk-native lock missing (use --update)"
    ver="${lock#v}"
    # Prefer the vendored prebuilt tarball: the locally built dxvk-native
    # has a different ABI/build and wedges vmvga's D3D9 path at boot.
    out=$(artifact_out dxvk-native "$ver")
    out="${VMM_DXVK_TARBALL:-${out}}"
    [ -f "$out" ] || out="$build_dir/downloads/dxvk-native-$ver.tar.gz"
    url="${VMM_DXVK_URL:-$(conf_get dxvk-native url)}"
    [ -n "$url" ] || die "no dxvk-native URL (set VMM_DXVK_URL or edit upstreams.conf)"

    if [ -n "${VMM_DXVK_TARBALL:-}" ]; then
        [ -f "$VMM_DXVK_TARBALL" ] ||
            die "no such tarball: $VMM_DXVK_TARBALL"
        printf '%s\n' "$VMM_DXVK_TARBALL"
        return 0
    fi
    vendor_artifact dxvk-native "$out" "$ver"
}

artifact_build_dxvk() {
    local src lock build_dir out url ver
    : "${VMM_SRC:?VMM_SRC is not set}"
    src="${VMM_DXVK_SRC:-$VMM_SRC/dxvk}"
    lock="${VMM_DXVK_LOCK:-$(conf_get dxvk-native lock)}"
    build_dir="${VMM_BUILD:?VMM_BUILD is not set}"
    [ -n "$lock" ] || die "dxvk-native lock missing (use --update)"
    ver="${VMM_ARTIFACT_KEY:-${lock#v}}"
    out="${VMM_ARTIFACT_OUT:?VMM_ARTIFACT_OUT is not set}"
    url="${VMM_DXVK_URL:-$(conf_get dxvk-native url)}"
    [ -n "$url" ] || die "no dxvk-native URL (set VMM_DXVK_URL or edit upstreams.conf)"
    if [ ! -d "$src/.git" ]; then
        [ "${VMM_OFFLINE:-0}" = 1 ] && die "dxvk source missing at $src (offline)"
        note "clone dxvk-native $lock"
        rm -rf "$src"
        mkdir -p "$(dirname "$src")"
        git clone --quiet --depth 1 --branch "$lock" \
            --recurse-submodules --shallow-submodules \
            "$url" "$src" || die "dxvk clone failed"
    fi
    note "build dxvk-native $lock"
    rm -rf "$build_dir/dxvk-out"
    ( cd "$src" && ./package-native.sh "$ver" "$build_dir/dxvk-out" --64-only ) ||
        die "dxvk-native build failed"
    mkdir -p "$(dirname "$out")"
    cp "$build_dir/dxvk-out/dxvk-native-$ver.tar.gz" "$out" ||
        die "dxvk package missing"
    rm -rf "$build_dir/dxvk-out"
}

# Same shape as do_dxvk: overrides and the patch cache key are resolved here,
# vendor_artifact decides whether a build is needed and refreshes the sidecar.
do_reims_vendored() {
    local lock out url patches want g
    local -a rflags=()
    : "${VMM_SRC:?VMM_SRC is not set}"
    lock="${VMM_REIMS_LOCK:-$(conf_get reims lock)}"
    : "${VMM_BUILD:?VMM_BUILD is not set}"
    [ -n "$lock" ] || die "reims lock missing (use --update)"
    patches="${VMM_REIMS_PATCHES:-fifo-virtio}"
    out="${VMM_REIMS_TARBALL:-$(artifact_out reims)}"
    url="${VMM_REIMS_URL:-$(conf_get reims url)}"
    [ -n "$url" ] || die "no reims URL (set VMM_REIMS_URL or edit upstreams.conf)"
    while IFS= read -r g; do
        [ -n "$g" ] && rflags+=("$g")
    done < <(patch_resolve reims "$patches")
    want=$(patchset_hash reims "${rflags[@]}")

    if [ -n "${VMM_REIMS_TARBALL:-}" ]; then
        [ -f "$VMM_REIMS_TARBALL" ] ||
            die "no such tarball: $VMM_REIMS_TARBALL"
        printf '%s\n' "$VMM_REIMS_TARBALL"
        return 0
    fi
    vendor_artifact reims "$out" "$want"
}

artifact_build_reims() {
    local src lock build_dir out url patches rom
    : "${VMM_SRC:?VMM_SRC is not set}"
    src="${VMM_REIMS_SRC:-$VMM_SRC/reims}"
    lock="${VMM_REIMS_LOCK:-$(conf_get reims lock)}"
    build_dir="${VMM_BUILD:?VMM_BUILD is not set}"
    [ -n "$lock" ] || die "reims lock missing (use --update)"
    out="${VMM_ARTIFACT_OUT:?VMM_ARTIFACT_OUT is not set}"
    url="${VMM_REIMS_URL:-$(conf_get reims url)}"
    [ -n "$url" ] || die "no reims URL (set VMM_REIMS_URL or edit upstreams.conf)"
    patches="${VMM_REIMS_PATCHES:-fifo-virtio}"
    if [ ! -d "$src/.git" ]; then
        [ "${VMM_OFFLINE:-0}" = 1 ] && die "reims source missing at $src (offline)"
        note "clone reims $lock"
        rm -rf "$src"
        mkdir -p "$(dirname "$src")"
        git clone --quiet "$url" "$src" || die "reims clone failed"
    fi
    # A previous run left the patches applied in this tree; reset, then use the
    # same generic patcher every other engine uses.
    ( cd "$src" && git checkout --quiet --force "$lock" ) ||
        die "reims checkout $lock failed"
    rm -f "$src/.vmm-patched"
    patch_apply reims "$src" "$patches"
    git -C "$src" submodule update --init --quiet vendor/qemu ||
        die "reims submodule update failed"

    note "build reims-vgpu Rust library $lock"
    rm -rf "$build_dir/reims-out"
    ( cd "$src" && cargo xtask dist --platform vulkan --out "$build_dir/reims-out" ) ||
        die "reims-vgpu dist build failed"

    # Also build the GOP option ROM from firmware source (needs clang+lld on Linux;
    # the committed ROM is also carried as a fallback)
    if command -v clang >/dev/null 2>&1 && command -v ld.lld >/dev/null 2>&1; then
        note "build reims option ROM"
        ( cd "$src/firmware" && make clean >/dev/null 2>&1 || true; make >/dev/null 2>&1 ) ||
            warn "reims option ROM build failed; using committed prebuilt ROM"
    fi

    mkdir -p "$(dirname "$out")"
    tar czf "$out" -C "$build_dir/reims-out" . ||
        die "reims package missing"
    rom=$(artifact_rom reims)
    cp -a "$src/firmware/prebuilt/ReimsGraphics.rom" "$rom" 2>/dev/null ||
        warn "committed reims ROM not copied to share/firmware/"
    rm -rf "$build_dir/reims-out"
}

stage_virgl() {
    local virgl vprefix vbuild vreal jobs
    : "${VMM_SRC:?VMM_SRC is not set}"
    : "${VMM_BUILD:?VMM_BUILD is not set}"
    virgl="${VMM_VIRGL_SRC:-$VMM_SRC/virglrenderer}"
    vprefix="$VMM_BUILD/virgl-prefix"
    vbuild="$VMM_BUILD/virgl-build"
    [ -d "$virgl" ] || die "missing virglrenderer source: $virgl"
    vreal="$(cd "$virgl" && pwd)"
    jobs="${VMM_JOBS:-$(nproc 2>/dev/null || echo 4)}"

    note "virglrenderer"
    if [ ! -f "$vprefix/lib/x86_64-linux-gnu/pkgconfig/virglrenderer.pc" ] ||
       [ "$(cat "$vprefix/.vmm-source" 2>/dev/null)" != "$vreal" ] ||
       [ "$(cat "$vprefix/.vmm-prefix" 2>/dev/null)" != "$vprefix" ]; then
        rm -rf "$vbuild" "$vprefix"
        mkdir -p "$vprefix"
        CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
        meson setup "$vbuild" "$virgl" \
            --prefix="$vprefix" --buildtype=release -Dvenus=true
        CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
        ninja -C "$vbuild" -j "$jobs"
        CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
        ninja -C "$vbuild" install
        printf '%s\n' "$vreal" > "$vprefix/.vmm-source"
        printf '%s\n' "$vprefix" > "$vprefix/.vmm-prefix"
    fi
    export PKG_CONFIG_PATH="$vprefix/lib/x86_64-linux-gnu/pkgconfig:$vprefix/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
    export LDFLAGS="-L$vprefix/lib/x86_64-linux-gnu -L$vprefix/lib ${LDFLAGS:-}"
    export CPPFLAGS="-I$vprefix/include ${CPPFLAGS:-}"
}

stage_reims() {
    local vendor stage
    vendor=$(artifact_out reims)
    [ -f "$vendor" ] || die "reims vendor tarball missing: $vendor"
    stage="$VMM_BUILD/reims"
    rm -rf "$stage"
    mkdir -p "$stage"
    vmm_extract_tar "$vendor" "$stage" 0
    export PKG_CONFIG_PATH="$stage/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
    export LDFLAGS="-L$stage/lib ${LDFLAGS:-}"
    export CPPFLAGS="-I$stage/include ${CPPFLAGS:-}"
    note "reims-vgpu vendor lib staged at $stage"
}

stage_dxvk() {
    local ver dxvk stage
    ver="$(conf_get dxvk-native lock)"; ver="${ver#v}"
    dxvk=$(artifact_out dxvk-native "$ver")
    dxvk="${VMM_DXVK_TARBALL:-${dxvk}}"
    [ -f "$dxvk" ] || dxvk="$VMM_BUILD/downloads/dxvk-native-$ver.tar.gz"
    stage="$VMM_BUILD/dxvk"
    # Always restage: a previous build may have left a different tarball's
    # libraries here (local GCC build vs the vendored prebuilt one).
    rm -rf "$stage"
    mkdir -p "$stage"
    vmm_extract_tar "$dxvk" "$stage" 0
}

artifact_install_firmware() {
    local prefix="$VMM_PREFIX" build="${VMM_BUILD:-}" mode="${VMM_OVMF_MODE:-skip}"
    local code="${VMM_OVMF_CODE:-}" vars="${VMM_OVMF_VARS:-}"
    case "$mode" in
        build)
            [ -d "$build/ovmf" ] || die "built OVMF images missing from $build/ovmf"
            note "installing built OVMF"
            mkdir -p "$prefix/share/firmware/OVMF"
            cp -a "$build/ovmf/." "$prefix/share/firmware/OVMF/"
            vmm_link_or_copy OVMF_CODE_4M.secboot.fd \
                "$prefix/share/firmware/OVMF/OVMF_CODE_4M.ms.fd"
            ;;
        bundle)
            if [ -d "$ROOT/share/firmware" ]; then
                mkdir -p "$prefix/share/firmware"
                cp -a "$ROOT/share/firmware/." "$prefix/share/firmware/"
            else
                warn "bundled firmware missing from $ROOT/share/firmware"
            fi
            ;;
        link)
            note "linking OVMF from $code and $vars"
            mkdir -p "$prefix/share/firmware/OVMF"
            vmm_link_or_copy "$code" "$prefix/share/firmware/OVMF/OVMF_CODE_4M.fd"
            vmm_link_or_copy "$vars" "$prefix/share/firmware/OVMF/OVMF_VARS_4M.fd"
            ;;
        skip|"") ;;
    esac
}

artifact_build_embed_shim() {
    local cc="${CC:-cc}" flags="" name src out
    if ! command -v "$cc" >/dev/null 2>&1; then
        warn "embed shim skipped: no C compiler ($cc)"
        return
    fi
    if command -v pkg-config >/dev/null 2>&1; then
        flags=$(pkg-config --cflags --libs x11 2>/dev/null || true)
    fi
    [ -n "$flags" ] || flags=-lX11
    # qemu-embed-shim holds the GTK console map for reparented consoles.
    for name in qemu; do
        src="$ROOT/share/vendor/${name}-embed-shim.c"
        out="$VMM_PREFIX/libexec/${name}-embed-shim.so"
        [ -f "$src" ] || { warn "embed shim source missing: $src"; continue; }
        # shellcheck disable=SC2086
        if "$cc" -O2 -fPIC -shared -o "$out" "$src" $flags -pthread; then
            note "embed shim: $out"
        else
            rm -f "$out"
            warn "$name embed shim build failed; X11 embedding may be unavailable"
        fi
    done
}

do_qemu() {
    local patches="${1:-}" qsrc virgl reims=0
    : "${VMM_PREFIX:?VMM_PREFIX is not set}"
    : "${VMM_SRC:?VMM_SRC is not set}"
    : "${VMM_BUILD:?VMM_BUILD is not set}"
    qsrc="${VMM_QEMU_SRC:-$VMM_SRC/qemu-$(conf_get qemu lock)}"
    virgl="${VMM_VIRGL_SRC:-$VMM_SRC/virglrenderer}"
    case ",$patches," in
        *reims,*) reims=1 ;;
    esac
    VMM_PREFIX="${VMM_PREFIX%/}"

    sanitize_cflags
    local jobs="${VMM_JOBS:-$(nproc 2>/dev/null || echo 4)}"
    local vprefix="$VMM_BUILD/virgl-prefix"
    local reims_stage="$VMM_BUILD/reims"
    local stage="$VMM_BUILD/dxvk"
    local qbuild="$VMM_BUILD/qemu-build"
    local qreal
    # A new upstream lock has no checkout yet; source_reset fills it.
    mkdir -p "$qsrc"
    qreal="$(cd "$qsrc" && pwd)"

    mkdir -p "$VMM_BUILD" "$vprefix" "$VMM_PREFIX"

    # Patch before configure so the tree is complete when it is probed.
    # The unit closure also resolves the vendored artifacts/sources the
    # selected flags depend on; their runners are cache-aware and no-op
    # when already satisfied.
    unit_closure_run qemu "$qsrc" "$patches"

    [ -d "$qsrc" ] || die "missing QEMU source: $qsrc"
    # vendor/source units in the closure have staged virgl, reims and dxvk
    # and exported their build flags by this point.

    note "qemu configure (-Dsdl=disabled)"
    if [ -f "$qbuild/build.ninja" ] &&
       { [ "$(cat "$qbuild/.vmm-prefix" 2>/dev/null)" != "$VMM_PREFIX" ] ||
         [ "$(cat "$qbuild/.vmm-source" 2>/dev/null)" != "$qreal" ]; }; then
        note "prefix or source moved; reconfiguring qemu build"
        rm -rf "$qbuild"
    fi
    if [ ! -f "$qbuild/build.ninja" ]; then
        mkdir -p "$qbuild"
        local qemu_conf_flags="--enable-gtk --enable-opengl --enable-virglrenderer --enable-spice \
            --disable-sdl --disable-docs --disable-werror"
        if [ "$reims" = 1 ]; then
            qemu_conf_flags="$qemu_conf_flags -Dreims_vgpu=enabled"
        fi
        ( cd "$qbuild" && CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
            "$qsrc/configure" \
            --prefix="$VMM_PREFIX" \
            --target-list=x86_64-softmmu \
            $qemu_conf_flags )
        printf '%s\n' "$VMM_PREFIX" > "$qbuild/.vmm-prefix"
        printf '%s\n' "$qreal" > "$qbuild/.vmm-source"
    fi
    CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
    ninja -C "$qbuild" -j "$jobs"
    CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
    ninja -C "$qbuild" install

    if [ "$reims" = 1 ]; then
        note "reims-vgpu runtime libs"
        mkdir -p "$VMM_PREFIX/lib" "$VMM_PREFIX/lib/pkgconfig" \
                 "$VMM_PREFIX/include" "$VMM_PREFIX/bin" "$VMM_PREFIX/share/firmware"
        cp -a "$reims_stage"/lib/libreims_vgpu.a "$reims_stage"/lib/libreims_vgpu.so \
              "$VMM_PREFIX/lib/"
        cp -a "$reims_stage"/lib/pkgconfig/reims-vgpu.pc "$VMM_PREFIX/lib/pkgconfig/"
        cp -a "$reims_stage"/include/reims_vgpu.h "$VMM_PREFIX/include/"
        cp -a "$reims_stage"/bin/reims-vgpu-compile "$VMM_PREFIX/bin/"
        cp -a "$(artifact_rom reims)" "$VMM_PREFIX/share/firmware/"
    fi

    note "runtime libs"
    mkdir -p "$VMM_PREFIX/lib" "$VMM_PREFIX/libexec"
    cp -a "$vprefix"/lib/x86_64-linux-gnu/libvirglrenderer.so* "$VMM_PREFIX/lib/"
    cp -a "$vprefix"/libexec/. "$VMM_PREFIX/libexec/"
    cp -a "$stage"/usr/lib/libdxvk_*.so* "$VMM_PREFIX/lib/" 2>/dev/null ||
        cp -a "$stage"/usr/lib/libdxvk_*.so* "$VMM_PREFIX/lib64/"

    note "rpath"
    local bin
    for bin in "$VMM_PREFIX/bin/qemu-system-x86_64" \
               "$VMM_PREFIX/libexec/virgl_render_server"; do
        [ -f "$bin" ] || continue
        patchelf --set-rpath '$ORIGIN/../lib:$ORIGIN/../lib/x86_64-linux-gnu' "$bin"
    done

    note "checks"
    "$VMM_PREFIX/bin/qemu-system-x86_64" -version
    "$VMM_PREFIX/bin/qemu-system-x86_64" -L "$VMM_PREFIX/share/qemu" \
        -device virtio-vga-gl,help | grep -q venus

    note "profile installed at $VMM_PREFIX"
}

do_vm() {
    local patches="${1:-}" src build_dir
    : "${VMM_PREFIX:?VMM_PREFIX is not set}"
    : "${VMM_SRC:?VMM_SRC is not set}"
    : "${VMM_BUILD:?VMM_BUILD is not set}"
    src="${VMM_VM_SRC:-$VMM_SRC/virt-manager-$(conf_get virt-manager lock)}"
    build_dir="$VMM_BUILD/vm-build"
    local jobs="${VMM_JOBS:-$(nproc 2>/dev/null || echo 4)}"
    source_ensure virt-manager "$src"
    [ -d "$src" ] || die "missing virt-manager source: $src"

    unit_closure_run virt-manager "$src" "$patches"

    if [ -f "$build_dir/build.ninja" ]; then
        if ! meson setup --reconfigure "$build_dir" "$src" \
                --prefix="$VMM_PREFIX" --buildtype=release; then
            note "stale virt-manager build dir; recreating"
            rm -rf "$build_dir"
        fi
    fi
    if [ ! -f "$build_dir/build.ninja" ]; then
        meson setup "$build_dir" "$src" \
            --prefix="$VMM_PREFIX" --buildtype=release ||
            die "meson setup failed"
    fi

    CFLAGS="${VMM_CFLAGS:-}" CXXFLAGS="${VMM_CXXFLAGS:-}" \
        ninja -C "$build_dir" -j "$jobs" || die "ninja build failed"
    CFLAGS="${VMM_CFLAGS:-}" CXXFLAGS="${VMM_CXXFLAGS:-}" \
        ninja -C "$build_dir" install || die "ninja install failed"

    note "virt-manager installed to $VMM_PREFIX"
}

do_ovmf() {
    local patches="${1:-}" src out jobs
    : "${VMM_SRC:?VMM_SRC is not set}"
    : "${VMM_BUILD:?VMM_BUILD is not set}"
    src="${VMM_EDK2_SRC:-$VMM_SRC/qemu-$(conf_get qemu lock)/roms/edk2}"
    out="${VMM_OVMF_OUT:-$VMM_BUILD/ovmf}"
    jobs="${VMM_JOBS:-$(nproc 2>/dev/null || echo 4)}"
    [ -f "$src/OvmfPkg/OvmfPkgX64.dsc" ] ||
        die "not an edk2 tree: $src"
    [ -f "$src/MdeModulePkg/Logo/Logo.bmp" ] ||
        die "$src is missing MdeModulePkg/Logo/Logo.bmp"
    mkdir -p "$out"
    out="$(cd "$out" && pwd)"

    sanitize_cflags
    local tool
    for tool in gcc make python3 nasm; do
        command -v "$tool" >/dev/null || die "missing tool: $tool"
    done

    unit_closure_run ovmf "$src" "$patches"

    note "BaseTools"
    # GCC 15+ defaults to C23; the bundled Pccts tools need C11.  A stamp
    # stops an older, unpatched BaseTools from being reused.
    local bt="$src/BaseTools/Source/C"
    local stamp="$src/BaseTools/.vmm-gcc-compat"
    if [ ! -x "$bt/bin/GenFw" ] || [ ! -f "$stamp" ]; then
        local mf
        for mf in VfrCompile/Pccts/antlr/makefile VfrCompile/Pccts/dlg/makefile; do
            [ -f "$bt/$mf" ] || continue
            grep -q -- '-std=gnu11' "$bt/$mf" ||
                sed -i 's/^[[:space:]]*CFLAGS=/& -std=gnu11 /' "$bt/$mf"
        done
        EXTRA_OPTFLAGS="${EXTRA_OPTFLAGS:-} -Wno-error ${VMM_CFLAGS}"
        export EXTRA_OPTFLAGS
        make -C "$bt" clean || true
        CFLAGS="$VMM_CFLAGS" CXXFLAGS="$VMM_CXXFLAGS" \
            make -C "$bt" -j "$jobs"
        : > "$stamp"
    fi

    cd "$src"
    export WORKSPACE="$src"
    export EDK_TOOLS_PATH="$src/BaseTools"
    export PYTHON_COMMAND=python3
    set +u
    # shellcheck disable=SC1091
    source ./edksetup.sh BaseTools
    set -u
    local tools_def="$src/Conf/tools_def.txt"
    if [ ! -f "$tools_def" ]; then
        mkdir -p "$src/Conf"
        cp "$src/BaseTools/Conf/tools_def.template" "$tools_def"
    fi
    if ! grep -qE '^[[:space:]]*(DEBUG|RELEASE|NOOPT)_GCC5_[A-Z0-9_]*_CC_FLAGS *=.*-std=gnu17' "$tools_def"; then
        sed -i '/^[[:space:]]*\(DEBUG\|RELEASE\|NOOPT\)_GCC5_[A-Z0-9_]*_CC_FLAGS *=/ s/$/ -std=gnu17 -Wno-error/' "$tools_def"
    fi
    local build="$src/BaseTools/BinWrappers/PosixLike/build"
    local fv="$src/Build/OvmfX64/RELEASE_GCC5/FV"

    build_one() {
        local name="$1" code="$2" vars="$3"; shift 3
        note "$name"
        rm -rf "$src/Build/OvmfX64"
        ( cd "$src" && "$build" -a X64 -t GCC5 -b RELEASE \
            -p OvmfPkg/OvmfPkgX64.dsc -D FD_SIZE_4MB "$@" -n "$jobs" )
        mkdir -p "$out"
        cp "$fv/OVMF_CODE.fd" "$out/$code"
        cp "$fv/OVMF_VARS.fd" "$out/$vars"
    }

    build_one "plain" "OVMF_CODE_4M.fd" "OVMF_VARS_4M.fd"
    build_one "secure boot" "OVMF_CODE_4M.secboot.fd" "OVMF_VARS_4M.ms.fd" \
        -D SECURE_BOOT_ENABLE -D SMM_REQUIRE

    note "checks"
    vmm_link_or_copy OVMF_CODE_4M.secboot.fd "$out/OVMF_CODE_4M.ms.fd" ||
        die "cannot create OVMF_CODE_4M.ms.fd"
    sha256sum "$out"/OVMF_CODE_4M.fd "$out"/OVMF_CODE_4M.secboot.fd \
        "$out"/OVMF_VARS_4M.fd "$out"/OVMF_VARS_4M.ms.fd

    note "OVMF images in $out"
}

build_engine() {
    local eng="${1:-}" patches="${2:-}" stamp wanted g rel lock moddir
    : "${VMM_PREFIX:?VMM_PREFIX is not set}"
    stamp="$VMM_PREFIX/.vmm-build-$eng"

    # Validate the full dependency graph before dispatch.  The stamp below
    # stays on the historical patch-only view so existing prefixes do not
    # rebuild; staging is still performed by the engine functions.
    unit_resolve "$eng" "$patches" >/dev/null || exit 1

    # Identity of this build: engine, requested flags, patch contents and the
    # upstream lock.  No prefix path, so a moved prefix keeps its stamp.
    case "$eng" in
        qemu|ovmf) lock=$(conf_get qemu lock) ;;
        virt-manager) lock=$(conf_get virt-manager lock) ;;
        *) lock="" ;;
    esac
    wanted=$(printf '%s\n%s\n%s\n' "$eng" "$patches" "$lock")
    for g in $(patch_resolve "$eng" "$patches"); do
        rel=$(patch_rel "$eng" "$g")
        [ -f "$ROOT/$rel" ] && wanted="$wanted $(md5sum "$ROOT/$rel" | cut -d' ' -f1)"
        moddir="$ROOT/$(patch_modules_dir "$rel")"
        if [ -d "$moddir" ]; then
            wanted="$wanted $(cd "$moddir" && find . -type f -print0 |
                LC_ALL=C sort -z | xargs -0 -r md5sum | md5sum |
                cut -d' ' -f1)"
        fi
    done
    wanted=$(printf '%s' "$wanted" | md5sum | cut -d' ' -f1)

    if [ "${VMM_FORCE_BUILD:-0}" != 1 ] && [ -f "$stamp" ] &&
       [ "$(cat "$stamp" 2>/dev/null)" = "$wanted" ]; then
        if { case "$eng" in
                qemu) [ -x "$VMM_PREFIX/bin/qemu-system-x86_64" ] ;;
                virt-manager) [ -x "$VMM_PREFIX/bin/virt-manager" ] &&
                    [ -f "$VMM_PREFIX/share/virt-manager/virtManager/virtmanager.py" ] ;;
                ovmf) [ -f "$VMM_PREFIX/share/firmware/OVMF/OVMF_CODE_4M.fd" ] &&
                    [ -f "$VMM_PREFIX/share/firmware/OVMF/OVMF_VARS_4M.fd" ] ;;
             esac; }; then
            note "$eng already built; skipping"
            return 0
        fi
    fi

    case "$eng" in
        qemu)         do_qemu "$patches" ;;
        virt-manager) do_vm "$patches" ;;
        ovmf)         do_ovmf "$patches" ;;
        *) die "unknown engine '$eng'" ;;
    esac
    unit_install_run "$eng" "$patches"
    printf '%s\n' "$wanted" > "$stamp"
}


# All kinds in the one record shape.  --list (used by install.sh) deliberately
# stays the old selectable view; this is the graph view for dry runs.
unit_list_all() {
    local cli page var dir
    while IFS='|' read -r cli page var; do
        [ -n "$page" ] || continue
        bin_scan "$page"
    done < <(list_engines)
    for dir in "$PATCH_ROOT"/*; do
        [ -d "$dir" ] || continue
        page="${dir##*/}"
        unit_scan_page patch "$page" "$PATCH_ROOT"
    done
    unit_scan_page tool host "$TOOL_ROOT"
    unit_scan_page tool after "$TOOL_ROOT"
    artifact_scan
    source_scan
    install_scan
}

case "${1:-}" in
    --list-engines) list_engines ;;
    --list)         unit_list ;;
    --list-units)   unit_list_all ;;
    --resolve)      patch_resolve "${2:-}" "${3:-}" ;;
    --resolve-units) unit_resolve "${2:-}" "${3:-}" ;;
    --list-builds)  list_builds "${2:-}" ;;
    --list-patches) patch_scan "${2:-}" ;;
    --query)        query "${2:-}" "${3:-}" "${4:-}" ;;
    build)
        eng="${2:-}"
        shift 2 || true
        patches=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --patch=*) patches="${1#*=}" ;;
                *) die "unknown argument: $1" ;;
            esac
            shift
        done
        build_engine "$eng" "$patches"
        ;;
    dxvk) do_dxvk ;;
    reims-vendored) do_reims_vendored ;;
    artifact) artifact_run "${2:-}" ;;
    ""|-h|--help) build_usage ;;
    *) die "unknown command: $1" ;;
esac
